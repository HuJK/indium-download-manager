// Runs FFmpeg's command-line tools inside the app. They were written to be started, to work once and to exit, so:
// - each tool is in the library once or more, with variables nobody else sees (scripts/build-ffmpeg.sh). A copy works
//   for one run at a time, and before each its variables get the values they had when the library was loaded;
// - each run has a thread of its own. What it starts belongs to it (NativeGate), so a line of the log, a file and a
//   connection are always somebody's; exit() ends the thread.
#include "../../NativeGate/gate.h"
#include "indiumhost.h"

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <pthread.h>
#include <string>
#include <vector>
#ifdef __APPLE__
#include <dlfcn.h>
#include <mach-o/loader.h>
#endif

extern "C" {
#include <libavutil/avutil.h>
#include <libavutil/log.h>
}

namespace {

struct Run {
    indium_media_host const *host;
    std::vector<char *> arguments;
    indium_gate_job *job = nullptr;
    int status = -1;
    std::atomic<int> level{AV_LOG_INFO};
    std::atomic<bool> stopped{false};
    struct Copy *copy = nullptr;
};

// One copy of a tool. Plain data: the tools introduce themselves before this file's own constructors ran.
struct Copy {
    char const *tool;
    int (*run)(int, char **);
    void (*stop)(void);
    // Where its variables are, and what was there when the library was loaded. What began as zero may be apart.
    struct Part {
        char *variables;
        size_t size;
        char *before;
    } parts[2];
    Run *busy;
};
Copy copies[8];
int count = 0;

std::mutex &lock() { static auto *mutex = new std::mutex; return *mutex; }
std::condition_variable &turn() { static auto *condition = new std::condition_variable; return *condition; }
std::vector<Run *> &runs() { static auto *list = new std::vector<Run *>; return *list; }

Run *current() { return static_cast<Run *>(indium_gate_context()); }

#ifdef __APPLE__
// The part of the library's memory a variable is in, which the build gave each copy one of.
void find(void *inside, Copy &copy) {
    Dl_info info;
    if (!dladdr(inside, &info)) abort();
    auto const *header = static_cast<mach_header_64 const *>(info.dli_fbase);
    auto const *command = reinterpret_cast<load_command const *>(header + 1);
    uint64_t base = 0;
    for (int pass = 0; pass < 2; ++pass, command = reinterpret_cast<load_command const *>(header + 1))
        for (uint32_t i = 0; i < header->ncmds; ++i, command = reinterpret_cast<load_command const *>(reinterpret_cast<char const *>(command) + command->cmdsize)) {
            if (command->cmd != LC_SEGMENT_64) continue;
            auto const *found = reinterpret_cast<segment_command_64 const *>(command);
            if (pass == 0) {
                if (!std::strcmp(found->segname, "__TEXT")) base = found->vmaddr;
                continue;
            }
            char *at = const_cast<char *>(reinterpret_cast<char const *>(header)) + (found->vmaddr - base);
            if (inside >= at && inside < at + found->vmsize) {
                if (std::strncmp(found->segname, "__TOOL", 6)) abort(); // it would put back what is not the tool's
                copy.parts[0] = {at, size_t(found->vmsize), nullptr};
                return;
            }
        }
    abort();
}
#elif defined(_WIN32)
extern "C" IMAGE_DOS_HEADER __ImageBase;
// The same in a DLL: the build gives each copy one section.
void find(void *inside, Copy &copy) {
    char *base = reinterpret_cast<char *>(&__ImageBase);
    auto const *header = reinterpret_cast<IMAGE_NT_HEADERS const *>(base + __ImageBase.e_lfanew);
    auto const *section = IMAGE_FIRST_SECTION(header);
    for (int i = 0; i < header->FileHeader.NumberOfSections; ++i, ++section) {
        char *at = base + section->VirtualAddress;
        if (inside < at || inside >= at + section->Misc.VirtualSize) continue;
        if (std::strncmp(reinterpret_cast<char const *>(section->Name), ".tool", 5)) abort(); // it would put back what is not the tool's
        copy.parts[0] = {at, section->Misc.VirtualSize, nullptr};
        return;
    }
    abort();
}
#else
// The same in ELF: the build gives each copy two sections, whose ends the linker knows by their names.
#define COPY(name) \
    extern "C" char __start_tool_##name##_data[], __stop_tool_##name##_data[], __start_tool_##name##_bss[], __stop_tool_##name##_bss[];
COPY(ffmpeg1) COPY(ffmpeg2) COPY(ffprobe)
#undef COPY
void find(void *inside, Copy &copy) {
    struct { char *data, *data_end, *bss, *bss_end; } const all[] = {
#define COPY(name) {__start_tool_##name##_data, __stop_tool_##name##_data, __start_tool_##name##_bss, __stop_tool_##name##_bss}
        COPY(ffmpeg1), COPY(ffmpeg2), COPY(ffprobe),
#undef COPY
    };
    for (auto const &one : all)
        if ((inside >= one.data && inside < one.data_end) || (inside >= one.bss && inside < one.bss_end)) {
            copy.parts[0] = {one.data, size_t(one.data_end - one.data), nullptr};
            copy.parts[1] = {one.bss, size_t(one.bss_end - one.bss), nullptr};
            return;
        }
    abort();
}
#endif

void log(void *about, int level, char const *format, va_list list) {
    level &= 0xff; // the rest is a colour
    auto *run = current();
    if (!run || !run->host->log || level > run->level) return;
    // A line comes in pieces.
    thread_local std::string line;
    thread_local int begun = 1;
    char piece[1024];
    va_list copy;
    va_copy(copy, list);
    av_log_format_line2(about, level, format, copy, piece, sizeof(piece), &begun);
    va_end(copy);
    line += piece;
    for (size_t end; (end = line.find_first_of("\r\n")) != std::string::npos; line.erase(0, end + 1))
        if (end) run->host->log(run->host->context, level, line.substr(0, end).c_str());
}

void *work(void *given) {
    auto *run = static_cast<Run *>(given);
    run->job = indium_gate_enter(run->host->folder, run);
    for (auto const &part : run->copy->parts)
        if (part.size) std::memcpy(part.variables, part.before, part.size);
    run->status = run->copy->run(int(run->arguments.size()) - 1, run->arguments.data());
    return nullptr;
}

} // namespace

extern "C" {

void indium_media_register(char const *tool, int (*run)(int, char **), void (*stop)(void), void *inside) {
    if (count == int(sizeof(copies) / sizeof(*copies))) abort();
    Copy &copy = copies[count++];
    copy = {tool, run, stop, {}, nullptr};
    find(inside, copy);
    for (auto &part : copy.parts) {
        if (!part.size) continue;
        part.before = static_cast<char *>(std::malloc(part.size));
        std::memcpy(part.before, part.variables, part.size);
    }
}

indium_media_host const *indium_media_current(void) {
    auto *run = current();
    return run ? run->host : nullptr;
}

void indium_media_set_level(int level) {
    if (auto *run = current()) run->level = level;
}

int indium_media_level(void) {
    auto *run = current();
    return run ? run->level.load() : AV_LOG_INFO;
}

int indium_media_stopped(void) {
    auto *run = current();
    return !run || run->stopped;
}

void indium_media_exit(int status) {
    if (auto *run = current()) run->status = status;
    pthread_exit(nullptr);
    abort(); // (mingw does not say that this never comes)
}

void indium_media_begin_log(void) {
    static bool const begun = [] {
        av_log_set_callback(log);
        return true;
    }();
    (void)begun;
}

int indium_media_run(char const *tool, int argc, char const *const *argv, indium_media_host const *host) {
    Run run;
    run.host = host;
    run.arguments.push_back(strdup(tool));
    for (int i = 0; i < argc; ++i) run.arguments.push_back(strdup(argv[i]));
    run.arguments.push_back(nullptr);
    {
        std::unique_lock<std::mutex> held(lock());
        indium_media_begin_log();
        runs().push_back(&run);
        turn().wait(held, [&] {
            if (run.stopped) return true;
            for (int i = 0; i < count && !run.copy; ++i)
                if (!copies[i].busy && !std::strcmp(copies[i].tool, tool)) run.copy = &copies[i];
            return run.copy != nullptr;
        });
        if (run.copy) run.copy->busy = &run;
    }
    if (run.copy) {
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        pthread_attr_setstacksize(&attributes, 4 << 20);
        pthread_t thread;
        if (pthread_create(&thread, &attributes, work, &run) == 0) pthread_join(thread, nullptr);
        pthread_attr_destroy(&attributes);
        if (run.job) indium_gate_leave(run.job);
    }
    {
        std::lock_guard<std::mutex> held(lock());
        if (run.copy) run.copy->busy = nullptr;
        runs().erase(std::find(runs().begin(), runs().end(), &run));
    }
    turn().notify_all();
    for (char *argument : run.arguments) std::free(argument);
    return run.stopped ? 255 : run.status;
}

void indium_media_stop(void *context) {
    std::lock_guard<std::mutex> held(lock());
    for (Run *run : runs())
        if (run->host->context == context && !run->stopped.exchange(true) && run->copy && run->copy->stop) run->copy->stop();
    turn().notify_all();
}

char const *indium_media_version(void) { return av_version_info(); }

} // extern "C"
