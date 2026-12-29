// Indium.exe of Windows: it needs no library that Windows lacks, sees that Microsoft's C++ runtime is there, which all the rest needs, and
// then runs the program, indium_app.dll, in this same process. No package has the runtime's files in it: they are not free software. Where the
// computer has none that is new enough, they are fetched from Microsoft, once, and lie beside this file from then on. When that fails, the
// user is asked to fetch the same package, and to put it there.
//
// Without a C library, as that is what may be missing. What is not of kernel32 or user32 is taken from Windows' own folder by name.
#define UNICODE
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <bcrypt.h>
#include <commctrl.h>
#include <shellapi.h>
#include <softpub.h>
#include <wincrypt.h>
#include <winhttp.h>
#include <wintrust.h>

// As new as what the program is built with (Visual Studio 2022's v143, 14.44). Address and hash are from Visual Studio's own list of packages
// (catalog.json: Microsoft.VC.14.44.17.14.CRT.Redist.<CPU>.base); the package is a zip.
#define NEEDED MAKELONG(44, 14)
#define SITE L"download.visualstudio.microsoft.com"
#ifdef _M_ARM64
#define PACKAGE L"Microsoft.VC.14.44.17.14.CRT.Redist.ARM64.base.vsix"
#define PACKAGE_HASH "fc8f37250188509818258582758a3b704810c77b6d25845486d583ea99d9aa1f"
#define PACKAGE_PATH L"/download/pr/45d3b8dd-bced-4b37-9974-142f748d710c/fc8f37250188509818258582758a3b704810c77b6d25845486d583ea99d9aa1f/" PACKAGE
#else
#define PACKAGE L"Microsoft.VC.14.44.17.14.CRT.Redist.X64.base.vsix"
#define PACKAGE_HASH "4aaf54db0bfc9435f7c3660e1a00237a4b556042bfeea64bde44c2e0194e6ee5"
#define PACKAGE_PATH L"/download/pr/45d3b8dd-bced-4b37-9974-142f748d710c/4aaf54db0bfc9435f7c3660e1a00237a4b556042bfeea64bde44c2e0194e6ee5/" PACKAGE
#endif
// For trials of what happens then: another host (package.ps1 has no such thing).
#ifdef TRIAL_SITE
#undef SITE
#define SITE TRIAL_SITE
#endif

// Each needs those before it.
static const struct file {
    const WCHAR *name;
    const char *hash; // of the one in the package
} files[] = {
#ifdef _M_ARM64
    // (vcruntime140_1.dll is in that package, too, but for x64's programs.)
    {L"vcruntime140.dll", "d8a8513921544569837e400d37cc71302819967ae6defa932266a7ecb41dbaf9"},
    {L"msvcp140.dll", "045faeab0b5710816ae160ea20dae8495ffc11bb51feca15d22aaf7ff3752cb3"},
#else
    {L"vcruntime140.dll", "d5e4d9a3e835fa679450145d6a7d94e36573a509317111904d9b3712c30d9066"},
    {L"vcruntime140_1.dll", "1f2d41c4aa5db0bc33ebf7b66d72943a817d7ce6cbe880502a9403823633093f"},
    {L"msvcp140.dll", "0f885b509a685d2bbfa652fed26b5fb31d88fbdab0a978c641d1c7b8aa460aa9"},
#endif
};
enum { FILES = sizeof files / sizeof *files, LARGEST = 32 << 20 };

// MARK: Small things

// (The compiler asks for these two by itself.)
__attribute__((no_builtin)) void *memcpy(void *to, const void *from, size_t size) {
    for (size_t i = 0; i < size; i++)
        ((char *) to)[i] = ((const char *) from)[i];
    return to;
}
__attribute__((no_builtin)) void *memset(void *to, int byte, size_t size) {
    for (size_t i = 0; i < size; i++)
        ((char *) to)[i] = (char) byte;
    return to;
}

static void *room(size_t size) {
    void *made = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, size);
    if (made == NULL)
        ExitProcess(ERROR_NOT_ENOUGH_MEMORY);
    return made;
}
static void let_go(void *it) {
    if (it != NULL)
        HeapFree(GetProcessHeap(), 0, it);
}

static WCHAR *joined(const WCHAR *a, const WCHAR *b, const WCHAR *c) {
    WCHAR *made = room(((size_t) lstrlenW(a) + (size_t) lstrlenW(b) + (size_t) lstrlenW(c) + 1) * sizeof *made);
    lstrcatW(lstrcatW(lstrcatW(made, a), b), c);
    return made;
}

static BOOL begins(const WCHAR *text, const WCHAR *with) {
    while (*with != 0)
        if (*text++ != *with++)
            return FALSE;
    return TRUE;
}
static BOOL has(const WCHAR *text, const WCHAR *what) {
    for (; *text != 0; text++)
        if (begins(text, what))
            return TRUE;
    return FALSE;
}

static HMODULE system_library(const WCHAR *name) { return LoadLibraryExW(name, NULL, LOAD_LIBRARY_SEARCH_SYSTEM32); }
/// A function of one of Windows' libraries, by the name it has in the headers.
#define TAKE(library, name) __typeof__(name) *const p##name = (__typeof__(name) *) (void *) GetProcAddress(system_library(library), #name)

/// This program's folder, with a "\" at its end.
static WCHAR *folder;

/// All of a file. NULL: GetLastError.
static BYTE *contents(const WCHAR *path, DWORD *size) {
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, NULL);
    if (file == INVALID_HANDLE_VALUE)
        return NULL;
    LARGE_INTEGER length;
    BYTE *bytes = NULL;
    if (GetFileSizeEx(file, &length) && length.QuadPart > 0 && length.QuadPart <= LARGEST) {
        bytes = room((size_t) length.QuadPart);
        if (!ReadFile(file, bytes, (DWORD) length.QuadPart, size, NULL) || *size != (DWORD) length.QuadPart) {
            let_go(bytes);
            bytes = NULL;
        }
    }
    CloseHandle(file);
    return bytes;
}

static BOOL is_hash(const BYTE *bytes, DWORD size, const char *hash) {
    TAKE(L"bcrypt.dll", BCryptHash);
    BYTE made[32];
    if (pBCryptHash == NULL || pBCryptHash(BCRYPT_SHA256_ALG_HANDLE, NULL, 0, (BYTE *) bytes, size, made, sizeof made) != 0)
        return FALSE;
    for (int i = 0; i < 64; i++)
        if ("0123456789abcdef"[i % 2 == 0 ? made[i / 2] >> 4 : made[i / 2] & 15] != hash[i])
            return FALSE;
    return TRUE;
}

// MARK: Whose a file is

/// Windows' own judgment of the signature, without asking anybody elsewhere; and that it leads to Microsoft's root.
static BOOL is_microsofts(const WCHAR *path) {
    TAKE(L"wintrust.dll", WinVerifyTrust);
    TAKE(L"wintrust.dll", WTHelperProvDataFromStateData);
    TAKE(L"wintrust.dll", WTHelperGetProvSignerFromChain);
    TAKE(L"crypt32.dll", CertVerifyCertificateChainPolicy);
    if (pWinVerifyTrust == NULL || pWTHelperProvDataFromStateData == NULL || pWTHelperGetProvSignerFromChain == NULL || pCertVerifyCertificateChainPolicy == NULL)
        return FALSE;
    WINTRUST_FILE_INFO file = {.cbStruct = sizeof file, .pcwszFilePath = path};
    WINTRUST_DATA data = {
        .cbStruct = sizeof data, .dwUIChoice = WTD_UI_NONE, .fdwRevocationChecks = WTD_REVOKE_NONE, .dwUnionChoice = WTD_CHOICE_FILE, .pFile = &file,
        .dwStateAction = WTD_STATEACTION_VERIFY, .dwProvFlags = WTD_CACHE_ONLY_URL_RETRIEVAL,
    };
    GUID action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    BOOL is = pWinVerifyTrust(INVALID_HANDLE_VALUE, &action, &data) == 0;
    if (is) {
        CRYPT_PROVIDER_DATA *provider = pWTHelperProvDataFromStateData(data.hWVTStateData);
        CRYPT_PROVIDER_SGNR *signer = provider != NULL ? pWTHelperGetProvSignerFromChain(provider, 0, FALSE, 0) : NULL;
        is = FALSE;
        // Its older root, and that of 2011.
        for (int i = 0; i < 2 && signer != NULL && !is; i++) {
            CERT_CHAIN_POLICY_PARA parameters = {.cbSize = sizeof parameters, .dwFlags = i == 0 ? 0 : MICROSOFT_ROOT_CERT_CHAIN_POLICY_CHECK_APPLICATION_ROOT_FLAG};
            CERT_CHAIN_POLICY_STATUS status = {.cbSize = sizeof status};
            is = pCertVerifyCertificateChainPolicy(CERT_CHAIN_POLICY_MICROSOFT_ROOT, signer->pChainContext, &parameters, &status) && status.dwError == 0;
        }
    }
    data.dwStateAction = WTD_STATEACTION_CLOSE;
    pWinVerifyTrust(INVALID_HANDLE_VALUE, &action, &data);
    return is;
}

static BOOL is_new_enough(const WCHAR *path) {
    TAKE(L"version.dll", GetFileVersionInfoSizeW);
    TAKE(L"version.dll", GetFileVersionInfoW);
    TAKE(L"version.dll", VerQueryValueW);
    DWORD ignored, size = pGetFileVersionInfoSizeW != NULL ? pGetFileVersionInfoSizeW(path, &ignored) : 0;
    if (size == 0)
        return FALSE;
    void *all = room(size);
    VS_FIXEDFILEINFO *info = NULL;
    UINT length = 0;
    BOOL is = pGetFileVersionInfoW(path, 0, size, all) && pVerQueryValueW(all, L"\\", (void **) &info, &length) && info->dwFileVersionMS >= NEEDED;
    let_go(all);
    return is;
}

static BOOL is_good(const WCHAR *path, const char *hash) {
    DWORD size = 0;
    BYTE *bytes = contents(path, &size);
    if (bytes == NULL)
        return FALSE;
    BOOL is = is_hash(bytes, size, hash);
    let_go(bytes);
    // Another version that somebody put there.
    return is || (is_new_enough(path) && is_microsofts(path));
}

/// Loads the runtime: the one beside this program, or else the computer's. Whoever needs it later gets the one that is loaded, Java too.
static BOOL runtime_is_there(void) {
    WCHAR *windows = room((MAX_PATH + 2) * sizeof *windows);
    lstrcatW(GetSystemDirectoryW(windows, MAX_PATH) != 0 ? windows : folder, L"\\");
    BOOL is = FALSE;
    for (int place = 0; place < 2 && !is; place++) {
        is = TRUE;
        for (int i = 0; i < FILES && is; i++) {
            WCHAR *path = joined(place == 0 ? folder : windows, files[i].name, L"");
            is = place == 0 ? is_good(path, files[i].hash) : is_new_enough(path);
            let_go(path);
        }
        // (The computer's may be for another processor than this program.)
        for (int i = 0; i < FILES && is; i++) {
            WCHAR *path = joined(place == 0 ? folder : windows, files[i].name, L"");
            is = LoadLibraryExW(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH) != NULL;
            let_go(path);
        }
    }
    let_go(windows);
    return is;
}

// MARK: Out of the package (a zip; RFC 1951)

struct stream {
    const BYTE *at, *end;
    BYTE *out;
    DWORD size, done, held;
    int count;
    BOOL is_bad;
};
struct code {
    USHORT count[16], symbol[288];
};

static DWORD take_bits(struct stream *s, int count) {
    while (s->count < count) {
        if (s->at == s->end) {
            s->is_bad = TRUE;
            return 0;
        }
        s->held |= (DWORD) *s->at++ << s->count;
        s->count += 8;
    }
    DWORD bits = s->held & ((1u << count) - 1);
    s->held >>= count;
    s->count -= count;
    return bits;
}

static void make_code(struct code *code, const BYTE *lengths, int count) {
    USHORT next[16];
    memset(code, 0, sizeof *code);
    for (int i = 0; i < count; i++)
        code->count[lengths[i]]++;
    code->count[0] = 0;
    next[1] = 0;
    for (int i = 1; i < 15; i++)
        next[i + 1] = (USHORT) (next[i] + code->count[i]);
    for (int i = 0; i < count; i++)
        if (lengths[i] != 0)
            code->symbol[next[lengths[i]]++] = (USHORT) i;
}

static int symbol(struct stream *s, const struct code *code) {
    int value = 0, first = 0, index = 0;
    for (int length = 1; length < 16; length++) {
        value |= (int) take_bits(s, 1);
        int count = code->count[length];
        if (value - first < count)
            return code->symbol[index + value - first];
        index += count;
        first = (first + count) << 1;
        value <<= 1;
    }
    s->is_bad = TRUE;
    return 0;
}

static void copy_out(struct stream *s, const struct code *lengths, const struct code *distances) {
    static const USHORT length_from[] = {3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
    static const BYTE length_more[] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
    static const USHORT distance_from[] = {1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
    static const BYTE distance_more[] = {0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};
    for (;;) {
        int what = symbol(s, lengths);
        if (s->is_bad || what == 256)
            return;
        if (what < 256) {
            if ((s->is_bad = s->done == s->size))
                return;
            s->out[s->done++] = (BYTE) what;
            continue;
        }
        if ((s->is_bad = (what -= 257) > 28))
            return;
        DWORD length = length_from[what] + take_bits(s, length_more[what]);
        int far_away = symbol(s, distances);
        if (s->is_bad || (s->is_bad = far_away > 29))
            return;
        DWORD distance = distance_from[far_away] + take_bits(s, distance_more[far_away]);
        if (s->is_bad || (s->is_bad = distance > s->done || length > s->size - s->done))
            return;
        for (; length > 0; length--, s->done++)
            s->out[s->done] = s->out[s->done - distance];
    }
}

/// `out` has just as much room as there is.
static BOOL inflate(const BYTE *from, DWORD count, BYTE *out, DWORD size) {
    static const BYTE order[] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};
    struct stream s = {.at = from, .end = from + count, .out = out, .size = size};
    struct code *lengths = room(sizeof *lengths), *distances = room(sizeof *distances);
    BYTE each[320];
    BOOL is_last = FALSE;
    while (!is_last && !s.is_bad) {
        is_last = take_bits(&s, 1) != 0;
        DWORD kind = take_bits(&s, 2);
        memset(each, 0, sizeof each);
        if (kind == 0) {
            s.held = 0, s.count = 0;
            if ((s.is_bad = s.end - s.at < 4))
                break;
            DWORD length = s.at[0] | (DWORD) s.at[1] << 8;
            s.at += 4;
            if ((s.is_bad = (DWORD) (s.end - s.at) < length || length > s.size - s.done))
                break;
            memcpy(s.out + s.done, s.at, length);
            s.at += length, s.done += length;
        } else if (kind == 1) {
            for (int i = 0; i < 288; i++)
                each[i] = i < 144 ? 8 : i < 256 ? 9 : i < 280 ? 7 : 8;
            make_code(lengths, each, 288);
            memset(each, 5, 30);
            make_code(distances, each, 30);
            copy_out(&s, lengths, distances);
        } else if (kind == 2) {
            int literals = (int) take_bits(&s, 5) + 257, far_ones = (int) take_bits(&s, 5) + 1, given = (int) take_bits(&s, 4) + 4;
            for (int i = 0; i < given; i++)
                each[order[i]] = (BYTE) take_bits(&s, 3);
            make_code(lengths, each, 19);
            memset(each, 0, sizeof each);
            for (int i = 0; i < literals + far_ones && !s.is_bad;) {
                int what = symbol(&s, lengths);
                if (what < 16) {
                    each[i++] = (BYTE) what;
                    continue;
                }
                BYTE again = what == 16 && i > 0 ? each[i - 1] : 0;
                int times = what == 16 ? 3 + (int) take_bits(&s, 2) : what == 17 ? 3 + (int) take_bits(&s, 3) : 11 + (int) take_bits(&s, 7);
                if ((s.is_bad = s.is_bad || i + times > literals + far_ones))
                    break;
                while (times-- > 0)
                    each[i++] = again;
            }
            make_code(lengths, each, literals < 288 ? literals : 288);
            make_code(distances, each + literals, far_ones);
            if (!s.is_bad)
                copy_out(&s, lengths, distances);
        } else
            s.is_bad = TRUE;
    }
    let_go(lengths);
    let_go(distances);
    return !s.is_bad && s.done == s.size;
}

static DWORD number(const BYTE *at, int bytes) {
    DWORD value = 0;
    while (bytes-- > 0)
        value = value << 8 | at[bytes];
    return value;
}

/// A file of the archive, from its folder "Microsoft.VC143.CRT". NULL: it has none.
static BYTE *unpacked(const BYTE *zip, DWORD size, const WCHAR *name, DWORD *length) {
    static const char inside[] = "/Microsoft.VC143.CRT/";
    DWORD end = size < 22 ? 0 : size - 22;
    while (end > 0 && number(zip + end, 4) != 0x06054b50)
        end--;
    if (end == 0)
        return NULL;
    DWORD count = number(zip + end + 10, 2), at = number(zip + end + 16, 4), letters = (DWORD) lstrlenW(name), before = sizeof inside - 1;
    for (; count > 0 && at < end && end - at >= 46 && number(zip + at, 4) == 0x02014b50; count--) {
        DWORD packed = number(zip + at + 20, 4), whole = number(zip + at + 24, 4), path = number(zip + at + 28, 2), local = number(zip + at + 42, 4);
        BOOL is = path >= before + letters && path <= end - at - 46;
        for (DWORD i = 0; i < before + letters && is; i++)
            is = zip[at + 46 + path - before - letters + i] == (i < before ? (BYTE) inside[i] : (BYTE) name[i - before]);
        if (is && whole > 0 && whole <= LARGEST && local < size - 30 && number(zip + at + 10, 2) == 8) {
            DWORD data = local + 30 + number(zip + local + 26, 2) + number(zip + local + 28, 2);
            BYTE *out = room(whole);
            if (data <= size && packed <= size - data && inflate(zip + data, packed, out, whole)) {
                *length = whole;
                return out;
            }
            let_go(out);
            return NULL;
        }
        at += 46 + path + number(zip + at + 30, 2) + number(zip + at + 32, 2);
    }
    return NULL;
}

/// Puts the package's files beside this program. Each is there only when it is whole and has been looked at. 0, or what is wrong.
static DWORD unpack(const BYTE *zip, DWORD size) {
    if (!is_hash(zip, size, PACKAGE_HASH))
        return (DWORD) TRUST_E_BAD_DIGEST;
    DWORD error = 0;
    for (int i = 0; i < FILES && error == 0; i++) {
        DWORD length = 0, written = 0;
        BYTE *bytes = unpacked(zip, size, files[i].name, &length);
        if (bytes == NULL || !is_hash(bytes, length, files[i].hash)) {
            let_go(bytes);
            return (DWORD) TRUST_E_BAD_DIGEST;
        }
        WCHAR *path = joined(folder, files[i].name, L""), *part = joined(path, L".part", L"");
        HANDLE file = CreateFileW(part, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL);
        if (file == INVALID_HANDLE_VALUE || !WriteFile(file, bytes, length, &written, NULL) || !FlushFileBuffers(file))
            error = GetLastError();
        if (file != INVALID_HANDLE_VALUE)
            CloseHandle(file);
        if (error == 0 && !is_microsofts(part))
            error = (DWORD) TRUST_E_BAD_DIGEST;
        if (error == 0 && !MoveFileExW(part, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            error = GetLastError();
        if (error != 0)
            DeleteFileW(part);
        let_go(part);
        let_go(path);
        let_go(bytes);
    }
    return error;
}

// MARK: What the user reads

/// The app's texts in the language that the app takes, too (DesktopPlatform.languages).
static WCHAR *texts;

static void find_texts(void) {
    WCHAR *names = room(2048 * sizeof *names);
    ULONG count = 0, size = 2048;
    if (!GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, names, &size))
        count = 0;
    WCHAR *name = names;
    for (ULONG i = 0; i <= count && texts == NULL; i++, name += lstrlenW(name) + 1) {
        WCHAR ours[8] = L"en";
        if (i < count && begins(name, L"zh"))
            lstrcpyW(ours, has(name, L"Hant") || has(name, L"TW") || has(name, L"HK") || has(name, L"MO") ? L"zh-Hant" : L"zh-Hans");
        else if (i < count && begins(name, L"pt"))
            lstrcpyW(ours, L"pt-BR");
        else if (i < count && lstrlenW(name) >= 2 && (name[2] == 0 || name[2] == L'-'))
            lstrcpynW(ours, name, 3);
        else if (i < count)
            continue;
        WCHAR *there = joined(folder, L"app\\files\\Languages\\", ours), *path = joined(there, L"\\Localizable.strings", L"");
        DWORD length = 0;
        BYTE *bytes = contents(path, &length);
        if (bytes != NULL) {
            int wide = MultiByteToWideChar(CP_UTF8, 0, (char *) bytes, (int) length, NULL, 0);
            texts = room(((size_t) wide + 1) * sizeof *texts);
            MultiByteToWideChar(CP_UTF8, 0, (char *) bytes, (int) length, texts, wide);
        }
        let_go(bytes);
        let_go(path);
        let_go(there);
    }
    let_go(names);
}

/// `"key" = "text";`, each on a line of its own. The key is the English (scripts/check-localization.py reads them here).
static WCHAR *t(const char *key) {
    int letters = lstrlenA(key);
    WCHAR *found = room(((size_t) letters + 7) * sizeof *found);
    found[0] = L'"';
    MultiByteToWideChar(CP_UTF8, 0, key, letters, found + 1, letters);
    lstrcatW(found, L"\" = \"");
    for (const WCHAR *line = texts; line != NULL && *line != 0;) {
        if (begins(line, found)) {
            const WCHAR *from = line + lstrlenW(found);
            size_t length = 0;
            while (from[length] != 0 && from[length] != L'"' && from[length] != L'\n')
                length += from[length] == L'\\' && from[length + 1] != 0 ? 2 : 1;
            WCHAR *text = room((length + 1) * sizeof *text), *to = text;
            for (size_t i = 0; i < length; i++)
                *to++ = from[i] == L'\\' ? from[++i] : from[i];
            let_go(found);
            return text;
        }
        while (*line != 0 && *line++ != L'\n') {}
    }
    found[letters + 1] = 0;
    return found + 1;
}

/// The text with something in place of its "%@".
static WCHAR *with(const WCHAR *text, const WCHAR *what) {
    WCHAR *made = joined(text, what, L"");
    int i = 0;
    while (text[i] != 0 && !begins(text + i, L"%@"))
        i++;
    if (text[i] != 0) {
        made[i] = 0;
        lstrcatW(lstrcatW(made, what), text + i + 2);
    }
    return made;
}

/// Windows' own words for an error; HTTP's codes have a number only.
static WCHAR *reason(DWORD error, DWORD status) {
    WCHAR *made = room(1024 * sizeof *made);
    if (status != 0)
        wsprintfW(made, L"HTTP %u", status);
    else if (FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_FROM_HMODULE | FORMAT_MESSAGE_IGNORE_INSERTS, system_library(L"winhttp.dll"), error, 0, made, 1000, NULL) == 0)
        wsprintfW(made, L"0x%08X", error);
    for (int end = lstrlenW(made); end > 0 && made[end - 1] <= L' ';)
        made[--end] = 0;
    return made;
}

// MARK: Fetching it

static struct {
    volatile LONG is_over, is_unwanted, percent;
    DWORD error, status;
} fetch;

static DWORD WINAPI fetching(void *unused) {
    (void) unused;
    TAKE(L"winhttp.dll", WinHttpOpen);
    TAKE(L"winhttp.dll", WinHttpSetTimeouts);
    TAKE(L"winhttp.dll", WinHttpConnect);
    TAKE(L"winhttp.dll", WinHttpOpenRequest);
    TAKE(L"winhttp.dll", WinHttpSendRequest);
    TAKE(L"winhttp.dll", WinHttpReceiveResponse);
    TAKE(L"winhttp.dll", WinHttpQueryHeaders);
    TAKE(L"winhttp.dll", WinHttpReadData);
    TAKE(L"winhttp.dll", WinHttpCloseHandle);
    fetch.error = fetch.status = 0;
    fetch.percent = 0;
    // (In the user's proxy, if there is one.)
    HINTERNET session = pWinHttpOpen(L"Indium", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, NULL, NULL, 0), connection = NULL, request = NULL;
    BYTE *bytes = NULL;
    DWORD got = 0, size = 0, some = 0, four = sizeof size;
    if (session != NULL && pWinHttpSetTimeouts(session, 15000, 15000, 30000, 30000) && (connection = pWinHttpConnect(session, SITE, INTERNET_DEFAULT_HTTPS_PORT, 0)) != NULL
        && (request = pWinHttpOpenRequest(connection, L"GET", PACKAGE_PATH, NULL, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE)) != NULL
        && pWinHttpSendRequest(request, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0) && pWinHttpReceiveResponse(request, NULL)
        && pWinHttpQueryHeaders(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, NULL, &fetch.status, &four, NULL)) {
        if (fetch.status == 200) {
            fetch.status = 0;
            four = sizeof size;
            if (!pWinHttpQueryHeaders(request, WINHTTP_QUERY_CONTENT_LENGTH | WINHTTP_QUERY_FLAG_NUMBER, NULL, &size, &four, NULL))
                size = 0;
            bytes = room(LARGEST);
            do {
                if (!pWinHttpReadData(request, bytes + got, LARGEST - got < 65536 ? LARGEST - got : 65536, &some)) {
                    fetch.error = GetLastError();
                    break;
                }
                got += some;
                if (size > 0)
                    fetch.percent = (LONG) (got / (size / 100 + 1));
            } while (some > 0 && got < LARGEST);
            if (fetch.error == 0 && !fetch.is_unwanted)
                fetch.error = unpack(bytes, got);
        }
    } else
        fetch.error = GetLastError();
    if (request != NULL)
        pWinHttpCloseHandle(request);
    if (connection != NULL)
        pWinHttpCloseHandle(connection);
    if (session != NULL)
        pWinHttpCloseHandle(session);
    let_go(bytes);
    fetch.is_over = 1;
    return 0;
}

/// A package that the user put beside this program. NULL: there is none. Else "" if it was the right one, or the name of one that is not.
static WCHAR *by_hand(DWORD *error) {
    WCHAR *all = joined(folder, L"*.vsix", L""), *other = NULL;
    WIN32_FIND_DATAW found;
    HANDLE search = FindFirstFileW(all, &found);
    let_go(all);
    if (search == INVALID_HANDLE_VALUE)
        return NULL;
    BOOL is_done = FALSE;
    do {
        WCHAR *path = joined(folder, found.cFileName, L"");
        DWORD size = 0;
        BYTE *bytes = contents(path, &size);
        if (bytes != NULL && is_hash(bytes, size, PACKAGE_HASH)) {
            *error = unpack(bytes, size);
            is_done = TRUE;
        } else if (other == NULL)
            other = joined(found.cFileName, L"", L"");
        let_go(bytes);
        let_go(path);
    } while (!is_done && FindNextFileW(search, &found));
    FindClose(search);
    return is_done ? joined(L"", L"", L"") : other;
}

enum { DOWNLOAD = 101, OPEN_FOLDER = 102, AGAIN = 103 };

static HRESULT CALLBACK heard(HWND window, UINT what, WPARAM a, LPARAM b, LONG_PTR waits) {
    (void) b;
    TAKE(L"shell32.dll", ShellExecuteW);
    if (what == TDN_TIMER && waits) {
        SendMessageW(window, TDM_SET_PROGRESS_BAR_POS, (WPARAM) fetch.percent, 0);
        if (fetch.is_over) {
            // Else the program's window opens behind the others: it comes a while after this one is gone.
            AllowSetForegroundWindow(GetCurrentProcessId());
            SendMessageW(window, TDM_CLICK_BUTTON, IDCANCEL, 0);
        }
    } else if (what == TDN_BUTTON_CLICKED && a == DOWNLOAD) {
        pShellExecuteW(window, NULL, L"https://" SITE PACKAGE_PATH, NULL, NULL, SW_SHOWNORMAL);
        return S_FALSE;
    } else if (what == TDN_BUTTON_CLICKED && a == OPEN_FOLDER) {
        pShellExecuteW(window, NULL, folder, NULL, NULL, SW_SHOWNORMAL);
        return S_FALSE;
    }
    return S_OK;
}

static int ask(const WCHAR *title, const WCHAR *text, BOOL waits) {
    // The newer dialogs, for this alone: what else there is in the process keeps those it had.
    ACTCTXW context = {.cbSize = sizeof context, .dwFlags = ACTCTX_FLAG_HMODULE_VALID | ACTCTX_FLAG_RESOURCE_NAME_VALID, .lpResourceName = MAKEINTRESOURCEW(2), .hModule = GetModuleHandleW(NULL)};
    HANDLE dialogs = CreateActCtxW(&context);
    ULONG_PTR cookie = 0;
    BOOL is_active = dialogs != INVALID_HANDLE_VALUE && ActivateActCtx(dialogs, &cookie);
    __typeof__(TaskDialogIndirect) *show = (__typeof__(TaskDialogIndirect) *) (void *) GetProcAddress(LoadLibraryW(L"comctl32.dll"), "TaskDialogIndirect");
    TASKDIALOG_BUTTON buttons[] = {{DOWNLOAD, t("Download in Browser")}, {OPEN_FOLDER, t("Open Folder")}, {AGAIN, t("Try Again")}};
    TASKDIALOGCONFIG config = {
        .cbSize = sizeof config, .hInstance = GetModuleHandleW(NULL), .pszWindowTitle = L"Indium", .pszMainIcon = MAKEINTRESOURCEW(1), .pszMainInstruction = title, .pszContent = text,
        .dwFlags = TDF_ALLOW_DIALOG_CANCELLATION | TDF_SIZE_TO_CONTENT | (waits ? TDF_SHOW_PROGRESS_BAR | TDF_CALLBACK_TIMER : TDF_USE_COMMAND_LINKS),
        .dwCommonButtons = waits ? TDCBF_CANCEL_BUTTON : TDCBF_CLOSE_BUTTON, .pButtons = buttons, .cButtons = waits ? 0 : ARRAYSIZE(buttons), .nDefaultButton = AGAIN,
        .pfCallback = heard, .lpCallbackData = waits,
    };
    int pressed = 0;
    if (show == NULL || FAILED(show(&config, &pressed, NULL, NULL)))
        pressed = MessageBoxW(NULL, text != NULL ? text : title, L"Indium", waits ? MB_OK : MB_RETRYCANCEL | MB_ICONERROR) == IDRETRY ? AGAIN : IDCANCEL;
    if (is_active)
        DeactivateActCtx(0, cookie);
    return pressed;
}

/// False: the user gave up.
static BOOL get_runtime(void) {
    find_texts();
    for (;;) {
        DWORD error = 0;
        WCHAR *found = by_hand(&error), *why = NULL;
        BOOL is_right = found != NULL && found[0] == 0;
        if (is_right && error == 0 && runtime_is_there())
            return TRUE;
        if (!is_right) {
            fetch.is_over = 0;
            HANDLE thread = CreateThread(NULL, 0, fetching, NULL, 0, NULL);
            if (thread == NULL)
                return FALSE;
            ask(t("Downloading Microsoft Visual C++ Runtime"), NULL, TRUE);
            if (!fetch.is_over) {
                // The user does not want to wait. (What is written now is finished; before that nothing is on the disk.)
                fetch.is_unwanted = 1;
                WaitForSingleObject(thread, 2000);
                return FALSE;
            }
            CloseHandle(thread);
            if (fetch.error == 0 && fetch.status == 0 && runtime_is_there())
                return TRUE;
            error = fetch.error;
        }
        why = found != NULL && !is_right ? with(t("This is a different file: %@"), found) : reason(error != 0 ? error : (DWORD) ERROR_MOD_NOT_FOUND, is_right ? 0 : fetch.status);
        WCHAR *said = joined(why, L"\n\n", t("Download this file and put it next to Indium.exe:")), *text = joined(said, L"\n", PACKAGE);
        if (ask(t("Couldn't download Microsoft Visual C++ Runtime"), text, FALSE) != AGAIN)
            return FALSE;
        let_go(text);
        let_go(said);
        let_go(why);
        let_go(found);
    }
}

// MARK: The program

/// What the program's `main` gets, in UTF-8.
static char **words(int *count) {
    TAKE(L"shell32.dll", CommandLineToArgvW);
    LPWSTR *given = pCommandLineToArgvW(GetCommandLineW(), count);
    char **made = room(((size_t) *count + 1) * sizeof *made);
    for (int i = 0; i < *count; i++) {
        int size = WideCharToMultiByte(CP_UTF8, 0, given[i], -1, NULL, 0, NULL, NULL);
        made[i] = room((size_t) size);
        WideCharToMultiByte(CP_UTF8, 0, given[i], -1, made[i], size, NULL, NULL);
    }
    return made;
}

void begin(void) {
    folder = room(32768 * sizeof *folder);
    DWORD end = GetModuleFileNameW(NULL, folder, 32767);
    while (end > 0 && folder[end - 1] != L'\\')
        end--;
    folder[end] = 0;
    // A trial of the video hardware (FFmpeg.guardVideo): the program that runs has the runtime already, and nobody is told or asked anything.
    BOOL is_trial = has(GetCommandLineW(), L" --try-video ");
    if (!runtime_is_there()) {
        if (is_trial)
            ExitProcess(ERROR_MOD_NOT_FOUND);
        // Of several that are started at once, one gets it.
        HANDLE turn = CreateMutexW(NULL, FALSE, L"Local\\Indium.runtime");
        if (turn != NULL)
            WaitForSingleObject(turn, INFINITE);
        if (!runtime_is_there() && !get_runtime())
            ExitProcess(ERROR_CANCELLED);
        if (turn != NULL) {
            ReleaseMutex(turn);
            CloseHandle(turn);
        }
    }
    WCHAR *program = joined(folder, L"indium_app.dll", L"");
    HMODULE module = LoadLibraryExW(program, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    int (*start)(int, char **) = module != NULL ? (int (*)(int, char **)) (void *) GetProcAddress(module, "main") : NULL;
    if (start == NULL) {
        DWORD error = GetLastError();
        if (!is_trial)
            MessageBoxW(NULL, joined(L"indium_app.dll\n", reason(error, 0), L""), L"Indium", MB_ICONERROR | MB_OK);
        ExitProcess(error);
    }
    int count = 0;
    char **given = words(&count);
    ExitProcess((UINT) start(count, given));
}
