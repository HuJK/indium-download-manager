// See gate.h: the same for Windows.
//
// What is opened is opened from the folder's own handle, and the kernel refuses anything on the way that leads elsewhere (a
// junction, a symbolic link). Where Windows only takes a path (a new folder, another name), the folder it is in is opened so
// first, and held: while somebody has it open without sharing its deletion, neither it nor one above it can get another place.

#include "gate.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cwchar>
#include <io.h>
#include <fcntl.h>
#include <mutex>
#include <set>
#include <string>
#include <utility>
#include <vector>
#include <winternl.h>

#ifndef OBJ_DONT_REPARSE
#define OBJ_DONT_REPARSE 0x00001000L
#endif
#ifndef FILE_OPEN_FOR_BACKUP_INTENT
#define FILE_OPEN_FOR_BACKUP_INTENT 0x00004000
#endif

struct indium_gate_job {
    std::wstring folder;
    void *context;
};

namespace {

thread_local indium_gate_job *job = nullptr;

struct Outer {
    bool operator()(std::wstring const &a, std::wstring const &b) const { return CompareStringOrdinal(a.data(), int(a.size()), b.data(), int(b.size()), TRUE) == CSTR_LESS_THAN; }
};

std::mutex mutex;
std::set<std::wstring, Outer> folders;
std::atomic<int (*)(int, int, sockaddr const *, int)> check{nullptr};
std::atomic<int (*)(char const *)> allows_name{nullptr};
std::atomic<void (*)(char const *, sockaddr const *)> found{nullptr};

std::wstring wide(char const *text) {
    int const size = MultiByteToWideChar(CP_UTF8, 0, text, -1, nullptr, 0);
    std::wstring out(size > 0 ? std::size_t(size) : 1, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, text, -1, out.data(), size);
    out.pop_back();
    return out;
}

// "C:\a\b", without "\\?\" and with one "\" between names.
std::wstring clean(std::wstring const &path) {
    std::wstring out;
    std::size_t at = path.compare(0, 4, L"\\\\?\\") == 0 ? 4 : 0;
    // "\\?\UNC\server\share" is "\\server\share".
    if (at == 4 && _wcsnicmp(path.c_str() + 4, L"UNC\\", 4) == 0) {
        out = L"\\";
        at = 7;
    } else if (at == 0 && path.size() > 1 && (path[0] == L'\\' || path[0] == L'/') && (path[1] == L'\\' || path[1] == L'/')) {
        out = L"\\";
        at = 1;
    }
    for (bool first = true; at < path.size(); ++at, first = false) {
        wchar_t const c = path[at] == L'/' ? L'\\' : path[at];
        if (c != L'\\' || first || out.empty() || out.back() != L'\\') out.push_back(c);
    }
    while (out.size() > 3 && out.back() == L'\\') out.pop_back();
    return out;
}

bool same(std::wstring const &a, std::size_t size, std::wstring const &b) { return CompareStringOrdinal(a.data(), int(size), b.data(), int(b.size()), TRUE) == CSTR_EQUAL; }

// Whether `path` is inside of `folder`; both clean.
bool holds(std::wstring const &folder, std::wstring const &path) {
    return path.size() > folder.size() && same(path, folder.size(), folder) && (folder.back() == L'\\' || path[folder.size()] == L'\\');
}

struct Place {
    std::wstring folder, rest; // an empty rest is the folder itself
    bool above = false;        // a folder that was given is inside of it
};

bool find(wchar_t const *path, Place &place) {
    std::wstring const whole = clean(job && *path && *path != L'\\' && *path != L'/' && path[1] != L':' ? job->folder + L'\\' + path : path);
    if (whole.empty()) return false;
    std::vector<std::wstring> held;
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (job) held.push_back(job->folder); else held.assign(folders.begin(), folders.end());
    }
    for (auto const &folder : held) { // the outer one comes first
        if (same(whole, whole.size(), folder) || holds(folder, whole)) {
            place.folder = folder;
            place.rest = whole.size() > folder.size() ? whole.substr(folder.size() + (folder.back() == L'\\' ? 0 : 1)) : L"";
            // ".." does not count as a name, and what follows a ":" is another stream of the file.
            if (place.rest.find(L':') != std::wstring::npos) return false;
            for (std::size_t at = 0; at <= place.rest.size();) {
                std::size_t const end = std::min(place.rest.find(L'\\', at), place.rest.size());
                if (place.rest.compare(at, end - at, L"..") == 0 || place.rest.compare(at, end - at, L".") == 0) return false;
                at = end + 1;
            }
            return true;
        }
        if (holds(whole, folder)) {
            place.above = true;
            return true;
        }
    }
    return false;
}

struct Handle {
    HANDLE value = INVALID_HANDLE_VALUE;
    Handle() = default;
    explicit Handle(HANDLE handle) : value(handle) {}
    Handle(Handle &&other) noexcept : value(other.value) { other.value = INVALID_HANDLE_VALUE; }
    Handle &operator=(Handle &&other) noexcept { std::swap(value, other.value); return *this; }
    ~Handle() {
        if (value == INVALID_HANDLE_VALUE) return;
        DWORD const error = GetLastError();
        CloseHandle(value);
        SetLastError(error);
    }
    explicit operator bool() const { return value != INVALID_HANDLE_VALUE; }
    HANDLE take() { return std::exchange(value, INVALID_HANDLE_VALUE); }
};

// A folder that was given: its own path is the app's business, links in it as well.
Handle root_of(Place const &place) {
    return Handle(CreateFileW((place.folder.compare(0, 2, L"\\\\") == 0 ? place.folder : L"\\\\?\\" + place.folder).c_str(), FILE_LIST_DIRECTORY | FILE_TRAVERSE | FILE_READ_ATTRIBUTES,
                              FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr));
}

// NtCreateFile from a folder's handle, through nothing that leads elsewhere.
HANDLE open_in(HANDLE root, std::wstring const &rest, ACCESS_MASK access, DWORD attributes, DWORD share, ULONG disposition, ULONG options, bool *was_there = nullptr) {
    UNICODE_STRING name;
    name.Buffer = const_cast<wchar_t *>(rest.c_str());
    name.Length = name.MaximumLength = USHORT(rest.size() * sizeof(wchar_t));
    OBJECT_ATTRIBUTES what;
    InitializeObjectAttributes(&what, &name, OBJ_CASE_INSENSITIVE | OBJ_DONT_REPARSE, root, nullptr);
    IO_STATUS_BLOCK status{};
    HANDLE made = INVALID_HANDLE_VALUE;
    NTSTATUS const result = NtCreateFile(&made, access | SYNCHRONIZE | FILE_READ_ATTRIBUTES, &what, &status, nullptr, attributes, share, disposition, options, nullptr, 0);
    if (result < 0) {
        SetLastError(RtlNtStatusToDosError(result));
        return INVALID_HANDLE_VALUE;
    }
    if (was_there) *was_there = status.Information != FILE_CREATED;
    return made;
}

// Whether the system may be asked about a path that is in no folder that was given: only on a drive. To ask about "\\\\server\\share" is to
// connect to that server, and to log in there.
bool is_on_drive(wchar_t const *path) {
    std::wstring const whole = clean(path);
    return whole.size() > 2 && iswalpha(whole[0]) && whole[1] == L':' && whole[2] == L'\\';
}

// The folder a path's last part is in, held in its place.
Handle parent(wchar_t const *path) {
    Place place;
    if (!find(path, place) || place.above || place.rest.empty()) {
        SetLastError(ERROR_ACCESS_DENIED);
        return Handle();
    }
    Handle root = root_of(place);
    auto const cut = place.rest.rfind(L'\\');
    if (!root || cut == std::wstring::npos) return root;
    return Handle(open_in(root.value, place.rest.substr(0, cut), FILE_LIST_DIRECTORY | FILE_TRAVERSE, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ | FILE_SHARE_WRITE, FILE_OPEN,
                          FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT | FILE_OPEN_FOR_BACKUP_INTENT));
}

} // namespace

extern "C" {

void indium_gate_allow_folder(char const *path) {
    if (!path || !*path) return;
    std::lock_guard<std::mutex> lock(mutex);
    folders.insert(clean(wide(path)));
}

indium_gate_job *indium_gate_enter(char const *folder, void *context) { return job = new indium_gate_job{clean(wide(folder)), context}; }

void indium_gate_leave(indium_gate_job *entered) {
    if (job == entered) job = nullptr;
    delete entered;
}

void *indium_gate_context(void) { return job ? job->context : nullptr; }

void indium_gate_set(indium_gate_hooks hooks) {
    check.store(hooks.check, std::memory_order_release);
    allows_name.store(hooks.allows_name, std::memory_order_release);
    found.store(hooks.found, std::memory_order_release);
}

void indium_gate_resume(void) {}
void indium_gate_resumed(int *replaced, int *failed) {
    if (replaced) *replaced = 0;
    if (failed) *failed = 0;
}

// MARK: Network

int indium_connect(SOCKET fd, sockaddr const *address, int length) {
    if (auto allows = check.load(std::memory_order_acquire)) {
        int type = SOCK_STREAM, size = sizeof type;
        getsockopt(fd, SOL_SOCKET, SO_TYPE, reinterpret_cast<char *>(&type), &size);
        if (!allows(1, type == SOCK_DGRAM ? IPPROTO_UDP : IPPROTO_TCP, address, int(fd))) {
            WSASetLastError(WSAEACCES);
            return SOCKET_ERROR;
        }
    }
    return connect(fd, address, length);
}

SOCKET indium_accept(SOCKET fd, sockaddr *address, int *length) {
    int const room = length ? *length : 0;
    for (;;) {
        SOCKET const client = accept(fd, address, length);
        auto allows = check.load(std::memory_order_acquire);
        if (client == INVALID_SOCKET || !allows) return client;
        sockaddr_storage peer;
        int size = sizeof peer;
        if (getpeername(client, reinterpret_cast<sockaddr *>(&peer), &size) != 0 || allows(0, IPPROTO_TCP, reinterpret_cast<sockaddr *>(&peer), int(fd))) return client;
        // Refused: reset, and on to the next one waiting.
        linger const reset{1, 0};
        setsockopt(client, SOL_SOCKET, SO_LINGER, reinterpret_cast<char const *>(&reset), sizeof reset);
        closesocket(client);
        if (length) *length = room;
    }
}

// A refused datagram counts as sent: that is what being dropped on the way looks like.
int indium_WSASendTo(SOCKET fd, LPWSABUF data, DWORD count, LPDWORD sent, DWORD flags, sockaddr const *address, int length, LPWSAOVERLAPPED overlapped, LPWSAOVERLAPPED_COMPLETION_ROUTINE done) {
    auto allows = check.load(std::memory_order_acquire);
    if (allows && address && !allows(1, IPPROTO_UDP, address, int(fd))) {
        DWORD size = 0;
        for (DWORD i = 0; i < count; ++i) size += data[i].len;
        if (sent) *sent = size;
        return 0;
    }
    return WSASendTo(fd, data, count, sent, flags, address, length, overlapped, done);
}

int indium_WSARecvFrom(SOCKET fd, LPWSABUF data, DWORD count, LPDWORD got, LPDWORD flags, sockaddr *address, LPINT length, LPWSAOVERLAPPED overlapped, LPWSAOVERLAPPED_COMPLETION_ROUTINE done) {
    int const room = length ? *length : 0;
    DWORD const wanted = flags ? *flags : 0;
    for (;;) {
        int const result = WSARecvFrom(fd, data, count, got, flags, address, length, overlapped, done);
        auto allows = check.load(std::memory_order_acquire);
        if (result != 0 || !allows || !address || !length || *length == 0 || allows(0, IPPROTO_UDP, address, int(fd))) return result;
        *length = room;
        if (flags) *flags = wanted;
    }
}

int indium_getaddrinfo(char const *host, char const *service, addrinfo const *hints, addrinfo **result) {
    bool const named = host && *host && !(hints && hints->ai_flags & AI_NUMERICHOST);
    auto const allows = allows_name.load(std::memory_order_acquire);
    if (named && allows && !allows(host)) return EAI_NONAME;
    int const error = getaddrinfo(host, service, hints, result);
    auto const tell = found.load(std::memory_order_acquire);
    if (error == 0 && named && tell)
        for (addrinfo *next = *result; next; next = next->ai_next)
            if (next->ai_addr) tell(host, next->ai_addr);
    return error;
}

// MARK: Files

HANDLE indium_CreateFileW(wchar_t const *path, DWORD access, DWORD share, LPSECURITY_ATTRIBUTES, DWORD create, DWORD flags, HANDLE) {
    // Only a question about it (stat).
    if ((access & ~(FILE_READ_ATTRIBUTES | SYNCHRONIZE | READ_CONTROL)) == 0 && create == OPEN_EXISTING && !(flags & FILE_FLAG_DELETE_ON_CLOSE) && is_on_drive(path))
        return CreateFileW(path, access, share, nullptr, create, flags & ~FILE_FLAG_OVERLAPPED, nullptr);
    Place place;
    if (!find(path, place) || place.above || (place.rest.empty() && !(flags & FILE_FLAG_BACKUP_SEMANTICS))) {
        SetLastError(ERROR_ACCESS_DENIED);
        return INVALID_HANDLE_VALUE;
    }
    Handle root = root_of(place);
    if (!root || place.rest.empty()) return root.take();
    ULONG disposition = FILE_OPEN, options = 0;
    switch (create) {
    case CREATE_NEW: disposition = FILE_CREATE; break;
    case CREATE_ALWAYS: disposition = FILE_OVERWRITE_IF; break;
    case OPEN_ALWAYS: disposition = FILE_OPEN_IF; break;
    case TRUNCATE_EXISTING: disposition = FILE_OVERWRITE; break;
    }
    if (!(flags & FILE_FLAG_OVERLAPPED)) options |= FILE_SYNCHRONOUS_IO_NONALERT;
    if (flags & FILE_FLAG_WRITE_THROUGH) options |= FILE_WRITE_THROUGH;
    if (flags & FILE_FLAG_NO_BUFFERING) options |= FILE_NO_INTERMEDIATE_BUFFERING;
    if (flags & FILE_FLAG_SEQUENTIAL_SCAN) options |= FILE_SEQUENTIAL_ONLY;
    if (flags & FILE_FLAG_RANDOM_ACCESS) options |= FILE_RANDOM_ACCESS;
    if (flags & FILE_FLAG_DELETE_ON_CLOSE) options |= FILE_DELETE_ON_CLOSE, access |= DELETE;
    options |= flags & FILE_FLAG_BACKUP_SEMANTICS ? FILE_OPEN_FOR_BACKUP_INTENT : FILE_NON_DIRECTORY_FILE;
    bool was_there = false;
    HANDLE const made = open_in(root.value, place.rest, access, flags & 0xffff, share, disposition, options, &was_there);
    if (made != INVALID_HANDLE_VALUE) SetLastError(was_there && (create == CREATE_ALWAYS || create == OPEN_ALWAYS) ? ERROR_ALREADY_EXISTS : ERROR_SUCCESS);
    return made;
}

FILE *indium_wfopen(wchar_t const *path, wchar_t const *mode) {
    bool const update = std::wcschr(mode, L'+') != nullptr, writes = *mode == L'w', appends = *mode == L'a';
    DWORD const access = update ? GENERIC_READ | GENERIC_WRITE : writes || appends ? GENERIC_WRITE : GENERIC_READ;
    HANDLE const file = indium_CreateFileW(path, access, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, writes ? CREATE_ALWAYS : appends ? OPEN_ALWAYS : OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        DWORD const error = GetLastError();
        errno = error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND ? ENOENT : EACCES;
        return nullptr;
    }
    int const fd = _open_osfhandle(intptr_t(file), (update ? _O_RDWR : writes || appends ? _O_WRONLY : _O_RDONLY) | (appends ? _O_APPEND : 0) | _O_BINARY);
    if (fd < 0) {
        CloseHandle(file);
        return nullptr;
    }
    FILE *stream = _wfdopen(fd, mode);
    if (!stream) _close(fd);
    return stream;
}

HANDLE indium_FindFirstFileW(wchar_t const *pattern, LPWIN32_FIND_DATAW data) {
    // "folder\*": the folder it looks in is the one held.
    Handle const held = parent(pattern);
    return held ? FindFirstFileW(pattern, data) : INVALID_HANDLE_VALUE;
}

BOOL indium_CopyFileW(wchar_t const *from, wchar_t const *to, BOOL only_new) {
    // Both are opened as any other: neither can lead elsewhere.
    Handle const in(indium_CreateFileW(from, GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr));
    if (!in) return FALSE;
    Handle const out(indium_CreateFileW(to, GENERIC_WRITE, 0, nullptr, only_new ? CREATE_NEW : CREATE_ALWAYS, FILE_FLAG_SEQUENTIAL_SCAN, nullptr));
    if (!out) return FALSE;
    std::vector<char> room(1 << 20);
    for (;;) {
        DWORD got = 0, put = 0;
        if (!ReadFile(in.value, room.data(), DWORD(room.size()), &got, nullptr)) return FALSE;
        if (got == 0) return TRUE;
        if (!WriteFile(out.value, room.data(), got, &put, nullptr) || put != got) return FALSE;
    }
}

BOOL indium_CreateDirectoryW(wchar_t const *path, LPSECURITY_ATTRIBUTES security) {
    Place place;
    if (find(path, place) && (place.above || place.rest.empty())) return CreateDirectoryW(path, security); // on the way to a folder that was given
    Handle const held = parent(path);
    return held ? CreateDirectoryW(path, security) : FALSE;
}

BOOL indium_CreateHardLinkW(wchar_t const *link, wchar_t const *file, LPSECURITY_ATTRIBUTES security) {
    Handle const held = parent(link);
    if (!held) return FALSE;
    // The file itself, open so that it stays what it is.
    Handle const source(indium_CreateFileW(file, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr));
    return source ? CreateHardLinkW(link, file, security) : FALSE;
}

BOOL indium_DeleteFileW(wchar_t const *path) {
    Handle const held = parent(path);
    return held ? DeleteFileW(path) : FALSE;
}

BOOL indium_RemoveDirectoryW(wchar_t const *path) {
    Handle const held = parent(path);
    return held ? RemoveDirectoryW(path) : FALSE;
}

int indium_wrename(wchar_t const *from, wchar_t const *to) {
    Handle const source = parent(from), target = source ? parent(to) : Handle();
    if (!source || !target) {
        errno = EACCES;
        return -1;
    }
    return _wrename(from, to);
}

} // extern "C"
