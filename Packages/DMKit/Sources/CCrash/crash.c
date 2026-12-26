#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "CCrash.h"

#if defined(_WIN32)

int indium_crash_begin(const char *path, const char *about) { (void) path, (void) about; return 0; }
void indium_crash_enter(const char *text, indium_crash_label *before) { (void) text; if (before != NULL) before->text[0] = 0; }
void indium_crash_leave(const indium_crash_label *before) { (void) before; }
void indium_crash_group(int number, const char *text) { (void) number, (void) text; }
void indium_crash_ask(int (*whose)(void)) { (void) whose; }
void indium_crash_note(const char *text) { (void) text; }
size_t indium_crash_running(char *out, size_t size) { if (size > 0) out[0] = 0; return 0; }

#else

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <sys/ucontext.h>
#else
#include <link.h>
#include <ucontext.h>
#endif

// ==== Who does what ====

#define THREADS 512
#define GROUPS 256
// Enough for the handlers here and in the libraries; the least the system takes.
#define SIGNAL_STACK (64 << 10)

struct thread {
    atomic_bool taken;
    uintptr_t thread;
    void *stack;
    indium_crash_label label;
};
static struct thread threads[THREADS];
static indium_crash_label groups[GROUPS];
static pthread_key_t key;
static pthread_once_t once = PTHREAD_ONCE_INIT;

static void copy(indium_crash_label *to, const char *text) {
    size_t i = 0;
    for (; text != NULL && text[i] != 0 && i < sizeof(to->text) - 1; i++)
        to->text[i] = text[i] == '\n' ? ' ' : text[i];
    memset(to->text + i, 0, sizeof(to->text) - i);
}

// The thread is over.
static void release(void *pointer) {
    struct thread *mine = pointer;
    if (mine == NULL)
        return;
    copy(&mine->label, NULL);
    if (mine->stack != NULL) {
        stack_t off = {.ss_flags = SS_DISABLE, .ss_size = SIGNAL_STACK};
        if (sigaltstack(&off, NULL) == 0)
            munmap(mine->stack, SIGNAL_STACK);
        mine->stack = NULL;
    }
    mine->thread = 0;
    atomic_store(&mine->taken, false);
}

static void prepare(void) { pthread_key_create(&key, release); }

static struct thread *mine(bool wants) {
    pthread_once(&once, prepare);
    struct thread *slot = pthread_getspecific(key);
    if (slot != NULL || !wants)
        return slot;
    for (int i = 0; i < THREADS; i++) {
        bool is_taken = false;
        if (!atomic_compare_exchange_strong(&threads[i].taken, &is_taken, true))
            continue;
        slot = &threads[i];
        slot->thread = (uintptr_t) pthread_self();
        // A stack that ran over leaves no room to say so.
        stack_t old;
        if (sigaltstack(NULL, &old) == 0 && (old.ss_flags & SS_DISABLE)) {
            void *memory = mmap(NULL, SIGNAL_STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            stack_t stack = {.ss_sp = memory, .ss_size = SIGNAL_STACK};
            if (memory != MAP_FAILED && sigaltstack(&stack, NULL) == 0)
                slot->stack = memory;
            else if (memory != MAP_FAILED)
                munmap(memory, SIGNAL_STACK);
        }
        pthread_setspecific(key, slot);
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

size_t indium_crash_running(char *out, size_t size) {
    size_t length = 0;
    for (int i = 0; i < THREADS + GROUPS; i++) {
        const char *text = i < THREADS ? threads[i].label.text : groups[i - THREADS].text;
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
    const char *path;
    uint8_t id[20];
    unsigned id_size;
} images[IMAGES];
static atomic_int image_count;

static void keep(uintptr_t start, uintptr_t end, const char *path, const uint8_t *id, unsigned id_size) {
    int i = atomic_fetch_add(&image_count, 1);
    if (i >= IMAGES)
        return;
    images[i].path = path;
    images[i].id_size = id_size < sizeof(images[i].id) ? id_size : sizeof(images[i].id);
    if (id != NULL)
        memcpy(images[i].id, id, images[i].id_size);
    images[i].start = start;
    images[i].end = end;
}

#if defined(__APPLE__)
// Also for each that is there already.
static void added(const struct mach_header *header, intptr_t slide) {
    const struct mach_header_64 *h = (const void *) header;
    if (h->magic != MH_MAGIC_64)
        return;
    const uint8_t *id = NULL;
    uintptr_t start = 0, end = 0;
    const struct load_command *command = (const void *) (h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++, command = (const void *) ((const char *) command + command->cmdsize)) {
        if (command->cmd == LC_UUID)
            id = ((const struct uuid_command *) command)->uuid;
        const struct segment_command_64 *segment = (const void *) command;
        if (command->cmd == LC_SEGMENT_64 && strcmp(segment->segname, SEG_TEXT) == 0) {
            start = (uintptr_t) segment->vmaddr + (uintptr_t) slide;
            end = start + segment->vmsize;
        }
    }
    Dl_info info;
    keep(start, end, dladdr(header, &info) != 0 ? info.dli_fname : NULL, id, id != NULL ? 16 : 0);
}
static void find_images(void) { _dyld_register_func_for_add_image(added); }
#else
static int added(struct dl_phdr_info *info, size_t size, void *unused) {
    (void) size, (void) unused;
    uintptr_t start = UINTPTR_MAX, end = 0;
    const uint8_t *id = NULL;
    unsigned id_size = 0;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *p = &info->dlpi_phdr[i];
        uintptr_t at = info->dlpi_addr + p->p_vaddr;
        if (p->p_type == PT_LOAD) {
            start = at < start ? at : start;
            end = at + p->p_memsz > end ? at + p->p_memsz : end;
        }
        if (p->p_type == PT_NOTE) {
            for (uintptr_t n = at; n + sizeof(ElfW(Nhdr)) <= at + p->p_memsz;) {
                const ElfW(Nhdr) *note = (const void *) n;
                uintptr_t name = n + sizeof(*note), body = name + ((note->n_namesz + 3u) & ~3u);
                if (note->n_type == 3 && note->n_namesz == 4 && memcmp((const void *) name, "GNU", 4) == 0) {
                    id = (const void *) body;
                    id_size = note->n_descsz;
                }
                n = body + ((note->n_descsz + 3u) & ~3u);
            }
        }
    }
    if (end > start)
        keep(start, end, info->dlpi_name, id, id_size);
    return 0;
}
static void find_images(void) { dl_iterate_phdr(added, NULL); }
#endif

// ==== The end ====

static int file = -1;
static char head[512];
static struct timespec began;
static char note[1024];
static atomic_flag has_note = ATOMIC_FLAG_INIT;
static _Atomic uintptr_t ending;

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
    for (size_t at = 0; at < line->length;) {
        ssize_t n = write(file, line->text + at, line->length - at);
        if (n <= 0 && errno != EINTR)
            break;
        at += n > 0 ? (size_t) n : 0;
    }
    line->length = 0;
}

static void add_address(struct line *line, uintptr_t at) {
    int count = atomic_load(&image_count);
    for (int i = 0; i < count && i < IMAGES; i++) {
        const struct image *image = &images[i];
        if (at < image->start || at >= image->end)
            continue;
        const char *name = image->path != NULL ? image->path : "?";
        for (const char *p = name; *p != 0; p++)
            name = *p == '/' ? p + 1 : name;
        add(line, "0x");
        add_number(line, at - image->start, 16);
        add(line, " ");
        for (unsigned j = 0; j < image->id_size; j++) {
            add_number(line, image->id[j] >> 4, 16);
            add_number(line, image->id[j] & 15, 16);
        }
        add(line, image->id_size == 0 ? "- " : " ");
        // The program itself has no name on Linux.
        return add(line, *name != 0 ? name : "program");
    }
    add(line, "0x");
    add_number(line, at, 16);
    add(line, " - ?");
}

static const int signals[] = {SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE};
#define SIGNALS (sizeof(signals) / sizeof(signals[0]))
static struct sigaction before[SIGNALS];

// Signed pointers: only the address.
#if defined(__APPLE__)
#define ADDRESS (((uintptr_t) 1 << 47) - 1)
#else
#define ADDRESS (((uintptr_t) 1 << 48) - 1)
#endif

// Where the thread was.
static void where(void *context, uintptr_t *pc, uintptr_t *link, uintptr_t *frame) {
    *pc = *link = *frame = 0;
#if defined(__APPLE__) && defined(__aarch64__)
    const ucontext_t *c = context;
    *pc = (uintptr_t) c->uc_mcontext->__ss.__pc, *link = (uintptr_t) c->uc_mcontext->__ss.__lr, *frame = (uintptr_t) c->uc_mcontext->__ss.__fp;
#elif defined(__APPLE__)
    const ucontext_t *c = context;
    *pc = (uintptr_t) c->uc_mcontext->__ss.__rip, *frame = (uintptr_t) c->uc_mcontext->__ss.__rbp;
#elif defined(__aarch64__)
    const ucontext_t *c = context;
    *pc = c->uc_mcontext.pc, *link = c->uc_mcontext.regs[30], *frame = c->uc_mcontext.regs[29];
#elif defined(__x86_64__)
    const ucontext_t *c = context;
    *pc = (uintptr_t) c->uc_mcontext.gregs[REG_RIP], *frame = (uintptr_t) c->uc_mcontext.gregs[REG_RBP];
#else
    (void) context;
#endif
}

// abort() ends the app itself when its signal comes back.
static bool is_abort(void *context) {
    uintptr_t pc, link, frame, start = (uintptr_t) abort & ADDRESS;
    where(context, &pc, &link, &frame);
    for (int i = 0; i < 4 && frame != 0 && (frame & 7) == 0; i++) {
        if ((link & ADDRESS) - start < 1024)
            return true;
        link = ((const uintptr_t *) frame)[1];
        frame = ((const uintptr_t *) frame)[0] & ADDRESS;
    }
    return false;
}

static void write_all(int sig, const siginfo_t *info, void *context) {
    struct line line = {.length = 0};
    struct timespec now, wall;
    clock_gettime(CLOCK_MONOTONIC, &now);
    clock_gettime(CLOCK_REALTIME, &wall);
    add(&line, head);
    done(&line);
    add(&line, "time ");
    add_number(&line, (uint64_t) wall.tv_sec, 10);
    add(&line, "\nafter ");
    add_number(&line, (uint64_t) (now.tv_sec - began.tv_sec), 10);
    add(&line, "\nsignal ");
    add_number(&line, (uint64_t) sig, 10);
    add(&line, "\ncode ");
    add_number(&line, (uint64_t) (unsigned) info->si_code, 10);
    add(&line, "\naddress 0x");
    add_number(&line, (uint64_t) (uintptr_t) info->si_addr, 16);
    done(&line);
    const struct thread *slot = pthread_getspecific(key);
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
    uintptr_t pc, link, frame;
    where(context, &pc, &link, &frame);
    add(&line, "frame ");
    add_address(&line, pc & ADDRESS);
    done(&line);
    if (link != 0) {
        add(&line, "frame ");
        add_address(&line, link & ADDRESS);
        done(&line);
    }
    // What is written above is safe already when the chain leads nowhere.
    uintptr_t given = 0;
    for (int i = 0; i < 64 && frame != 0 && (frame & 7) == 0 && frame > given; i++) {
        given = frame;
        uintptr_t from = ((const uintptr_t *) frame)[1] & ADDRESS;
        frame = ((const uintptr_t *) frame)[0] & ADDRESS;
        if (from == 0 || (i == 0 && from == (link & ADDRESS)))
            continue;
        add(&line, "frame ");
        add_address(&line, from);
        done(&line);
    }
}

static void write_others(void) {
    struct line line = {.length = 0};
    for (int i = 0; i < THREADS + GROUPS; i++) {
        const char *text = i < THREADS ? threads[i].label.text : groups[i - THREADS].text;
        if (text[0] == 0)
            continue;
        add(&line, "running ");
        add(&line, text);
        done(&line);
    }
    int (*whose)(void) = atomic_load(&ask);
    if (whose == NULL || pthread_getspecific(key) != NULL)
        return;
    // It looks at a variable of its thread, which may need memory where it never had it: not for long.
    signal(SIGALRM, SIG_DFL);
    sigset_t alarms;
    sigemptyset(&alarms);
    sigaddset(&alarms, SIGALRM);
    pthread_sigmask(SIG_UNBLOCK, &alarms, NULL);
    alarm(2);
    int number = whose();
    alarm(0);
    if (number < 0 || number >= GROUPS || groups[number].text[0] == 0)
        return;
    add(&line, "label ");
    add(&line, groups[number].text);
    done(&line);
}

static void ended(int sig, siginfo_t *info, void *context) {
    int saved_errno = errno;
    static atomic_int step;
    uintptr_t nobody = 0, me = (uintptr_t) pthread_self();
    if (!atomic_compare_exchange_strong(&ending, &nobody, me) && nobody != me) {
        // The first one tells, and ends all.
        for (;;)
            pause();
    }
    // Here again: the step before went wrong, so it is left.
    if (atomic_fetch_add(&step, 1) == 0) {
        sigset_t mask;
        sigemptyset(&mask);
        for (size_t i = 0; i < SIGNALS; i++)
            sigaddset(&mask, signals[i]);
        pthread_sigmask(SIG_UNBLOCK, &mask, NULL);
        write_all(sig, info, context);
    }
    if (atomic_fetch_add(&step, 1) <= 2)
        write_others();
    fsync(file);
    for (size_t i = 0; i < SIGNALS; i++)
        sigaction(signals[i], &before[i], NULL);
    errno = saved_errno;
    // Going back does the same again, now without this. What somebody sent does not come again by itself.
    bool is_sent = info->si_code <= 0 || info->si_code == SI_USER;
#if defined(__APPLE__) && defined(__aarch64__)
    // The code says nothing of it. The thread's last exception does: a system call is no error.
    is_sent = is_sent || ((const ucontext_t *) context)->uc_mcontext->__es.__esr >> 26 == 0x15;
#endif
    if (sig == SIGABRT ? !is_abort(context) : is_sent)
        raise(sig);
}

#if defined(__APPLE__)
void indium_crash_watch_exceptions(void);
#endif

int indium_crash_begin(const char *path, const char *about) {
    pthread_once(&once, prepare);
    file = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (file < 0)
        return errno;
    for (size_t i = 0; about[i] != 0 && i < sizeof(head) - 1; i++)
        head[i] = about[i] == '\n' ? ' ' : about[i];
    clock_gettime(CLOCK_MONOTONIC, &began);
    find_images();
    struct sigaction action = {.sa_sigaction = ended, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < SIGNALS; i++)
        sigaction(signals[i], &action, &before[i]);
#if defined(__APPLE__)
    indium_crash_watch_exceptions();
#endif
    // The caller's own stack may run over, too.
    mine(true);
    return 0;
}

#endif
