// The same as gate_replaces.cpp for Windows: linked with a library written in another language, into one DLL, whose calls to the
// system become the app's (gate.h). There a call goes through a pointer with a name of its own ("__imp_connect"), so the library
// is changed after it was compiled: each name in a line that begins with REPLACES gets ours in its place, in either form
// (objcopy --redefine-syms; Windows/scripts/link-ffmpeg.sh reads the lines). Programs are not started.
#include "gate_windows.cpp"

#include <cstddef>
#include <cstring>
#include <mswsock.h>
#include <process.h>
#include <pthread.h>
#include <share.h>
#include <sys/stat.h>

#define REPLACES(theirs, ours) extern "C" __attribute__((used)) void *const __imp_##ours = reinterpret_cast<void *>(ours);

namespace {
int refused() {
    errno = EPERM;
    return -1;
}
int because_of(DWORD error) {
    switch (error) {
    case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: case ERROR_INVALID_NAME: errno = ENOENT; break;
    case ERROR_FILE_EXISTS: case ERROR_ALREADY_EXISTS: errno = EEXIST; break;
    case ERROR_DIR_NOT_EMPTY: errno = ENOTEMPTY; break;
    case ERROR_DISK_FULL: errno = ENOSPC; break;
    default: errno = EACCES;
    }
    return -1;
}
} // namespace

extern "C" {

// MARK: Network

int indium_sendto(SOCKET fd, char const *data, int size, int flags, sockaddr const *address, int length) {
    auto allows = check.load(std::memory_order_acquire);
    return allows && address && !allows(1, IPPROTO_UDP, address, int(fd)) ? size : sendto(fd, data, size, flags, address, length);
}

int indium_recvfrom(SOCKET fd, char *data, int size, int flags, sockaddr *address, int *length) {
    for (;;) {
        sockaddr_storage peer{};
        int from = sizeof peer;
        int const got = recvfrom(fd, data, size, flags, reinterpret_cast<sockaddr *>(&peer), &from);
        auto allows = check.load(std::memory_order_acquire);
        // (A TCP socket tells no address, and says nothing of it.)
        if (got < 0 || peer.ss_family == AF_UNSPEC || !allows || allows(0, IPPROTO_UDP, reinterpret_cast<sockaddr *>(&peer), int(fd))) {
            if (got >= 0 && address && length && peer.ss_family != AF_UNSPEC) {
                std::memcpy(address, &peer, std::size_t(std::min(from, *length)));
                *length = from;
            }
            return got;
        }
    }
}

hostent *indium_gethostbyname(char const *) { return nullptr; }

// What Rust's libraries send and receive datagrams with.
int indium_WSASendMsg(SOCKET fd, LPWSAMSG message, DWORD flags, LPDWORD sent, LPWSAOVERLAPPED overlapped, LPWSAOVERLAPPED_COMPLETION_ROUTINE done) {
    auto allows = check.load(std::memory_order_acquire);
    if (allows && message->name && message->namelen && !allows(1, IPPROTO_UDP, message->name, int(fd))) {
        DWORD size = 0;
        for (DWORD i = 0; i < message->dwBufferCount; ++i) size += message->lpBuffers[i].len;
        if (sent) *sent = size;
        return 0;
    }
    return WSASendMsg(fd, message, flags, sent, overlapped, done);
}

static std::atomic<LPFN_WSARECVMSG> receive_message{nullptr};
static INT WINAPI indium_WSARecvMsg(SOCKET fd, LPWSAMSG message, LPDWORD got, LPWSAOVERLAPPED overlapped, LPWSAOVERLAPPED_COMPLETION_ROUTINE done) {
    WSAMSG const given = *message;
    for (;;) {
        int const result = receive_message.load()(fd, message, got, overlapped, done);
        auto allows = check.load(std::memory_order_acquire);
        if (result != 0 || !allows || !message->name || message->namelen == 0 || allows(0, IPPROTO_UDP, message->name, int(fd))) return result;
        message->namelen = given.namelen;
        message->Control = given.Control;
        message->dwFlags = given.dwFlags;
    }
}

// Some functions are asked for as an address. The others connect and accept past us.
int indium_WSAIoctl(SOCKET fd, DWORD code, LPVOID in, DWORD in_size, LPVOID out, DWORD out_size, LPDWORD made, LPWSAOVERLAPPED overlapped, LPWSAOVERLAPPED_COMPLETION_ROUTINE done) {
    if (code != SIO_GET_EXTENSION_FUNCTION_POINTER) return WSAIoctl(fd, code, in, in_size, out, out_size, made, overlapped, done);
    GUID const receives = WSAID_WSARECVMSG;
    if (in_size < sizeof(GUID) || out_size < sizeof(void *) || std::memcmp(in, &receives, sizeof(GUID)) != 0) {
        WSASetLastError(WSAEOPNOTSUPP);
        return SOCKET_ERROR;
    }
    int const result = WSAIoctl(fd, code, in, in_size, out, out_size, made, nullptr, nullptr);
    if (result != 0) return result;
    receive_message.store(*static_cast<LPFN_WSARECVMSG *>(out));
    *static_cast<LPFN_WSARECVMSG *>(out) = indium_WSARecvMsg;
    return 0;
}

// MARK: Files

// A relative path begins in the folder of whoever's work it is.
DWORD indium_GetFullPathNameW(wchar_t const *path, DWORD size, wchar_t *out, wchar_t **file) {
    if (!job || !*path || *path == L'\\' || *path == L'/' || path[1] == L':' || _wcsicmp(path, L"NUL") == 0) return GetFullPathNameW(path, size, out, file);
    return GetFullPathNameW((job->folder + L'\\' + path).c_str(), size, out, file);
}

int indium_wsopen(wchar_t const *path, int flags, int, int) {
    // What every program writes to: nothing.
    if (_wcsicmp(path, L"\\\\.\\NUL") == 0) return _wsopen(path, flags & ~(_O_CREAT | _O_TRUNC | _O_EXCL), _SH_DENYNO, 0);
    int const how = flags & (_O_RDONLY | _O_WRONLY | _O_RDWR);
    DWORD const create = flags & _O_CREAT ? (flags & _O_EXCL ? CREATE_NEW : flags & _O_TRUNC ? CREATE_ALWAYS : OPEN_ALWAYS) : flags & _O_TRUNC ? TRUNCATE_EXISTING : OPEN_EXISTING;
    HANDLE const file = indium_CreateFileW(path, how == _O_RDWR ? GENERIC_READ | GENERIC_WRITE : how == _O_WRONLY ? GENERIC_WRITE : GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, create,
                                           FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return because_of(GetLastError());
    int const fd = _open_osfhandle(intptr_t(file), (flags & (_O_APPEND | _O_TEXT)) | how);
    if (fd < 0) CloseHandle(file);
    else _setmode(fd, flags & _O_TEXT ? _O_TEXT : _O_BINARY);
    return fd;
}

int indium_wmkdir(wchar_t const *path) { return indium_CreateDirectoryW(path, nullptr) ? 0 : because_of(GetLastError()); }
int indium_wunlink(wchar_t const *path) { return indium_DeleteFileW(path) ? 0 : because_of(GetLastError()); }
int indium_wrmdir(wchar_t const *path) { return indium_RemoveDirectoryW(path) ? 0 : because_of(GetLastError()); }

BOOL indium_MoveFileExW(wchar_t const *from, wchar_t const *to, DWORD flags) {
    Handle const source = parent(from), target = source ? parent(to) : Handle();
    return source && target ? MoveFileExW(from, to, flags) : FALSE;
}

// Asked about, as in `indium_CreateFileW`.
int indium_waccess(wchar_t const *path, int mode) { return is_on_drive(path) ? _waccess(path, mode) : because_of(ERROR_PATH_NOT_FOUND); }
int indium_wstat64(wchar_t const *path, struct _stat64 *info) { return is_on_drive(path) ? _wstat64(path, info) : because_of(ERROR_PATH_NOT_FOUND); }
DWORD indium_GetFileAttributesW(wchar_t const *path) {
    if (is_on_drive(path)) return GetFileAttributesW(path);
    SetLastError(ERROR_PATH_NOT_FOUND);
    return INVALID_FILE_ATTRIBUTES;
}
BOOL indium_GetFileAttributesExW(wchar_t const *path, GET_FILEEX_INFO_LEVELS level, LPVOID info) {
    if (is_on_drive(path)) return GetFileAttributesExW(path, level, info);
    SetLastError(ERROR_PATH_NOT_FOUND);
    return FALSE;
}

HANDLE indium_FindFirstFileExW(wchar_t const *pattern, FINDEX_INFO_LEVELS level, LPVOID data, FINDEX_SEARCH_OPS search, LPVOID filter, DWORD flags) {
    Handle const held = parent(pattern);
    return held ? FindFirstFileExW(pattern, level, data, search, filter, flags) : INVALID_HANDLE_VALUE;
}

BOOL indium_CopyFileExW(wchar_t const *from, wchar_t const *to, LPPROGRESS_ROUTINE progress, LPVOID context, LPBOOL, DWORD flags) {
    if (!indium_CopyFileW(from, to, flags & COPY_FILE_FAIL_IF_EXISTS)) return FALSE;
    // Rust learns the size this way.
    WIN32_FILE_ATTRIBUTE_DATA made;
    if (progress && GetFileAttributesExW(to, GetFileExInfoStandard, &made)) {
        LARGE_INTEGER size;
        size.HighPart = LONG(made.nFileSizeHigh);
        size.LowPart = made.nFileSizeLow;
        progress(size, size, size, size, 1, CALLBACK_CHUNK_FINISHED, INVALID_HANDLE_VALUE, INVALID_HANDLE_VALUE, context);
    }
    return TRUE;
}

// Another name for an open file: the only one of these that says where to.
BOOL indium_SetFileInformationByHandle(HANDLE file, FILE_INFO_BY_HANDLE_CLASS kind, LPVOID info, DWORD size) {
    if (kind != FileRenameInfo && int(kind) != 22 /* FileRenameInfoEx */) return SetFileInformationByHandle(file, kind, info, size);
    auto const *name = static_cast<FILE_RENAME_INFO const *>(info);
    std::size_t const begin = offsetof(FILE_RENAME_INFO, FileName);
    if (size < begin || name->FileNameLength > size - begin || name->RootDirectory) {
        SetLastError(ERROR_ACCESS_DENIED);
        return FALSE;
    }
    Handle const held = parent(std::wstring(name->FileName, name->FileNameLength / sizeof(wchar_t)).c_str());
    return held ? SetFileInformationByHandle(file, kind, info, size) : FALSE;
}

// Rust opens so what is in a folder that it takes away (from the folder's handle), and the device that waits for sockets.
static bool may_open(OBJECT_ATTRIBUTES const *what) {
    if (!what || !what->ObjectName) return false;
    std::wstring const name(what->ObjectName->Buffer, what->ObjectName->Length / sizeof(wchar_t));
    if (what->RootDirectory) return name.find(L'\\') == std::wstring::npos && name != L"..";
    std::wstring const sockets = L"\\Device\\Afd\\";
    return name.compare(0, sockets.size(), sockets) == 0 && name.find(L"\\", sockets.size()) == std::wstring::npos;
}
static NTSTATUS const denied = NTSTATUS(0xC0000022);
NTSTATUS NTAPI indium_NtCreateFile(PHANDLE file, ACCESS_MASK access, POBJECT_ATTRIBUTES what, PIO_STATUS_BLOCK status, PLARGE_INTEGER size, ULONG attributes, ULONG share, ULONG create, ULONG options, PVOID more, ULONG more_size) {
    return may_open(what) ? NtCreateFile(file, access, what, status, size, attributes, share, create, options, more, more_size) : denied;
}
NTSTATUS NTAPI indium_NtOpenFile(PHANDLE file, ACCESS_MASK access, POBJECT_ATTRIBUTES what, PIO_STATUS_BLOCK status, ULONG share, ULONG options) {
    return may_open(what) ? NtOpenFile(file, access, what, status, share, options) : denied;
}
// For what a program says that was started.
NTSTATUS NTAPI indium_NtCreateNamedPipeFile(PHANDLE, ULONG, POBJECT_ATTRIBUTES, PIO_STATUS_BLOCK, ULONG, ULONG, ULONG, ULONG, ULONG, ULONG, ULONG, ULONG, ULONG, PLARGE_INTEGER) { return denied; }

// Names in the system's old encoding: what is given to these libraries is UTF-8.
int indium_sopen(char const *, int, int, int) { return refused(); }
int indium_mkdir(char const *) { return refused(); }
int indium_unlink(char const *) { return refused(); }
int indium_unlink_too(char const *) { return refused(); }
int indium_rmdir(char const *) { return refused(); }
int indium_remove(char const *) { return refused(); }
int indium_rename(char const *, char const *) { return refused(); }
FILE *indium_fopen(char const *, char const *) {
    refused();
    return nullptr;
}
BOOL indium_MoveFileExA(char const *, char const *, DWORD) {
    SetLastError(ERROR_ACCESS_DENIED);
    return FALSE;
}

// MARK: Threads and programs

struct indium_start {
    unsigned(__stdcall *run)(void *);
    void *(*posix)(void *);
    void *argument;
    indium_gate_job *owner;
};

// A thread belongs to the work of the one that starts it.
uintptr_t indium_beginthreadex(void *security, unsigned stack, unsigned(__stdcall *run)(void *), void *argument, unsigned flags, unsigned *id) {
    if (!job) return _beginthreadex(security, stack, run, argument, flags, id);
    auto *start = new indium_start{run, nullptr, argument, job};
    uintptr_t const thread = _beginthreadex(security, stack, [](void *given) __stdcall -> unsigned {
        indium_start const start = *static_cast<indium_start *>(given);
        delete static_cast<indium_start *>(given);
        job = start.owner;
        return start.run(start.argument);
    }, start, flags, id);
    if (!thread) delete start;
    return thread;
}

HANDLE indium_CreateThread(LPSECURITY_ATTRIBUTES security, SIZE_T stack, LPTHREAD_START_ROUTINE run, LPVOID argument, DWORD flags, LPDWORD id) {
    unsigned number = 0;
    uintptr_t const thread = indium_beginthreadex(security, unsigned(stack), reinterpret_cast<unsigned(__stdcall *)(void *)>(run), argument, flags, &number);
    if (id) *id = number;
    return reinterpret_cast<HANDLE>(thread);
}

int indium_pthread_create(pthread_t *thread, pthread_attr_t const *attributes, void *(*run)(void *), void *argument) {
    if (!job) return pthread_create(thread, attributes, run, argument);
    auto *start = new indium_start{nullptr, run, argument, job};
    int const error = pthread_create(thread, attributes, [](void *given) -> void * {
        indium_start const start = *static_cast<indium_start *>(given);
        delete static_cast<indium_start *>(given);
        job = start.owner;
        return start.posix(start.argument);
    }, start);
    if (error) delete start;
    return error;
}

// They are for a program that is alone in its process.
BOOL indium_SetDllDirectoryA(char const *) { return TRUE; }
BOOL indium_SetConsoleCtrlHandler(PHANDLER_ROUTINE, BOOL) { return TRUE; }
void (*indium_signal(int, void (*)(int)))(int) { return nullptr; }
int indium_system(char const *) { return refused(); }
BOOL indium_CreateProcessW(wchar_t const *, wchar_t *, LPSECURITY_ATTRIBUTES, LPSECURITY_ATTRIBUTES, BOOL, DWORD, LPVOID, wchar_t const *, LPSTARTUPINFOW, LPPROCESS_INFORMATION) {
    SetLastError(ERROR_ACCESS_DENIED);
    return FALSE;
}

} // extern "C"

REPLACES(connect, indium_connect)
REPLACES(accept, indium_accept)
REPLACES(sendto, indium_sendto)
REPLACES(recvfrom, indium_recvfrom)
REPLACES(getaddrinfo, indium_getaddrinfo)
REPLACES(gethostbyname, indium_gethostbyname)
REPLACES(WSASendMsg, indium_WSASendMsg)
REPLACES(WSASendTo, indium_WSASendTo)
REPLACES(WSARecvFrom, indium_WSARecvFrom)
REPLACES(WSAIoctl, indium_WSAIoctl)
REPLACES(GetFullPathNameW, indium_GetFullPathNameW)
REPLACES(GetFileAttributesW, indium_GetFileAttributesW)
REPLACES(GetFileAttributesExW, indium_GetFileAttributesExW)
REPLACES(_waccess, indium_waccess)
REPLACES(_wstat64, indium_wstat64)
REPLACES(CreateFileW, indium_CreateFileW)
REPLACES(FindFirstFileW, indium_FindFirstFileW)
REPLACES(FindFirstFileExW, indium_FindFirstFileExW)
REPLACES(CopyFileExW, indium_CopyFileExW)
REPLACES(CreateDirectoryW, indium_CreateDirectoryW)
REPLACES(CreateHardLinkW, indium_CreateHardLinkW)
REPLACES(DeleteFileW, indium_DeleteFileW)
REPLACES(RemoveDirectoryW, indium_RemoveDirectoryW)
REPLACES(SetFileInformationByHandle, indium_SetFileInformationByHandle)
REPLACES(NtCreateFile, indium_NtCreateFile)
REPLACES(NtOpenFile, indium_NtOpenFile)
REPLACES(NtCreateNamedPipeFile, indium_NtCreateNamedPipeFile)
REPLACES(MoveFileExW, indium_MoveFileExW)
REPLACES(MoveFileExA, indium_MoveFileExA)
REPLACES(_wsopen, indium_wsopen)
REPLACES(_wfopen, indium_wfopen)
REPLACES(_wmkdir, indium_wmkdir)
REPLACES(_wunlink, indium_wunlink)
REPLACES(_wrmdir, indium_wrmdir)
REPLACES(_wrename, indium_wrename)
REPLACES(_sopen, indium_sopen)
REPLACES(fopen, indium_fopen)
REPLACES(_mkdir, indium_mkdir)
REPLACES(_unlink, indium_unlink)
REPLACES(unlink, indium_unlink_too)
REPLACES(_rmdir, indium_rmdir)
REPLACES(remove, indium_remove)
REPLACES(rename, indium_rename)
REPLACES(_beginthreadex, indium_beginthreadex)
REPLACES(CreateThread, indium_CreateThread)
REPLACES(pthread_create, indium_pthread_create)
REPLACES(SetDllDirectoryA, indium_SetDllDirectoryA)
REPLACES(SetConsoleCtrlHandler, indium_SetConsoleCtrlHandler)
REPLACES(signal, indium_signal)
REPLACES(system, indium_system)
REPLACES(CreateProcessW, indium_CreateProcessW)
