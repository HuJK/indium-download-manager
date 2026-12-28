#ifdef _WIN32
#include "CIndiumDesktop.h"

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
#include <dpapi.h>
#include <knownfolders.h>
#include <powrprof.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <winhttp.h>

static wchar_t *wide(const char *text) {
    int size = MultiByteToWideChar(CP_UTF8, 0, text, -1, NULL, 0);
    wchar_t *made = size > 0 ? malloc((size_t) size * sizeof *made) : NULL;
    if (made != NULL)
        MultiByteToWideChar(CP_UTF8, 0, text, -1, made, size);
    return made;
}

static char *narrow(const wchar_t *text) {
    int size = WideCharToMultiByte(CP_UTF8, 0, text, -1, NULL, 0, NULL, NULL);
    char *made = size > 0 ? malloc((size_t) size) : NULL;
    if (made != NULL)
        WideCharToMultiByte(CP_UTF8, 0, text, -1, made, size, NULL, NULL);
    return made;
}

bool indium_open(const char *what) {
    wchar_t *place = wide(what);
    if (place == NULL)
        return false;
    HRESULT com = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    INT_PTR code = (INT_PTR) ShellExecuteW(NULL, NULL, place, NULL, NULL, SW_SHOWNORMAL);
    if (SUCCEEDED(com))
        CoUninitialize();
    free(place);
    return code > 32;
}

bool indium_reveal(const char *const *files, int count) {
    if (count <= 0)
        return false;
    HRESULT com = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    PIDLIST_ABSOLUTE *items = calloc((size_t) count, sizeof *items);
    int known = 0;
    for (int i = 0; items != NULL && i < count; i++) {
        wchar_t *path = wide(files[i]);
        if (path != NULL && (items[known] = ILCreateFromPathW(path)) != NULL)
            known++;
        free(path);
    }
    HRESULT done = E_FAIL;
    if (known > 0) {
        PIDLIST_ABSOLUTE folder = ILCloneFull(items[0]);
        if (folder != NULL && ILRemoveLastID(folder)) {
            LPCITEMIDLIST *children = calloc((size_t) known, sizeof *children);
            if (children != NULL) {
                for (int i = 0; i < known; i++)
                    children[i] = ILFindLastID(items[i]);
                done = SHOpenFolderAndSelectItems(folder, (UINT) known, children, 0);
                free(children);
            }
        }
        ILFree(folder);
    }
    for (int i = 0; i < known; i++)
        ILFree(items[i]);
    free(items);
    if (SUCCEEDED(com))
        CoUninitialize();
    return SUCCEEDED(done);
}

char *indium_pick(const char *start, const char *endings) {
    HRESULT com = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    IFileOpenDialog *dialog = NULL;
    IShellItemArray *picked = NULL;
    char *paths = NULL;
    if (SUCCEEDED(CoCreateInstance(&CLSID_FileOpenDialog, NULL, CLSCTX_INPROC_SERVER, &IID_IFileOpenDialog, (void **) &dialog))) {
        DWORD options = 0;
        IFileOpenDialog_GetOptions(dialog, &options);
        IFileOpenDialog_SetOptions(dialog, options | FOS_FORCEFILESYSTEM | (endings != NULL ? FOS_ALLOWMULTISELECT | FOS_FILEMUSTEXIST : FOS_PICKFOLDERS));
        wchar_t *pattern = endings != NULL ? wide(endings) : NULL, *folder = start != NULL ? wide(start) : NULL;
        if (pattern != NULL) {
            COMDLG_FILTERSPEC filter = {pattern, pattern};
            IFileOpenDialog_SetFileTypes(dialog, 1, &filter);
        }
        IShellItem *place = NULL;
        if (folder != NULL && SUCCEEDED(SHCreateItemFromParsingName(folder, NULL, &IID_IShellItem, (void **) &place))) {
            IFileOpenDialog_SetFolder(dialog, place);
            IShellItem_Release(place);
        }
        // Over the app's window, where the user is.
        HWND front = GetForegroundWindow();
        DWORD process = 0;
        GetWindowThreadProcessId(front, &process);
        if (SUCCEEDED(IFileOpenDialog_Show(dialog, process == GetCurrentProcessId() ? front : NULL)) && SUCCEEDED(IFileOpenDialog_GetResults(dialog, &picked))) {
            DWORD count = 0;
            size_t length = 0;
            IShellItemArray_GetCount(picked, &count);
            for (DWORD i = 0; i < count; i++) {
                IShellItem *item = NULL;
                wchar_t *name = NULL;
                if (FAILED(IShellItemArray_GetItemAt(picked, i, &item)))
                    continue;
                char *path = SUCCEEDED(IShellItem_GetDisplayName(item, SIGDN_FILESYSPATH, &name)) ? narrow(name) : NULL;
                char *longer = path != NULL ? realloc(paths, length + strlen(path) + 2) : NULL;
                if (longer != NULL) {
                    paths = longer;
                    length += (size_t) sprintf_s(paths + length, strlen(path) + 2, "%s\n", path);
                }
                free(path);
                CoTaskMemFree(name);
                IShellItem_Release(item);
            }
            IShellItemArray_Release(picked);
        }
        free(pattern);
        free(folder);
        IFileOpenDialog_Release(dialog);
    }
    if (SUCCEEDED(com))
        CoUninitialize();
    return paths;
}

static bool put(UINT format, const void *data, size_t size) {
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, size);
    if (memory == NULL)
        return false;
    memcpy(GlobalLock(memory), data, size);
    GlobalUnlock(memory);
    // The system's from now on.
    if (SetClipboardData(format, memory) != NULL)
        return true;
    GlobalFree(memory);
    return false;
}

bool indium_copy(const char *text, const char *html) {
    // Another program may be at it.
    bool open = false;
    for (int i = 0; i < 20 && !(open = OpenClipboard(NULL)); i++)
        Sleep(10);
    if (!open)
        return false;
    EmptyClipboard();
    wchar_t *plain = wide(text);
    bool done = plain != NULL && put(CF_UNICODETEXT, plain, (wcslen(plain) + 1) * sizeof *plain);
    free(plain);
    if (html != NULL) {
        // Its head says where, in bytes, things begin and end.
        static const char head[] = "Version:0.9\r\nStartHTML:%010zu\r\nEndHTML:%010zu\r\nStartFragment:%010zu\r\nEndFragment:%010zu\r\n";
        static const char before[] = "<html><body><!--StartFragment-->", after[] = "<!--EndFragment--></body></html>";
        size_t start = (size_t) snprintf(NULL, 0, head, (size_t) 0, (size_t) 0, (size_t) 0, (size_t) 0), length = strlen(html);
        size_t fragment = start + strlen(before), end = fragment + length + strlen(after);
        char *whole = malloc(end + 1);
        if (whole != NULL) {
            int written = snprintf(whole, end + 1, head, start, end, fragment, fragment + length);
            snprintf(whole + written, end + 1 - (size_t) written, "%s%s%s", before, html, after);
            put(RegisterClipboardFormatW(L"HTML Format"), whole, end + 1);
            free(whole);
        }
    }
    CloseClipboard();
    return done;
}

char *indium_downloads_folder(void) {
    wchar_t *path = NULL;
    char *found = SUCCEEDED(SHGetKnownFolderPath(&FOLDERID_Downloads, 0, NULL, &path)) ? narrow(path) : NULL;
    CoTaskMemFree(path);
    return found;
}

char *indium_media_type(const char *ending) {
    wchar_t *key = wide(ending), type[256];
    DWORD size = sizeof type;
    bool known = key != NULL && RegGetValueW(HKEY_CLASSES_ROOT, key, L"Content Type", RRF_RT_REG_SZ, NULL, type, &size) == ERROR_SUCCESS;
    free(key);
    return known ? narrow(type) : NULL;
}

/// "http=a:1;https=b:2" or "a:1": the one for this scheme, as "a:1".
static char *pick(const wchar_t *list, bool secure) {
    char *text = narrow(list), *best = NULL;
    if (text == NULL)
        return NULL;
    char *rest = NULL;
    for (char *entry = strtok_s(text, "; \t", &rest); entry != NULL; entry = strtok_s(NULL, "; \t", &rest)) {
        char *equals = strchr(entry, '=');
        const char *place = equals != NULL ? equals + 1 : entry;
        if (equals != NULL) {
            *equals = 0;
            if (_stricmp(entry, secure ? "https" : "http") != 0)
                continue;
        }
        if (best == NULL)
            best = _strdup(place);
    }
    free(text);
    return best;
}

char *indium_system_proxy(const char *url) {
    static HINTERNET session;
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    BOOL first = FALSE;
    if (InitOnceBeginInitialize(&once, 0, &first, NULL) && first) {
        session = WinHttpOpen(L"Indium", WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
        InitOnceComplete(&once, 0, NULL);
    }
    WINHTTP_CURRENT_USER_IE_PROXY_CONFIG user = {0};
    if (!WinHttpGetIEProxyConfigForCurrentUser(&user))
        return _strdup("");
    bool secure = _strnicmp(url, "https:", 6) == 0;
    char *found = NULL;
    wchar_t *address = wide(url);
    if (session != NULL && address != NULL && (user.fAutoDetect || user.lpszAutoConfigUrl != NULL)) {
        WINHTTP_AUTOPROXY_OPTIONS options = {.fAutoLogonIfChallenged = TRUE};
        if (user.lpszAutoConfigUrl != NULL) {
            options.dwFlags = WINHTTP_AUTOPROXY_CONFIG_URL;
            options.lpszAutoConfigUrl = user.lpszAutoConfigUrl;
        } else {
            options.dwFlags = WINHTTP_AUTOPROXY_AUTO_DETECT;
            options.dwAutoDetectFlags = WINHTTP_AUTO_DETECT_TYPE_DHCP | WINHTTP_AUTO_DETECT_TYPE_DNS_A;
        }
        WINHTTP_PROXY_INFO info = {0};
        if (WinHttpGetProxyForUrl(session, address, &options, &info)) {
            if (info.dwAccessType == WINHTTP_ACCESS_TYPE_NAMED_PROXY && info.lpszProxy != NULL)
                found = pick(info.lpszProxy, secure);
            else
                found = _strdup("");
            GlobalFree(info.lpszProxy);
            GlobalFree(info.lpszProxyBypass);
        }
    }
    if (found == NULL && user.lpszProxy != NULL) {
        // The names that go around it: "*.example.com;192.168.*;<local>".
        URL_COMPONENTS parts = {.dwStructSize = sizeof parts, .dwHostNameLength = (DWORD) -1};
        bool around = false;
        if (address != NULL && user.lpszProxyBypass != NULL && WinHttpCrackUrl(address, 0, 0, &parts)) {
            wchar_t host[512];
            wcsncpy_s(host, 512, parts.lpszHostName, parts.dwHostNameLength < 511 ? parts.dwHostNameLength : 511);
            wchar_t *rest = NULL;
            for (wchar_t *name = wcstok_s(user.lpszProxyBypass, L"; \t", &rest); name != NULL && !around; name = wcstok_s(NULL, L"; \t", &rest))
                around = _wcsicmp(name, L"<local>") == 0 ? wcschr(host, L'.') == NULL : PathMatchSpecW(host, name);
        }
        found = around ? _strdup("") : pick(user.lpszProxy, secure);
    }
    free(address);
    GlobalFree(user.lpszProxy);
    GlobalFree(user.lpszProxyBypass);
    GlobalFree(user.lpszAutoConfigUrl);
    return found != NULL ? found : _strdup("");
}

char *indium_languages(void) {
    wchar_t names[2048];
    ULONG count = 0, size = 2048;
    if (!GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, names, &size))
        return NULL;
    // One after the other, each with a zero at its end.
    for (ULONG i = 0; i + 1 < size; i++)
        if (names[i] == 0)
            names[i] = names[i + 1] == 0 ? 0 : L',';
    return narrow(names);
}

void indium_stay_awake(bool on) { SetThreadExecutionState(on ? ES_CONTINUOUS | ES_SYSTEM_REQUIRED : ES_CONTINUOUS); }

static void (*on_wake)(void);
static ULONG CALLBACK power(void *context, ULONG type, void *setting) {
    (void) context, (void) setting;
    if (type == PBT_APMRESUMEAUTOMATIC && on_wake != NULL)
        on_wake();
    return ERROR_SUCCESS;
}

void indium_on_wake(void (*woke)(void)) {
    static DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS parameters = {.Callback = power};
    static HPOWERNOTIFY registration;
    on_wake = woke;
    if (registration == NULL)
        PowerRegisterSuspendResumeNotification(DEVICE_NOTIFY_CALLBACK, &parameters, &registration);
}

void *indium_protect(const void *data, size_t size, bool decrypt, size_t *made) {
    DATA_BLOB in = {.cbData = (DWORD) size, .pbData = (BYTE *) data}, out = {0};
    BOOL done = decrypt ? CryptUnprotectData(&in, NULL, NULL, NULL, NULL, CRYPTPROTECT_UI_FORBIDDEN, &out)
                        : CryptProtectData(&in, NULL, NULL, NULL, NULL, CRYPTPROTECT_UI_FORBIDDEN, &out);
    if (!done)
        return NULL;
    void *copy = malloc(out.cbData > 0 ? out.cbData : 1);
    if (copy != NULL) {
        memcpy(copy, out.pbData, out.cbData);
        *made = out.cbData;
    }
    SecureZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
    return copy;
}

// What comes from outside: another start of the program, and clicks on notifications. They reach a window that nobody sees.

#define OPENS 0x496e6469
enum { TRAY = WM_APP, NOTIFY, PROGRESS };

static wchar_t ear_name[96];
static HWND ear;
static void (*on_open)(const char *);
static void (*on_tap)(const char *);
static char tapped[64];

struct notice {
    wchar_t title[64], text[256];
    char id[64];
};

struct search {
    const wchar_t *title;
    HWND found;
};

static BOOL CALLBACK look(HWND window, LPARAM context) {
    struct search *search = (struct search *) context;
    DWORD process = 0;
    wchar_t title[512];
    GetWindowThreadProcessId(window, &process);
    if (process != GetCurrentProcessId() || !IsWindowVisible(window) || GetWindowTextW(window, title, 512) == 0 || wcscmp(title, search->title) != 0)
        return TRUE;
    search->found = window;
    return FALSE;
}

static HWND window_named(const wchar_t *title) {
    struct search search = {title, NULL};
    EnumWindows(look, (LPARAM) &search);
    return search.found;
}

// The window library (Nucleus' tao) holds a lock while it deals with a key, and asks the system for further keys meanwhile. The system
// then also delivers that the focus went elsewhere, which wants the same lock on the same thread: the window hung for good, with Alt+Tab
// or the Windows key. So whoever comes in between has to wait until the key is done. In the order they came: else a window that has the
// focus would believe it had not.

static const wchar_t before_key[] = L"Indium.before", waiting_key[] = L"Indium.waiting"; // on each window: what it was before, how many wait
static UINT waited; // the message that brings one that had to wait
static int in_key; // only the screens' thread

static LRESULT CALLBACK one_by_one(HWND window, UINT message, WPARAM w, LPARAM l) {
    WNDPROC before = (WNDPROC) GetPropW(window, before_key);
    if (before == NULL)
        return DefWindowProcW(window, message, w, l);
    INT_PTR waiting = (INT_PTR) GetPropW(window, waiting_key);
    if ((message == WM_SETFOCUS || message == WM_KILLFOCUS) && (in_key > 0 || waiting > 0) && PostMessageW(window, waited, message, (LPARAM) w)) {
        SetPropW(window, waiting_key, (HANDLE) (waiting + 1));
        return 0;
    }
    if (message == waited) {
        SetPropW(window, waiting_key, (HANDLE) (waiting - 1));
        return CallWindowProcW(before, window, (UINT) w, (WPARAM) l, 0);
    }
    if (message == WM_NCDESTROY) {
        RemovePropW(window, before_key);
        RemovePropW(window, waiting_key);
        SetWindowLongPtrW(window, GWLP_WNDPROC, (LONG_PTR) before);
    }
    bool is_key = message >= WM_KEYFIRST && message <= WM_KEYLAST;
    in_key += is_key;
    LRESULT result = CallWindowProcW(before, window, message, w, l);
    in_key -= is_key;
    return result;
}

/// Before a window gets its first key: by then the library has done all it does to a window.
static LRESULT CALLBACK before_first_key(int code, WPARAM w, LPARAM l) {
    const MSG *message = (const MSG *) l;
    if (code == HC_ACTION && message->message >= WM_KEYFIRST && message->message <= WM_KEYLAST && message->hwnd != NULL
        && GetAncestor(message->hwnd, GA_ROOT) == message->hwnd && GetPropW(message->hwnd, before_key) == NULL) {
        LONG_PTR before = GetWindowLongPtrW(message->hwnd, GWLP_WNDPROC);
        if (before != 0 && SetPropW(message->hwnd, before_key, (HANDLE) before))
            SetWindowLongPtrW(message->hwnd, GWLP_WNDPROC, (LONG_PTR) one_by_one);
    }
    return CallNextHookEx(NULL, code, w, l);
}

void indium_keys_one_by_one(void) {
    waited = RegisterWindowMessageW(L"Indium.waited");
    if (waited != 0)
        SetWindowsHookExW(WH_GETMESSAGE, before_first_key, NULL, GetCurrentThreadId());
}

void indium_front(const char *title) {
    wchar_t *name = wide(title);
    HWND window = name != NULL ? window_named(name) : NULL;
    free(name);
    if (window == NULL)
        return;
    if (IsIconic(window))
        ShowWindow(window, SW_RESTORE);
    if (SetForegroundWindow(window))
        return;
    // The click on a notification went to the system, which gives nobody the keyboard for it. The window is seen at least.
    SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    SetWindowPos(window, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
}

static NOTIFYICONDATAW icon(void) {
    NOTIFYICONDATAW data = {.cbSize = sizeof data, .hWnd = ear, .uID = 1};
    return data;
}

static void show_notice(struct notice *notice) {
    NOTIFYICONDATAW data = icon();
    data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_INFO | NIF_REALTIME;
    data.uCallbackMessage = TRAY;
    data.hIcon = LoadIconW(GetModuleHandleW(NULL), MAKEINTRESOURCEW(1));
    data.dwInfoFlags = NIIF_USER | NIIF_LARGE_ICON | NIIF_RESPECT_QUIET_TIME;
    data.hBalloonIcon = data.hIcon;
    wcscpy_s(data.szTip, 128, L"Indium");
    wcscpy_s(data.szInfoTitle, 64, notice->title);
    wcscpy_s(data.szInfo, 256, notice->text);
    strcpy_s(tapped, sizeof tapped, notice->id);
    if (!Shell_NotifyIconW(NIM_ADD, &data))
        Shell_NotifyIconW(NIM_MODIFY, &data);
    free(notice);
}

static void show_progress(int percent, bool waits) {
    static ITaskbarList3 *bar;
    HWND window = window_named(L"Indium");
    if (bar == NULL && FAILED(CoCreateInstance(&CLSID_TaskbarList, NULL, CLSCTX_INPROC_SERVER, &IID_ITaskbarList3, (void **) &bar)))
        return;
    if (window == NULL)
        return;
    // A yellow bar: something waits for the user.
    ITaskbarList3_SetProgressState(bar, window, waits ? TBPF_PAUSED : percent < 0 ? TBPF_NOPROGRESS : percent == 0 ? TBPF_INDETERMINATE : TBPF_NORMAL);
    if (waits || percent > 0)
        ITaskbarList3_SetProgressValue(bar, window, percent > 0 ? (ULONGLONG) percent : 100, 100);
}

static LRESULT CALLBACK hear(HWND window, UINT message, WPARAM w, LPARAM l) {
    switch (message) {
    case WM_COPYDATA: {
        const COPYDATASTRUCT *data = (const COPYDATASTRUCT *) l;
        const char *text = data->lpData;
        if (data->dwData != OPENS || data->cbData == 0 || text[data->cbData - 1] != 0)
            return FALSE;
        on_open(text);
        return TRUE;
    }
    case TRAY:
        if (LOWORD(l) == NIN_BALLOONUSERCLICK)
            on_tap(tapped);
        // The icon is only there for its notification.
        if (LOWORD(l) == NIN_BALLOONUSERCLICK || LOWORD(l) == NIN_BALLOONTIMEOUT || LOWORD(l) == NIN_BALLOONHIDE) {
            NOTIFYICONDATAW data = icon();
            Shell_NotifyIconW(NIM_DELETE, &data);
        }
        return 0;
    case NOTIFY:
        show_notice((struct notice *) l);
        return 0;
    case PROGRESS:
        show_progress((int) w, l != 0);
        return 0;
    case WM_DESTROY: {
        NOTIFYICONDATAW data = icon();
        Shell_NotifyIconW(NIM_DELETE, &data);
        return 0;
    }
    }
    return DefWindowProcW(window, message, w, l);
}

static DWORD WINAPI listen_all(void *ready) {
    CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    WNDCLASSW kind = {.lpfnWndProc = hear, .hInstance = GetModuleHandleW(NULL), .lpszClassName = ear_name};
    RegisterClassW(&kind);
    ear = CreateWindowExW(0, ear_name, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, kind.hInstance, NULL);
    SetEvent((HANDLE) ready);
    MSG message;
    while (GetMessageW(&message, NULL, 0, 0) > 0)
        DispatchMessageW(&message);
    return 0;
}

bool indium_first(const char *name, const char *const *what, int count) {
    wchar_t *text = wide(name);
    if (text == NULL)
        return true;
    swprintf_s(ear_name, 96, L"Indium.%s", text);
    free(text);
    // Held as long as the program runs.
    HANDLE only = CreateMutexW(NULL, FALSE, ear_name);
    if (only == NULL || GetLastError() != ERROR_ALREADY_EXISTS)
        return true;
    HWND other = NULL;
    // It may have only just begun.
    for (int i = 0; i < 50 && (other = FindWindowExW(HWND_MESSAGE, NULL, ear_name, NULL)) == NULL; i++)
        Sleep(100);
    CloseHandle(only);
    if (other == NULL)
        return true;
    DWORD process = 0;
    GetWindowThreadProcessId(other, &process);
    AllowSetForegroundWindow(process);
    for (int i = 0; i < (count > 0 ? count : 1); i++) {
        const char *one = count > 0 ? what[i] : "";
        COPYDATASTRUCT data = {.dwData = OPENS, .cbData = (DWORD) strlen(one) + 1, .lpData = (void *) one};
        DWORD_PTR done = 0;
        SendMessageTimeoutW(other, WM_COPYDATA, 0, (LPARAM) &data, SMTO_ABORTIFHUNG, 5000, &done);
    }
    return false;
}

void indium_listen(void (*open)(const char *), void (*tap)(const char *)) {
    (on_open = open, on_tap = tap);
    HANDLE ready = CreateEventW(NULL, TRUE, FALSE, NULL), thread = CreateThread(NULL, 0, listen_all, ready, 0, NULL);
    if (thread != NULL) {
        WaitForSingleObject(ready, 5000);
        CloseHandle(thread);
    }
    CloseHandle(ready);
}

void indium_notify(const char *title, const char *text, const char *id) {
    struct notice *notice = calloc(1, sizeof *notice);
    wchar_t *a = wide(title), *b = wide(text);
    if (ear != NULL && notice != NULL && a != NULL && b != NULL) {
        // What is too long is cut.
        wcsncpy_s(notice->title, 64, a, _TRUNCATE);
        wcsncpy_s(notice->text, 256, b, _TRUNCATE);
        strncpy_s(notice->id, sizeof notice->id, id, _TRUNCATE);
        if (PostMessageW(ear, NOTIFY, 0, (LPARAM) notice))
            notice = NULL;
    }
    free(notice);
    free(a);
    free(b);
}

void indium_progress(int percent, bool waits) {
    if (ear != NULL)
        PostMessageW(ear, PROGRESS, (WPARAM) percent, waits);
}

void indium_complain(const char *text) {
    wchar_t *words = wide(text);
    if (words != NULL)
        MessageBoxW(NULL, words, L"Indium", MB_ICONERROR | MB_OK);
    free(words);
}
#endif
