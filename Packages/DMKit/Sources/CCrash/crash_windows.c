// crash.c for Windows: what nobody took care of comes to the filter of unhandled exceptions, and abort() to its signal. (WebAssembly's
// traps, the Linux environment's page faults and Java's are no crashes: a handler of all exceptions leaves them alone, but for those
// Windows would lose on its way to the filter, `is_lost`.)
#if defined(_WIN32)

#include "CCrash.h"

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <psapi.h>
#include <winternl.h>

// ==== Who does what ====

#define THREADS 512
#define GROUPS 256
// What is left of a stack that ran over, for the filter.
#define SPARE (64 << 10)

struct thread {
    atomic_bool taken;
    indium_crash_label label;
};
static struct thread threads[THREADS];
static indium_crash_label groups[GROUPS];
static DWORD key = FLS_OUT_OF_INDEXES;
static INIT_ONCE once = INIT_ONCE_STATIC_INIT;

static void copy(indium_crash_label *to, const char *text) {
    size_t i = 0;
    for (; text != NULL && text[i] != 0 && i < sizeof(to->text) - 1; i++)
        to->text[i] = text[i] == '\n' ? ' ' : text[i];
    memset(to->text + i, 0, sizeof(to->text) - i);
}

// The thread is over.
static void WINAPI release(void *pointer) {
    struct thread *mine = pointer;
    if (mine == NULL)
        return;
    copy(&mine->label, NULL);
    atomic_store(&mine->taken, false);
}

static BOOL CALLBACK prepare(PINIT_ONCE unused, PVOID nothing, PVOID *none) {
    (void) unused, (void) nothing, (void) none;
    key = FlsAlloc(release);
    return TRUE;
}

static struct thread *mine(bool wants) {
    InitOnceExecuteOnce(&once, prepare, NULL, NULL);
    struct thread *slot = FlsGetValue(key);
    if (slot != NULL || !wants)
        return slot;
    for (int i = 0; i < THREADS; i++) {
        bool is_taken = false;
        if (!atomic_compare_exchange_strong(&threads[i].taken, &is_taken, true))
            continue;
        slot = &threads[i];
        ULONG spare = SPARE;
        SetThreadStackGuarantee(&spare);
        FlsSetValue(key, slot);
        return slot;
    }
    return NULL;
}

void indium_crash_enter(const char *text, indium_crash_label *before) {
    struct thread *slot = mine(true);
    if (before != NULL)
        copy(before, slot != NULL ? slot->label.text : NULL);
    if (slot != NULL)
        copy(&slot->label, text);
}

void indium_crash_leave(const indium_crash_label *before) {
    struct thread *slot = mine(false);
    if (slot != NULL)
        copy(&slot->label, before->text);
}

void indium_crash_group(int number, const char *text) {
    if (number >= 0 && number < GROUPS)
        copy(&groups[number], text);
}

static _Atomic(int (*)(void)) ask;
void indium_crash_ask(int (*whose)(void)) { atomic_store(&ask, whose); }

static const char *running(int i) { return i < THREADS ? threads[i].label.text : groups[i - THREADS].text; }

size_t indium_crash_running(char *out, size_t size) {
    size_t length = 0;
    for (int i = 0; i < THREADS + GROUPS; i++) {
        const char *text = running(i);
        size_t more = strnlen(text, INDIUM_CRASH_LABEL - 1);
        if (more == 0)
            continue;
        for (size_t j = 0; j <= more; j++, length++) {
            if (length + 1 < size)
                out[length] = j < more ? text[j] : '\n';
        }
    }
    if (size > 0)
        out[length < size ? length : size - 1] = 0;
    return length;
}

// ==== The files the code is in ====

#define IMAGES 2048
static struct image {
    uintptr_t start, end;
    char name[64];
    // As Microsoft's servers of symbols tell files of one name apart.
    uint32_t time, size;
} images[IMAGES];
static atomic_int image_count;

static void keep(HMODULE module, const wchar_t *path, size_t length) {
    const IMAGE_DOS_HEADER *dos = (const void *) module;
    const IMAGE_NT_HEADERS *header = (const void *) ((const char *) module + dos->e_lfanew);
    int i = atomic_fetch_add(&image_count, 1);
    if (i >= IMAGES)
        return;
    struct image *image = &images[i];
    size_t name = length, at = 0;
    while (name > 0 && path[name - 1] != '\\' && path[name - 1] != '/')
        name--;
    for (; name < length && at < sizeof(image->name) - 1; name++)
        image->name[at++] = path[name] < 128 && path[name] > 32 ? (char) path[name] : '_';
    image->time = header->FileHeader.TimeDateStamp;
    image->size = header->OptionalHeader.SizeOfImage;
    image->start = (uintptr_t) module;
    image->end = (uintptr_t) module + image->size;
}

struct loaded {
    ULONG flags;
    const UNICODE_STRING *full, *base;
    void *start;
    ULONG size;
};
static void CALLBACK changed(ULONG reason, const struct loaded *data, void *unused) {
    (void) unused;
    if (reason == 1)
        keep(data->start, data->full->Buffer, data->full->Length / sizeof(wchar_t));
}

static void find_images(void) {
    static bool is_done;
    if (is_done)
        return;
    is_done = true;
    // From now on each that comes.
    typedef LONG(NTAPI * Register)(ULONG, void (CALLBACK *)(ULONG, const struct loaded *, void *), void *, void **);
    static void *cookie;
    Register tell = (Register) (void *) GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "LdrRegisterDllNotification");
    if (tell != NULL)
        tell(0, changed, NULL, &cookie);
    static HMODULE modules[IMAGES];
    DWORD size = 0;
    if (!K32EnumProcessModules(GetCurrentProcess(), modules, sizeof(modules), &size))
        return;
    for (DWORD i = 0; i < size / sizeof(HMODULE) && i < IMAGES; i++) {
        wchar_t path[MAX_PATH];
        DWORD length = GetModuleFileNameW(modules[i], path, MAX_PATH);
        keep(modules[i], path, length);
    }
}

// ==== The end ====

static HANDLE file = INVALID_HANDLE_VALUE;
static char head[512];
static ULONGLONG began;
static char note[1024];
static atomic_flag has_note = ATOMIC_FLAG_INIT;
static atomic_ulong ending;

void indium_crash_note(const char *text) {
    if (text == NULL || atomic_flag_test_and_set(&has_note))
        return;
    for (size_t i = 0; text[i] != 0 && i < sizeof(note) - 1; i++)
        note[i] = text[i] == '\n' ? ' ' : text[i];
}

// Written as it comes: something may go wrong here, too.
struct line { char text[1200]; size_t length; };
static void add(struct line *line, const char *text) {
    while (*text != 0 && line->length < sizeof(line->text) - 1)
        line->text[line->length++] = *text++;
}
static void add_number(struct line *line, uint64_t value, unsigned base) {
    char digits[24];
    int i = sizeof(digits) - 1;
    digits[i] = 0;
    do digits[--i] = "0123456789abcdef"[value % base]; while ((value /= base) != 0);
    add(line, digits + i);
}
static void done(struct line *line) {
    line->text[line->length++] = '\n';
    DWORD written;
    WriteFile(file, line->text, (DWORD) line->length, &written, NULL);
    line->length = 0;
}

static void add_address(struct line *line, uintptr_t at) {
    int count = atomic_load(&image_count);
    // The last that came is there now, should another have been at the same place.
    for (int i = (count < IMAGES ? count : IMAGES) - 1; i >= 0; i--) {
        const struct image *image = &images[i];
        if (at < image->start || at >= image->end)
            continue;
        add(line, "0x");
        add_number(line, at - image->start, 16);
        add(line, " ");
        for (int digit = 7; digit >= 0; digit--)
            add_number(line, image->time >> (digit * 4) & 15, 16);
        add_number(line, image->size, 16);
        add(line, " ");
        return add(line, image->name[0] != 0 ? image->name : "?");
    }
    add(line, "0x");
    add_number(line, at, 16);
    add(line, " - ?");
}

static int signal_of(DWORD code) {
    switch (code) {
    case EXCEPTION_ILLEGAL_INSTRUCTION: case EXCEPTION_PRIV_INSTRUCTION: return SIGILL;
    case EXCEPTION_INT_DIVIDE_BY_ZERO: case EXCEPTION_INT_OVERFLOW: case EXCEPTION_FLT_DIVIDE_BY_ZERO: case EXCEPTION_FLT_INVALID_OPERATION: return SIGFPE;
    case EXCEPTION_BREAKPOINT: return 5; // SIGTRAP, of the others
    default: return SIGSEGV;
    }
}

static void write_all(int sig, DWORD code, uintptr_t address) {
    struct line line = {.length = 0};
    add(&line, head);
    done(&line);
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    uint64_t since1601 = (uint64_t) now.dwHighDateTime << 32 | now.dwLowDateTime;
    add(&line, "time ");
    add_number(&line, since1601 / 10000000 - 11644473600ull, 10);
    add(&line, "\nafter ");
    add_number(&line, (GetTickCount64() - began) / 1000, 10);
    add(&line, "\nsignal ");
    add_number(&line, (uint64_t) sig, 10);
    add(&line, "\ncode ");
    add_number(&line, code, 10);
    add(&line, "\naddress 0x");
    add_number(&line, address, 16);
    done(&line);
    const struct thread *slot = FlsGetValue(key);
    if (slot != NULL && slot->label.text[0] != 0) {
        add(&line, "label ");
        add(&line, slot->label.text);
        done(&line);
    }
    if (note[0] != 0) {
        add(&line, "note ");
        add(&line, note);
        done(&line);
    }
    for (int i = 0; i < THREADS + GROUPS; i++) {
        const char *text = running(i);
        if (text[0] == 0)
            continue;
        add(&line, "running ");
        add(&line, text);
        done(&line);
    }
    int (*whose)(void) = atomic_load(&ask);
    if (whose == NULL || slot != NULL)
        return;
    int number = whose();
    if (number < 0 || number >= GROUPS || groups[number].text[0] == 0)
        return;
    add(&line, "label ");
    add(&line, groups[number].text);
    done(&line);
}

#if defined(_M_X64) || defined(__x86_64__)
#define PC Rip
#define SP Rsp
#define CALL 1
#define UNWINDS_AT(call, after) (after)
#else
#define PC Pc
#define SP Sp
#define CALL 4
#define UNWINDS_AT(call, after) (call)
#endif

// The last thing: it asks the system, which may be in the middle of something. What is written before is safe already.
static void write_frames(const CONTEXT *from, int skip) {
    struct line line = {.length = 0};
    CONTEXT at = *from;
    for (int i = 0; i < 64 && at.PC != 0; i++) {
        if (i >= skip) {
            add(&line, "frame ");
            add_address(&line, at.PC);
            done(&line);
        }
        DWORD64 base, before = at.SP;
        // (A call is the last thing of some functions: then what comes after it is another's.)
        PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(at.PC - (i > 0), &base, NULL);
        if (function != NULL) {
            void *data;
            DWORD64 frame;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, at.PC, function, &at, &data, &frame, NULL);
        } else {
#if defined(_M_X64) || defined(__x86_64__)
            // One that calls nobody, or a jump to nowhere.
            at.Rip = *(const DWORD64 *) at.Rsp;
            at.Rsp += 8;
#else
            if (at.Pc == at.Lr)
                break;
            at.Pc = at.Lr;
            continue;
#endif
        }
        if (at.SP <= before)
            break;
    }
}

// False: it is this one that tells, and something went wrong here.
static bool first(void) {
    DWORD me = GetCurrentThreadId();
    unsigned long other = 0;
    if (atomic_compare_exchange_strong(&ending, &other, me))
        return true;
    if (other == me)
        return false;
    // Another one tells already, and ends all. But Swift's own way to tell of a crash, which this thread may have come through,
    // stops all others and leaves them so: it is let go on.
    HANDLE it = OpenThread(THREAD_SUSPEND_RESUME, FALSE, other);
    for (int i = 0; i < 30; i++) {
        Sleep(1000);
        if (it != NULL)
            ResumeThread(it);
    }
    TerminateProcess(GetCurrentProcess(), 3);
    return false;
}

static LPTOP_LEVEL_EXCEPTION_FILTER filter_before;
static LONG WINAPI unhandled(EXCEPTION_POINTERS *what) {
    if (first()) {
        const EXCEPTION_RECORD *record = what->ExceptionRecord;
        bool has_address = record->ExceptionCode == EXCEPTION_ACCESS_VIOLATION && record->NumberParameters > 1;
        write_all(signal_of(record->ExceptionCode), record->ExceptionCode, has_address ? record->ExceptionInformation[1] : (uintptr_t) record->ExceptionAddress);
        write_frames(what->ContextRecord, 0);
        FlushFileBuffers(file);
    }
    return filter_before != NULL ? filter_before(what) : EXCEPTION_CONTINUE_SEARCH;
}

// Windows looks for who takes care of an exception from function to function, up to where the thread began: the filter is asked there. Code
// that was made while the program runs (the Linux environment's, WebAssembly's) mostly does not say how to get out of it. It is taken for a
// function that calls nobody, the way is lost, and the program ends without a word. This goes the same way before.
static bool is_lost(const CONTEXT *from) {
    ULONG_PTR low, high;
    GetCurrentThreadStackLimits(&low, &high);
    CONTEXT at = *from;
    bool was_known = true;
    for (int i = 0; at.SP >= low && at.SP < high; i++) {
        // (What comes after a call is not always the same part of a function as the call.)
        DWORD64 base, before = at.SP, pc = i == 0 ? at.PC : at.PC - CALL;
        PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(pc, &base, NULL);
        if (function != NULL) {
            void *data;
            DWORD64 frame;
            // Somebody is asked: the one who takes care of it, or the filter.
            if (RtlVirtualUnwind(UNW_FLAG_EHANDLER, base, UNWINDS_AT(pc, at.PC), function, &at, &data, &frame, NULL) != NULL)
                return false;
            if (at.SP <= before && i > 0)
                return true;
        } else if (!was_known) {
            return true;
        } else {
#if defined(_M_X64) || defined(__x86_64__)
            at.Rip = *(const DWORD64 *) at.Rsp;
            at.Rsp += 8;
#else
            at.Pc = at.Lr;
#endif
        }
        was_known = function != NULL;
    }
    return true;
}

// Asked after all others that are asked first: those who cause faults on purpose have had their turn.
static LONG CALLBACK asked_last(EXCEPTION_POINTERS *what) {
    static _Thread_local bool is_looking;
    DWORD code = what->ExceptionRecord->ExceptionCode;
    // The system's own errors. (The others are thrown, and somebody waits for them.)
    if ((code >> 28 != 0xC && code != EXCEPTION_BREAKPOINT) || is_looking)
        return EXCEPTION_CONTINUE_SEARCH;
    DWORD error = GetLastError();
    is_looking = true;
    bool lost = is_lost(what->ContextRecord);
    is_looking = false;
    SetLastError(error);
    if (!lost)
        return EXCEPTION_CONTINUE_SEARCH;
    // As it would have ended.
    UnhandledExceptionFilter(what);
    TerminateProcess(GetCurrentProcess(), code);
    return EXCEPTION_CONTINUE_SEARCH;
}

void indium_crash_gives_up(void) {
    if (!first())
        return;
    CONTEXT here;
    RtlCaptureContext(&here);
    write_all(SIGABRT, 0, 0);
    // This function is of no interest; what comes after it, raise() and abort(), neither, but where they are is not known.
    write_frames(&here, 1);
    FlushFileBuffers(file);
}

static void (*abort_before)(int);
static void aborted(int sig) {
    indium_crash_gives_up();
    signal(SIGABRT, abort_before != SIG_ERR ? abort_before : SIG_DFL);
    if (abort_before != SIG_DFL && abort_before != SIG_IGN && abort_before != SIG_ERR && abort_before != NULL)
        abort_before(sig);
}

void indium_crash_again(void) {
    // After those who came since. (Java's on arm64: what is its own seems lost from outside.)
    static void *asked;
    if (asked != NULL)
        RemoveVectoredExceptionHandler(asked);
    asked = AddVectoredExceptionHandler(0, asked_last);
    LPTOP_LEVEL_EXCEPTION_FILTER other = SetUnhandledExceptionFilter(unhandled);
    if (other != unhandled)
        filter_before = other;
    void (*theirs)(int) = signal(SIGABRT, aborted);
    if (theirs != aborted)
        abort_before = theirs;
}

int indium_crash_begin(const char *path, const char *about) {
    wchar_t wide[1024];
    if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, 1024) == 0)
        return ENAMETOOLONG;
    HANDLE made = CreateFileW(wide, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (made == INVALID_HANDLE_VALUE)
        return GetLastError() == ERROR_PATH_NOT_FOUND ? ENOENT : EACCES;
    file = made;
    for (size_t i = 0; about[i] != 0 && i < sizeof(head) - 1; i++)
        head[i] = about[i] == '\n' ? ' ' : about[i];
    began = GetTickCount64();
    find_images();
    indium_crash_again();
    // The caller's own stack may run over, too.
    mine(true);
    return 0;
}

#endif
