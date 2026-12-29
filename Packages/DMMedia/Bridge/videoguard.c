// The hardware is tried in another process, and what ended the app is remembered (videoguard.h). Windows and Linux.
#ifndef _WIN32
#define _GNU_SOURCE
#endif
#include <libavutil/log.h>
#include <libavutil/time.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#endif
#include "indiumhost.h"
#include "indiummedia.h"
#include "videoguard.h"
#include "videosamples.h"

// A trial has this long, with the beginning of its process; the hardware's part of it is to be over sooner.
#define LIMIT_MS 10000
#define WORK_MS 4000

// "decode H264 VA-API", and for an encoder's trial also the size: some only fail at one.
#define WHAT 160
#define DRIVER 256

enum verdict { FITS, FAILS, UNTRIED };

struct trial { char what[WHAT], driver[DRIVER]; enum verdict verdict; struct trial *next; };
struct guarded { char what[WHAT], driver[DRIVER]; struct guarded *next; };

static struct { char *file, *about, *argument; bool is_on; } app;
static pthread_mutex_t trials_lock = PTHREAD_MUTEX_INITIALIZER, lists_lock = PTHREAD_MUTEX_INITIALIZER;
static struct trial *trials;
static struct guarded *works, *faults;  // what the hardware does now; what ended the app before

// MARK: What is remembered

static FILE *open_file(const char *path, bool writes) {
#ifdef _WIN32
    wchar_t wide[4096];
    return MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, 4096) ? _wfopen(wide, writes ? L"wb" : L"rb") : NULL;
#else
    return fopen(path, writes ? "wbe" : "rbe");
#endif
}

static bool put_in_place(const char *path, const char *name) {
#ifdef _WIN32
    wchar_t from[4096], to[4096];
    return MultiByteToWideChar(CP_UTF8, 0, path, -1, from, 4096) && MultiByteToWideChar(CP_UTF8, 0, name, -1, to, 4096) && MoveFileExW(from, to, MOVEFILE_REPLACE_EXISTING);
#else
    return rename(path, name) == 0;
#endif
}

// With lists_lock: a line for the app's version, and one for each work, "works" or "fault", what it is, and the driver.
static void keep(void) {
    if (!app.file) return;
    size_t const room = strlen(app.file) + 8;
    char *path = malloc(room);
    snprintf(path, room, "%s.new", app.file);
    FILE *f = open_file(path, true);
    if (f) {
        fprintf(f, "about\t%s\n", app.about);
        for (struct guarded *g = works; g; g = g->next) fprintf(f, "works\t%s\t%s\n", g->what, g->driver);
        for (struct guarded *g = faults; g; g = g->next) fprintf(f, "fault\t%s\t%s\n", g->what, g->driver);
        bool const whole = !ferror(f);
        if (fclose(f) == 0 && whole) put_in_place(path, app.file);
    }
    free(path);
}

static bool has_fault(const char *what, const char *driver) {
    for (struct guarded *g = faults; g; g = g->next)
        if (strcmp(g->what, what) == 0 && (!driver || strcmp(g->driver, driver) == 0)) return true;
    return false;
}

static void note(struct guarded **list, const char *what, const char *driver) {
    struct guarded *g = calloc(1, sizeof(*g));
    snprintf(g->what, WHAT, "%s", what), snprintf(g->driver, DRIVER, "%s", driver);
    g->next = *list, *list = g;
}

static void recall(bool crashed) {
    FILE *f = open_file(app.file, false);
    if (!f) return;
    char line[WHAT + DRIVER + 64];
    bool is_ours = false;
    while (fgets(line, sizeof(line), f)) {
        line[strcspn(line, "\r\n")] = 0;
        char *what = strchr(line, '\t');
        if (!what) continue;
        *what++ = 0;
        // Another version of the app may do better.
        if (strcmp(line, "about") == 0) is_ours = strcmp(what, app.about) == 0;
        char *driver = strchr(what, '\t');
        if (!is_ours || !driver) continue;
        *driver++ = 0;
        if (strcmp(line, "fault") != 0 && !(crashed && strcmp(line, "works") == 0)) continue;
        if (has_fault(what, driver)) continue;
        if (line[0] == 'w') av_log(NULL, AV_LOG_WARNING, "video device: the app ended during %s\n", what);
        note(&faults, what, driver);
    }
    fclose(f);
}

void indium_media_video_guard(const char *file, const char *about, const char *argument, int crashed) {
    indium_media_begin_log();
    pthread_mutex_lock(&lists_lock);
    if (!app.is_on) {
        app.file = file ? strdup(file) : NULL, app.about = strdup(about), app.argument = argument ? strdup(argument) : NULL;
        // It stays one line.
        for (char *p = app.about; *p; p++)
            if (*p == '\n' || *p == '\r' || *p == '\t') *p = ' ';
        if (app.file) recall(crashed != 0), keep();
        app.is_on = true;
    }
    pthread_mutex_unlock(&lists_lock);
}

// MARK: The other process

// For the tests.
static void fault_now(void) {
    static volatile int *volatile nowhere;
    *nowhere = 1;
}

static const char begun[] = "indium:begun\n", done[] = "indium:done ";

#ifdef _WIN32
static HANDLE answer;
static void say(const char *text) {
    DWORD wrote;
    WriteFile(answer, text, (DWORD)strlen(text), &wrote, NULL);
}
static void end(int status) { TerminateProcess(GetCurrentProcess(), (UINT)status), Sleep(INFINITE); }
static LONG WINAPI ends(EXCEPTION_POINTERS *e) { return (void)e, end(99), EXCEPTION_EXECUTE_HANDLER; }
#else
static int answer = -1;
static void say(const char *text) {
    ssize_t const wrote = write(answer, text, strlen(text));
    (void)wrote;
}
static void end(int status) { _exit(status); }
#endif
static void ends_by(int signal) { (void)signal, end(99); }

static void *ends_late(void *nothing) {
    // Should nobody be there any more to end it.
    av_usleep(2 * LIMIT_MS * 1000);
    end(98);
    return nothing;
}

// Nobody is to hear of a fault in here: no window, no report of the system's.
static void be_quiet(void) {
#ifdef _WIN32
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
    SetUnhandledExceptionFilter(ends);
    signal(SIGABRT, ends_by);
    answer = GetStdHandle(STD_OUTPUT_HANDLE);
    SetStdHandle(STD_OUTPUT_HANDLE, NULL);
#else
    static char stack[64 << 10];
    sigaltstack(&(stack_t){.ss_sp = stack, .ss_size = sizeof(stack)}, NULL);
    struct sigaction action = {.sa_handler = ends_by, .sa_flags = SA_ONSTACK};
    static const int faults_of[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGSYS};
    for (size_t i = 0; i < sizeof(faults_of) / sizeof(faults_of[0]); i++) sigaction(faults_of[i], &action, NULL);
    // A driver may print something.
    answer = fcntl(1, F_DUPFD_CLOEXEC, 3);
    int const nowhere = open("/dev/null", O_RDWR | O_CLOEXEC);
    dup2(nowhere, 1);
#endif
    pthread_t thread;
    if (pthread_create(&thread, NULL, ends_late, NULL) == 0) pthread_detach(thread);
}

// What comes out, until there is no more (`all`) or nothing now.
static void take(struct codec *c, bool all, void (*each)(struct codec *c, void *context), void *context) {
    uint64_t number;
    uint32_t kind;
    for (int64_t const begin = av_gettime_relative(); av_gettime_relative() - begin < WORK_MS * 1000ll;) {
        enum codec_next const next = codec_next(c, &number, &kind);
        if (next == CODEC_ENDED || (next == CODEC_WAITS && !all)) return;
        if (next == CODEC_WAITS) av_usleep(500);
        else if (each) each(c, context);
    }
}

static void encode(const struct encoder_setup *setup, int count, void (*each)(struct codec *c, void *context), void *context) {
    struct codec *c = codec_open_encoder(setup);
    if (!c) return;
    int const width = setup->picture.width, height = setup->picture.height;
    struct layout const layout = {.pixels = PIX_NV12, .stride = (width + 1) & ~1, .lines = (height + 1) & ~1};
    size_t const luma = (size_t)layout.stride * (size_t)layout.lines;
    uint8_t *const memory = malloc(luma * 3 / 2);
    memset(memory + luma, 120, luma / 2);
    for (int k = 0; memory && k < count; k++) {
        for (int y = 0; y < layout.lines; y++) memset(memory + (size_t)y * (size_t)layout.stride, 40 + (y / 4 + k * 3) % 160, (size_t)layout.stride);
        codec_encode(c, memory, layout, (uint64_t)k, false);
        take(c, false, each, context);
    }
    codec_finish(c);
    take(c, true, each, context);
    codec_close(c);
    free(memory);
}

struct packets { uint8_t *bytes; size_t size, ends[16]; int count; };

static void add(struct packets *p, const void *data, size_t size) {
    if (p->count == 16) return;
    p->bytes = realloc(p->bytes, p->size + size);
    memcpy(p->bytes + p->size, data, size);
    p->ends[p->count++] = p->size += size;
}

static void add_packet(struct codec *c, void *context) {
    size_t size;
    const void *data = codec_packet(c, &size);
    add(context, data, size);
}

static void copy_picture(struct codec *c, void *context) {
    (void)context;
    struct picture const p = codec_picture(c);
    struct layout const l = {.pixels = p.depth > 8 ? PIX_P010 : PIX_NV12, .stride = ((p.width + 1) & ~1) * (p.depth > 8 ? 2 : 1), .lines = (p.height + 1) & ~1};
    uint8_t *memory = malloc((size_t)l.stride * (size_t)(l.lines + 2) * 3 / 2);
    codec_copy_picture(c, memory, l);
    free(memory);
}

static void decode(uint32_t coded) {
    struct packets p = {0};
    if (coded == PIX_AV1 || coded == PIX_MPEG2) {
        bool const av1 = coded == PIX_AV1;
        const uint8_t *data = av1 ? sample_av1 : sample_mpeg2;
        for (int i = 0; i < 4; data += (av1 ? sample_av1_sizes : sample_mpeg2_sizes)[i], i++) add(&p, data, (av1 ? sample_av1_sizes : sample_mpeg2_sizes)[i]);
    } else {
        struct encoder_setup const setup = {.coded = coded, .picture = {.width = 640, .height = 360, .depth = 8, .colorspace = 3}, .rate = 30, .rate_base = 1, .bitrate = 2000000, .peak = 4000000,
                                            .gop = 30, .profile = -1, .level = -1};
        codec_use_hardware(false);
        encode(&setup, 6, add_packet, &p);
        codec_use_hardware(true);
    }
    struct codec *c = codec_open_decoder(coded);
    for (int i = 0; c && i < p.count; i++) {
        size_t const from = i ? p.ends[i - 1] : 0;
        codec_decode(c, p.bytes + from, p.ends[i] - from, (uint64_t)i);
        take(c, false, copy_picture, NULL);
    }
    if (c) codec_finish(c), take(c, true, copy_picture, NULL), codec_close(c);
    free(p.bytes);
}

#define SETUP_FORMAT "%dx%d %d %hhu %hhu %hhu %hhu %d %d %lld %lld %d %d %d %d %d"

void indium_media_video_trial(const char *work) {
    be_quiet();
    say(begun);
    const char *fault = getenv("INDIUM_VIDEO_FAULT");
    if (fault && strcmp(fault, "trial-crash") == 0) fault_now();
    if (fault && strcmp(fault, "trial-hang") == 0) av_usleep(60000000);
    if (fault && strcmp(fault, "trial-abort") == 0) abort();
    char kind = 0;
    unsigned coded = 0;
    int at = 0, constant = 0;
    struct encoder_setup s = {0};
    struct picture *p = &s.picture;
    long long bitrate = 0, peak = 0;
    if (sscanf(work, "%c %x %n", &kind, &coded, &at) < 2 || !at) end(2);
    const char *rest = work + at;
    if (kind == 'e') {
        at = 0;
        if (sscanf(rest, SETUP_FORMAT " %n", &p->width, &p->height, &p->depth, &p->colorspace, &p->ycbcr_enc, &p->quantization, &p->xfer_func, &s.rate, &s.rate_base, &bitrate, &peak, &constant, &s.gop,
                   &s.b_frames, &s.profile, &s.level, &at) < 16 || !at) end(2);
        s.coded = coded, s.bitrate = bitrate, s.peak = peak, s.constant = constant != 0, rest += at;
    }
    const struct video_hardware *hardware = NULL;
    for (int h = 0; video_hardware[h]; h++)
        if (strcmp(video_hardware[h]->name, rest) == 0) hardware = video_hardware[h];
    if (!hardware) end(2);
    codec_use_only(hardware->name);
    int64_t const begin = av_gettime_relative();
    if (kind == 'e') encode(&s, 8, NULL, NULL);
    else decode(coded);
    if (av_gettime_relative() - begin > WORK_MS * 1000ll) end(97);
    const char *driver = hardware->driver();
    char line[DRIVER + 32];
    snprintf(line, sizeof(line), "%s%.*s\n", done, DRIVER - 1, driver ? driver : "?");
    say(line);
    end(0);
}

#ifdef _WIN32
// What the other process said until it ended or its time was over.
static void run(const char *work, char *said, size_t room) {
    said[0] = 0;
    wchar_t *program = malloc(32768 * sizeof(wchar_t)), *line = malloc(32768 * sizeof(wchar_t));
    DWORD const length = GetModuleFileNameW(NULL, program, 32768);
    SECURITY_ATTRIBUTES inherited = {.nLength = sizeof(inherited), .bInheritHandle = TRUE};
    HANDLE from = NULL, to = NULL, errors = NULL;
    if (length > 0 && length < 32000 && CreatePipe(&from, &to, &inherited, 4096)) {
        SetHandleInformation(from, HANDLE_FLAG_INHERIT, 0);
        if (getenv("INDIUM_VIDEO_LOG")) DuplicateHandle(GetCurrentProcess(), GetStdHandle(STD_ERROR_HANDLE), GetCurrentProcess(), &errors, 0, TRUE, DUPLICATE_SAME_ACCESS);
        _snwprintf(line, 32767, L"\"%ls\" %hs \"%hs\"", program, app.argument, work), line[32767] = 0;
        HANDLE shared[2] = {to, errors};
        SIZE_T size = 0;
        InitializeProcThreadAttributeList(NULL, 1, 0, &size);
        STARTUPINFOEXW start = {.StartupInfo = {.cb = sizeof(start), .dwFlags = STARTF_USESTDHANDLES, .hStdOutput = to, .hStdError = errors}, .lpAttributeList = malloc(size)};
        PROCESS_INFORMATION process;
        // Nothing else that is open here goes to it, nor does this pipe go to others for long.
        bool const has_list = InitializeProcThreadAttributeList(start.lpAttributeList, 1, 0, &size) &&
            UpdateProcThreadAttribute(start.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, shared, (errors ? 2 : 1) * sizeof(HANDLE), NULL, NULL);
        bool const runs = has_list && CreateProcessW(program, line, NULL, NULL, TRUE, CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT, NULL, NULL, &start.StartupInfo, &process);
        if (runs) {
            if (WaitForSingleObject(process.hProcess, LIMIT_MS) != WAIT_OBJECT_0) TerminateProcess(process.hProcess, 98);
            DWORD there = 0, got = 0;
            if (PeekNamedPipe(from, NULL, 0, NULL, &there, NULL) && there > 0) ReadFile(from, said, (DWORD)(there < room ? there : room - 1), &got, NULL);
            said[got] = 0;
            CloseHandle(process.hThread), CloseHandle(process.hProcess);
        }
        if (has_list) DeleteProcThreadAttributeList(start.lpAttributeList);
        free(start.lpAttributeList);
        CloseHandle(from), CloseHandle(to);
        if (errors) CloseHandle(errors);
    }
    free(program), free(line);
}
#else
extern char **environ;

static void run(const char *work, char *said, size_t room) {
    said[0] = 0;
    int ends_of[2];
    if (pipe2(ends_of, O_CLOEXEC) != 0) return;
    posix_spawn_file_actions_t files;
    posix_spawnattr_t attributes;
    sigset_t none, all;
    sigemptyset(&none), sigfillset(&all);
    posix_spawn_file_actions_init(&files), posix_spawnattr_init(&attributes);
    posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&files, ends_of[1], 1);
    if (!getenv("INDIUM_VIDEO_LOG")) posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0);
#ifdef __GLIBC__
    // What else the app has open is not for a driver that may hang.
    posix_spawn_file_actions_addclosefrom_np(&files, 3);
#endif
    // This thread may have some held back, which would go on there.
    posix_spawnattr_setsigmask(&attributes, &none), posix_spawnattr_setsigdefault(&attributes, &all);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    char *const arguments[] = {"indium", app.argument, (char *)(uintptr_t)work, NULL};
    pid_t process;
    bool const runs = posix_spawn(&process, "/proc/self/exe", &files, &attributes, arguments, environ) == 0;
    posix_spawn_file_actions_destroy(&files), posix_spawnattr_destroy(&attributes);
    close(ends_of[1]);
    if (runs) {
        size_t has = 0;
        int64_t const begin = av_gettime_relative();
        for (;;) {
            int64_t const left = LIMIT_MS - (av_gettime_relative() - begin) / 1000;
            struct pollfd wait = {.fd = ends_of[0], .events = POLLIN};
            int const ready = left > 0 ? poll(&wait, 1, (int)left) : 0;
            if (ready < 0 && errno == EINTR) continue;
            ssize_t const got = ready > 0 && has < room - 1 ? read(ends_of[0], said + has, room - 1 - has) : 0;
            if (got <= 0) break;
            has += (size_t)got;
        }
        said[has] = 0;
        // One that hangs in the kernel does not end by that either: it is left to itself.
        kill(process, SIGKILL);
        for (int i = 0; i < 200 && waitpid(process, NULL, WNOHANG) == 0; i++) av_usleep(5000);
    }
    close(ends_of[0]);
}
#endif

// With trials_lock.
static struct trial *try(const char *what, const struct video_hardware *hardware, uint32_t coded, const struct encoder_setup *s) {
    struct trial *t = trials;
    while (t && strcmp(t->what, what) != 0) t = t->next;
    if (t) return t;
    t = calloc(1, sizeof(*t));
    snprintf(t->what, WHAT, "%s", what);
    t->verdict = UNTRIED, t->next = trials, trials = t;
    if (!app.argument) return t;
    char work[512], said[4096];
    if (s) {
        const struct picture *p = &s->picture;
        snprintf(work, sizeof(work), "e %08x " SETUP_FORMAT " %s", (unsigned)coded, p->width, p->height, p->depth, p->colorspace, p->ycbcr_enc, p->quantization, p->xfer_func, s->rate, s->rate_base,
                 (long long)s->bitrate, (long long)s->peak, (int)s->constant, s->gop, s->b_frames, s->profile, s->level, hardware->name);
    } else {
        snprintf(work, sizeof(work), "d %08x %s", (unsigned)coded, hardware->name);
    }
    int64_t const begin = av_gettime_relative();
    run(work, said, sizeof(said));
    char *driver = strstr(said, done);
    if (driver) {
        driver += strlen(done), driver[strcspn(driver, "\r\n")] = 0;
        t->verdict = FITS, snprintf(t->driver, DRIVER, "%s", driver);
    } else if (strstr(said, begun)) {
        t->verdict = FAILS;
    }
    // (Not begun: that says nothing of the hardware.)
    av_log(NULL, t->verdict == FAILS ? AV_LOG_WARNING : AV_LOG_INFO, "video device: tried %s in %d ms: %s %s\n", what, (int)((av_gettime_relative() - begin) / 1000),
           t->verdict == FITS ? "it came to its end, with" : t->verdict == FAILS ? "it did not come to its end" : "it did not begin", t->driver);
    return t;
}

// MARK: For the codecs

bool guard_begin(struct guarded **work, const struct video_hardware *hardware, uint32_t coded, const struct encoder_setup *setup) {
    if (*work || !hardware->driver) return true;
    if (hardware->is_there && !hardware->is_there()) return false;
    if (!app.is_on) return true;
    char what[WHAT], tried[WHAT];
    snprintf(what, WHAT, "%s %.4s %.100s", setup ? "encode" : "decode", (const char *)&coded, hardware->name);
    if (setup) snprintf(tried, WHAT, "%.120s %dx%d", what, setup->picture.width, setup->picture.height);
    else snprintf(tried, WHAT, "%s", what);
    pthread_mutex_lock(&trials_lock);
    struct trial const t = *try(tried, hardware, coded, setup);
    pthread_mutex_unlock(&trials_lock);
    if (t.verdict == FAILS) return false;
    pthread_mutex_lock(&lists_lock);
    bool const may = !has_fault(what, t.verdict == FITS ? t.driver : NULL);
    if (may) note(&works, what, t.driver), *work = works, keep();
    pthread_mutex_unlock(&lists_lock);
    if (!may) av_log(NULL, AV_LOG_WARNING, "video device: %s ended the app before\n", what);
    return may;
}

void guard_end(struct guarded **work) {
    if (!*work) return;
    pthread_mutex_lock(&lists_lock);
    for (struct guarded **g = &works; *g; g = &(*g)->next)
        if (*g == *work) {
            *g = (*work)->next;
            break;
        }
    keep();
    pthread_mutex_unlock(&lists_lock);
    free(*work);
    *work = NULL;
}

void guard_test(const struct guarded *work, uint64_t number) {
    const char *at = work ? getenv("INDIUM_VIDEO_FAULT") : NULL;
    if (at && *at >= '0' && *at <= '9' && number == strtoull(at, NULL, 10)) fault_now();
}
