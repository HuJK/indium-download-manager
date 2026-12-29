// The folders the user picked, for everything in the app that knows files by their paths: the engines, plug-ins in JavaScript
// and WebAssembly, the Linux environment (docs/architecture.md, the section on `files.c`).
//
// Android gives an app a picked folder as `content://`: its files have ids that only their provider understands, and no paths.
// So each has a stand-in, an empty folder of the app's own, and a path that begins with it means a place in the picked folder.
//
// The functions here have the names of the system's. The dynamic linker looks for a library's calls in the library that was
// loaded first, libIndium.so, so all that it brings along comes here, unchanged. A path under a stand-in goes to Content.kt, which
// opens a real file, with a descriptor like any other; any other path goes to the system. Where it leads decides that once, and
// there is no second try. A folder is opened as a stand-in, too, a real folder, by whose descriptor its files are found again.
// Nothing can be made in one, so what does not come by here fails.
//
// What is different in a picked folder: no links, no names with : " < > | * ? \ or a dot at the end (EINVAL, as on FAT), times
// and rights are not kept (no error), and a rename over a file that is there takes several steps.
#undef _FORTIFY_SOURCE // its headers would define some of these functions themselves
#define _GNU_SOURCE
#include "files.h"

#include <android/api-level.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <limits.h>
#include <linux/openat2.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/time.h>
#include <sys/vfs.h>
#include <sys/xattr.h>
#include <linux/stat.h>
#include <unistd.h>
#include <utime.h>

// A function that takes the place of the system's. (build-library.sh reads their names from these lines.)
#define CALL __attribute__((visibility("default"), used))
// (What needs room for paths is apart: the engines' threads may have little stack, and most calls do not need it.)
#define APART __attribute__((noinline))

static void *system_library(void) {
    static _Atomic(void *) library;
    void *found = atomic_load_explicit(&library, memory_order_relaxed);
    if (found == NULL) atomic_store(&library, found = dlopen("libc.so", RTLD_NOW));
    return found;
}
#define REAL(name) ({ \
    static _Atomic(void *) real; \
    void *found_ = atomic_load_explicit(&real, memory_order_relaxed); \
    if (found_ == NULL) atomic_store(&real, found_ = dlsym(system_library(), #name)); \
    (__typeof__(&name)) found_; })

// MARK: The picked folders

typedef struct {
    char *stand; // under `home`: "shared-0123456789abcdef/Films"
    size_t length;
    long key; // what Content.kt knows it by
} Grant;

// Ends with NULL. A list that was replaced is not freed: someone may be reading it, and there are few.
static _Atomic(const Grant **) grants;
// Where the stand-ins are, as the app says it and as the kernel does ("/data/user/0/...", "/data/data/..."), and on what disk.
static struct { char path[PATH_MAX]; size_t length; } home[2];
static dev_t disk;

static bool any(void) { return atomic_load_explicit(&grants, memory_order_acquire) != NULL; }
static int fails(int error) { errno = error; return -1; }

static bool path_of(int fd, char path[PATH_MAX]) {
    char link[40];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = REAL(readlink)(link, path, PATH_MAX - 1);
    if (n <= 0) return false;
    path[n] = 0;
    return *path == '/';
}

// What comes after `home`; NULL: it is not in there.
static const char *under(const char *path) {
    for (int i = 0; i < 2; i++)
        if (strncmp(path, home[i].path, home[i].length) == 0 && (path[home[i].length] == '/' || path[home[i].length] == 0)) return path + home[i].length;
    return NULL;
}

// Whether a path may lead there: all that most calls cost. (errno stays in all of these.)
static bool is_near(int folder, const char *path) {
    if (!any() || path == NULL || *path == 0) return false;
    if (*path == '/') return under(path) != NULL;
    int const error = errno;
    char link[40] = "/proc/self/cwd", start[256];
    if (folder != AT_FDCWD) snprintf(link, sizeof link, "/proc/self/fd/%d", folder);
    ssize_t const n = REAL(readlink)(link, start, sizeof start - 1);
    errno = error;
    if (n <= 0) return false;
    start[n] = 0;
    return under(start) != NULL;
}

typedef struct {
    const Grant *grant;
    char path[PATH_MAX]; // in the picked folder: "2026/one.mkv", "" for itself
    bool slash; // the path said that it is a folder
    int why; // an errno, when it leads through what is not there
} Place;

static void leads_through(Place *at);

// Where a path leads, if that is in a picked folder. There are no links in there, so it is what the path says.
APART static bool find(int folder, const char *path, Place *at) {
    int const error = errno;
    char whole[PATH_MAX];
    size_t const n = strlen(path);
    bool found;
    if (*path == '/') found = snprintf(whole, PATH_MAX, "%s", path) < PATH_MAX;
    else {
        found = folder == AT_FDCWD ? getcwd(at->path, PATH_MAX) != NULL : path_of(folder, at->path);
        found = found && snprintf(whole, PATH_MAX, "%s/%s", at->path, path) < PATH_MAX;
    }
    errno = error;
    const char *rest = found ? under(whole) : NULL;
    if (rest == NULL || *rest != '/') return false;
    rest++;
    const Grant **g = atomic_load(&grants);
    while (g != NULL && *g != NULL && !(strncmp(rest, (*g)->stand, (*g)->length) == 0 && (rest[(*g)->length] == '/' || rest[(*g)->length] == 0))) g++;
    if (g == NULL || *g == NULL) return false;
    at->grant = *g;
    at->slash = n > 1 && path[n - 1] == '/';
    at->why = 0;
    *at->path = 0;
    rest += (*g)->length;
    for (size_t length = 0; *rest != 0;) {
        while (*rest == '/') rest++;
        size_t const part = strcspn(rest, "/");
        if (part == 2 && rest[0] == '.' && rest[1] == '.') {
            if (length == 0) return false; // out of it
            leads_through(at);
            while (length > 0 && at->path[--length] != '/') {}
        } else if (part > 0 && !(part == 1 && *rest == '.')) {
            if (part > NAME_MAX && at->why == 0) at->why = ENAMETOOLONG;
            if (length > 0) at->path[length++] = '/';
            memcpy(at->path + length, rest, part);
            length += part;
        }
        at->path[length] = 0;
        rest += part;
    }
    return true;
}

// MARK: Asking Content.kt

enum { STAT, OPEN, LIST, MKDIR, REMOVE, RENAME, SPACE, PATH }; // as there

typedef struct Question {
    int what;
    long folder, flags;
    const char *path, *other;
    jlong answer[6]; // an fd or 0, or -errno; STAT and OPEN: is it a folder, its number, size, time (ms), may it be written to
    char *list; // LIST, PATH
    size_t size;
    bool done;
    struct Question *next;
} Question;

static JavaVM *vm;
static jclass content;
static jmethodID method;
static pthread_mutex_t desk = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t asked = PTHREAD_COND_INITIALIZER, answered = PTHREAD_COND_INITIALIZER;
static Question *first, **last_ = &first;
static int idle, workers;

static jbyteArray bytes(JNIEnv *env, const char *text) {
    if (text == NULL) return NULL;
    jsize const n = (jsize) strlen(text);
    jbyteArray all = (*env)->NewByteArray(env, n);
    if (all != NULL) (*env)->SetByteArrayRegion(env, all, 0, n, (const jbyte *) text);
    return all;
}

static void answer(JNIEnv *env, Question *q) {
    q->answer[0] = -EIO;
    if ((*env)->PushLocalFrame(env, 16) != 0) { (*env)->ExceptionClear(env); return; }
    jlongArray numbers = (*env)->NewLongArray(env, 6);
    jbyteArray list = (*env)->CallStaticObjectMethod(env, content, method, q->what, (jlong) q->folder, bytes(env, q->path), bytes(env, q->other), (jlong) q->flags, numbers);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    else {
        (*env)->GetLongArrayRegion(env, numbers, 0, 6, q->answer);
        if (list != NULL) {
            q->size = (size_t) (*env)->GetArrayLength(env, list);
            q->list = malloc(q->size + 1);
            if (q->list != NULL) {
                (*env)->GetByteArrayRegion(env, list, 0, (jsize) q->size, (jbyte *) q->list);
                q->list[q->size] = 0;
            } else q->answer[0] = -ENOMEM;
        }
    }
    (*env)->PopLocalFrame(env, NULL);
}

// Java is asked on threads of its own: the engines' may have little stack, and signals of theirs.
static void *work(void *unused) {
    (void) unused;
    JNIEnv *env = NULL;
    JavaVMAttachArgs args = {JNI_VERSION_1_6, "Content", NULL};
    if ((*vm)->AttachCurrentThreadAsDaemon(vm, &env, &args) != JNI_OK) env = NULL;
    pthread_mutex_lock(&desk);
    for (;;) {
        while (first == NULL) {
            idle++;
            pthread_cond_wait(&asked, &desk);
            idle--;
        }
        Question *q = first;
        if ((first = q->next) == NULL) last_ = &first;
        pthread_mutex_unlock(&desk);
        if (env != NULL) answer(env, q); else q->answer[0] = -EIO;
        pthread_mutex_lock(&desk);
        q->done = true;
        pthread_cond_broadcast(&answered);
    }
    return NULL;
}

static long ask(Question *q) {
    pthread_mutex_lock(&desk);
    q->next = NULL;
    *last_ = q;
    last_ = &q->next;
    if (idle == 0 && workers < 8) {
        pthread_t thread;
        pthread_attr_t detached;
        sigset_t all, before;
        pthread_attr_init(&detached);
        pthread_attr_setdetachstate(&detached, PTHREAD_CREATE_DETACHED);
        // The engines' signals are not for it.
        sigfillset(&all);
        pthread_sigmask(SIG_SETMASK, &all, &before);
        if (pthread_create(&thread, &detached, work, NULL) == 0) workers++;
        pthread_sigmask(SIG_SETMASK, &before, NULL);
        pthread_attr_destroy(&detached);
    }
    pthread_cond_signal(&asked);
    if (workers == 0) q->answer[0] = -EIO; // there is no thread to be had
    else while (!q->done) pthread_cond_wait(&answered, &desk);
    pthread_mutex_unlock(&desk);
    return (long) q->answer[0];
}

static Question about(const Place *at, int what) { return (Question) {.what = what, .folder = at->grant->key, .path = at->path}; }

// 0 or a descriptor, or -1 with errno.
static int does(const Place *at, int what, long flags) {
    if (at->why != 0) return fails(at->why);
    Question q = about(at, what);
    q.flags = flags;
    long const r = ask(&q);
    free(q.list);
    return r < 0 ? fails((int) -r) : (int) r;
}

// 0, or the errno for what is not there.
static int look(const Place *at, Question *q) {
    *q = about(at, STAT);
    if (at->why != 0) return at->why;
    long const r = ask(q);
    return r < 0 ? (int) -r : at->slash && !q->answer[1] ? ENOTDIR : 0;
}

static void leads_through(Place *at) {
    Question q;
    if (at->why == 0) at->why = look(at, &q);
    if (at->why == 0 && !q.answer[1]) at->why = ENOTDIR;
}

// MARK: What a file is

static dev_t device(long folder) { return makedev(991, (unsigned) folder); }

static void describe(const Question *q, struct stat *status) {
    bool const is_folder = q->answer[1], writes = q->answer[5];
    memset(status, 0, sizeof *status);
    status->st_dev = device(q->folder);
    status->st_ino = (ino_t) q->answer[2];
    status->st_mode = is_folder ? S_IFDIR | (writes ? 0770 : 0550) : S_IFREG | (writes ? 0660 : 0440);
    status->st_nlink = is_folder ? 2 : 1;
    status->st_uid = getuid();
    status->st_gid = getgid();
    status->st_size = is_folder ? 4096 : (off_t) q->answer[3];
    status->st_blksize = 4096;
    status->st_blocks = (status->st_size + 511) / 512;
    status->st_mtim = (struct timespec) {q->answer[4] / 1000, q->answer[4] % 1000 * 1000000};
    status->st_atim = status->st_ctim = status->st_mtim;
}

// The files that were opened here, by what the system calls them: a descriptor is to be the same file as its path.
typedef struct { dev_t disk; ino_t file; long folder, number; } Known;
static Known *known;
static size_t room; // a power of two, at most half of it used
static _Atomic size_t used;
static pthread_mutex_t book = PTHREAD_MUTEX_INITIALIZER;

static Known *seat(Known *all, size_t size, dev_t disk_of, ino_t file) {
    size_t i = (size_t) (file * 0x9e3779b97f4a7c15u >> 32) & (size - 1);
    while (all[i].number != 0 && (all[i].disk != disk_of || all[i].file != file)) i = (i + 1) & (size - 1);
    return &all[i];
}
static void note(int fd, const Question *q) {
    struct stat status;
    if (REAL(fstat)(fd, &status) != 0) return;
    pthread_mutex_lock(&book);
    if (used * 2 >= room) {
        size_t const size = room == 0 ? 256 : room * 2;
        Known *more = calloc(size, sizeof *more);
        if (more == NULL && room == 0) { pthread_mutex_unlock(&book); return; }
        if (more != NULL) {
            for (size_t i = 0; i < room; i++) if (known[i].number != 0) *seat(more, size, known[i].disk, known[i].file) = known[i];
            free(known);
            known = more;
            room = size;
        }
    }
    Known *one = seat(known, room, status.st_dev, status.st_ino);
    bool const is_new = one->number == 0;
    if (!is_new || used + 1 < room) *one = (Known) {status.st_dev, status.st_ino, q->folder, (long) q->answer[2]};
    if (is_new && one->number != 0) used++;
    pthread_mutex_unlock(&book);
}
static bool recall(dev_t disk_of, ino_t file, Known *out) {
    if (atomic_load_explicit(&used, memory_order_relaxed) == 0) return false;
    pthread_mutex_lock(&book);
    *out = *seat(known, room, disk_of, file);
    pthread_mutex_unlock(&book);
    return out->number != 0;
}

// Of a file that is open: was it opened here?
APART static bool is_ours(int fd, const struct stat *status, Known *out) {
    char path[PATH_MAX];
    // (The number of one that is gone may be another's by now, in the app's own folder.)
    return S_ISREG(status->st_mode) && recall(status->st_dev, status->st_ino, out) && (!path_of(fd, path) || strstr(path, "/Android/data/") == NULL);
}
APART static bool stands_for(int fd, const struct stat *status, Place *at) {
    return S_ISDIR(status->st_mode) && status->st_dev == disk && is_near(fd, ".") && find(fd, ".", at);
}

APART static void dress(int fd, struct stat *status) {
    int const error = errno;
    Known one;
    if (S_ISREG(status->st_mode)) {
        if (is_ours(fd, status, &one)) {
            status->st_dev = device(one.folder);
            status->st_ino = (ino_t) one.number;
        }
    } else {
        Place at;
        Question q;
        if (stands_for(fd, status, &at) && look(&at, &q) == 0) describe(&q, status);
    }
    errno = error;
}
CALL int fstat(int fd, struct stat *status) {
    int const r = REAL(fstat)(fd, status);
    if (r == 0 && any() && (S_ISREG(status->st_mode) || (S_ISDIR(status->st_mode) && status->st_dev == disk))) dress(fd, status);
    return r;
}
CALL int fstat64(int fd, struct stat64 *status) { return fstat(fd, (struct stat *) status); }

APART static bool looked(int folder, const char *path, struct stat *status, int *r) {
    Place at;
    Question q;
    if (!find(folder, path, &at)) return false;
    int const why = look(&at, &q);
    if (why == 0) describe(&q, status);
    *r = why == 0 ? 0 : fails(why);
    return true;
}
CALL int fstatat(int folder, const char *path, struct stat *status, int flags) {
    int r;
    if ((flags & AT_EMPTY_PATH) && path != NULL && *path == 0 && folder != AT_FDCWD) return fstat(folder, status);
    return is_near(folder, path) && looked(folder, path, status, &r) ? r : REAL(fstatat)(folder, path, status, flags);
}
CALL int fstatat64(int folder, const char *path, struct stat64 *status, int flags) { return fstatat(folder, path, (struct stat *) status, flags); }
CALL int stat(const char *path, struct stat *status) { return fstatat(AT_FDCWD, path, status, 0); }
CALL int stat64(const char *path, struct stat64 *status) { return fstatat(AT_FDCWD, path, (struct stat *) status, 0); }
CALL int lstat(const char *path, struct stat *status) { return fstatat(AT_FDCWD, path, status, AT_SYMLINK_NOFOLLOW); }
CALL int lstat64(const char *path, struct stat64 *status) { return fstatat(AT_FDCWD, path, (struct stat *) status, AT_SYMLINK_NOFOLLOW); }

// (Its own name only since Android 11, and by number before.)
APART static int status_of(int folder, const char *path, int flags, unsigned mask, struct statx *out) {
    struct stat status;
    bool const by_fd = (flags & AT_EMPTY_PATH) && path != NULL && *path == 0;
    if (any() && (by_fd || is_near(folder, path))) {
        Place at;
        Known one;
        struct stat real;
        bool const ours = by_fd ? REAL(fstat)(folder, &real) == 0 && (is_ours(folder, &real, &one) || stands_for(folder, &real, &at)) : find(folder, path, &at);
        if (ours) {
            if ((by_fd ? fstat(folder, &status) : fstatat(folder, path, &status, 0)) != 0) return -1;
#define TIME(t) {.tv_sec = (t).tv_sec, .tv_nsec = (uint32_t) (t).tv_nsec}
            *out = (struct statx) {.stx_mask = STATX_BASIC_STATS, .stx_blksize = (uint32_t) status.st_blksize, .stx_nlink = (uint32_t) status.st_nlink, .stx_uid = status.st_uid, .stx_gid = status.st_gid,
                                   .stx_mode = (uint16_t) status.st_mode, .stx_ino = status.st_ino, .stx_size = (uint64_t) status.st_size, .stx_blocks = (uint64_t) status.st_blocks,
                                   .stx_atime = TIME(status.st_atim), .stx_mtime = TIME(status.st_mtim), .stx_ctime = TIME(status.st_ctim), .stx_dev_major = major(status.st_dev), .stx_dev_minor = minor(status.st_dev)};
            return 0;
        }
    }
    return (int) REAL(syscall)(__NR_statx, folder, path, flags, mask, out);
}
CALL int statx(int folder, const char *path, int flags, unsigned mask, struct statx *out) { return status_of(folder, path, flags, mask, out); }

// The disk a picked folder is on.
APART static bool measured(int folder, const char *path, struct statfs *disks, struct statvfs *volume, int *r) {
    Place at;
    Question q;
    if (!find(folder, path, &at)) return false;
    int why = look(&at, &q);
    int const fd = why == 0 ? does(&at, SPACE, 0) : fails(why);
    *r = fd < 0 ? -1 : disks != NULL ? REAL(fstatfs)(fd, disks) : REAL(fstatvfs)(fd, volume);
    why = errno;
    if (fd >= 0) close(fd);
    errno = why;
    return true;
}
CALL int statfs(const char *path, struct statfs *out) { int r; return is_near(AT_FDCWD, path) && measured(AT_FDCWD, path, out, NULL, &r) ? r : REAL(statfs)(path, out); }
CALL int statfs64(const char *path, struct statfs64 *out) { return statfs(path, (struct statfs *) out); }
CALL int statvfs(const char *path, struct statvfs *out) { int r; return is_near(AT_FDCWD, path) && measured(AT_FDCWD, path, NULL, out, &r) ? r : REAL(statvfs)(path, out); }
CALL int statvfs64(const char *path, struct statvfs64 *out) { return statvfs(path, (struct statvfs *) out); }
CALL int fstatfs(int fd, struct statfs *out) { int r; return is_near(fd, ".") && measured(fd, ".", out, NULL, &r) ? r : REAL(fstatfs)(fd, out); }
CALL int fstatfs64(int fd, struct statfs64 *out) { return fstatfs(fd, (struct statfs *) out); }
CALL int fstatvfs(int fd, struct statvfs *out) { int r; return is_near(fd, ".") && measured(fd, ".", NULL, out, &r) ? r : REAL(fstatvfs)(fd, out); }
CALL int fstatvfs64(int fd, struct statvfs64 *out) { return fstatvfs(fd, (struct statvfs *) out); }

// MARK: Stand-ins

static pthread_mutex_t yard = PTHREAD_MUTEX_INITIALIZER; // of all folders under `home`

static bool stand_in(const Place *at, char out[PATH_MAX]) {
    return snprintf(out, PATH_MAX, "%s/%s%s%s", home[0].path, at->grant->stand, *at->path ? "/" : "", at->path) < PATH_MAX;
}
// Runs `call` while something can be made in the folder that `path` is in, with `path` cut there.
#define IN_ITS_FOLDER(path, call) ({ \
    char *cut_ = strrchr(path, '/'); \
    *cut_ = 0; \
    REAL(chmod)(path, 0700); \
    *cut_ = '/'; \
    __typeof__(call) r_ = (call); \
    *cut_ = 0; \
    REAL(chmod)(path, 0500); \
    *cut_ = '/'; \
    r_; })

// Makes the one for a folder, and those above it. Under `yard`.
static void set_up(const Place *at, char path[PATH_MAX]) {
    if (!stand_in(at, path) || REAL(access)(path, F_OK) == 0) return;
    for (char *c = path + home[0].length + 1 + at->grant->length + 1; c <= path + strlen(path); c++) {
        if (*c != '/' && *c != 0) continue;
        char const kept = *c;
        *c = 0;
        if (REAL(access)(path, F_OK) != 0) IN_ITS_FOLDER(path, REAL(mkdirat)(AT_FDCWD, path, 0500));
        *c = kept;
        if (kept == 0) break;
    }
}
APART static int open_stand_in(const Place *at, int flags) {
    char path[PATH_MAX];
    pthread_mutex_lock(&yard);
    set_up(at, path);
    int const fd = REAL(openat)(AT_FDCWD, path, flags, 0), error = errno;
    pthread_mutex_unlock(&yard);
    errno = error;
    return fd;
}
APART static void take_down(const Place *at) {
    char path[PATH_MAX];
    int const error = errno;
    pthread_mutex_lock(&yard);
    if (*at->path != 0 && stand_in(at, path)) IN_ITS_FOLDER(path, REAL(unlinkat)(AT_FDCWD, path, AT_REMOVEDIR));
    pthread_mutex_unlock(&yard);
    errno = error;
}
// A folder has another name: whoever has it open is still in it.
APART static void follow(const Place *from, const Place *to) {
    int const error = errno;
    char *old = malloc(2 * PATH_MAX), *new = old + PATH_MAX;
    if (old == NULL) return;
    pthread_mutex_lock(&yard);
    if (stand_in(from, old) && REAL(access)(old, F_OK) == 0) {
        set_up(to, new);
        IN_ITS_FOLDER(new, REAL(unlinkat)(AT_FDCWD, new, AT_REMOVEDIR));
        REAL(chmod)(old, 0700);
        IN_ITS_FOLDER(old, IN_ITS_FOLDER(new, REAL(renameat)(AT_FDCWD, old, AT_FDCWD, new)));
        REAL(chmod)(new, 0500);
    }
    pthread_mutex_unlock(&yard);
    free(old);
    errno = error;
}

// MARK: Opening

// Opens what is at a place in a picked folder.
static int through(const Place *at, int flags) {
    if (at->why != 0) return fails(at->why);
    bool const writes = (flags & O_ACCMODE) != O_RDONLY || (flags & (O_CREAT | O_TRUNC)) != 0;
    if ((flags & __O_TMPFILE) == __O_TMPFILE) return fails(EOPNOTSUPP);
    Question q;
    if (at->slash || (flags & O_DIRECTORY) || *at->path == 0) {
        int const why = look(at, &q);
        if (why != 0) return fails(why == ENOENT && (flags & O_CREAT) ? EISDIR : why);
        if (!q.answer[1]) return fails(ENOTDIR);
        return writes ? fails(EISDIR) : open_stand_in(at, flags);
    }
    q = about(at, OPEN);
    q.flags = flags & (O_ACCMODE | O_CREAT | O_EXCL | O_TRUNC | O_APPEND);
    int const fd = (int) ask(&q);
    if (fd == -EISDIR && !writes) return open_stand_in(at, flags);
    if (fd < 0) return fails(-fd);
    note(fd, &q);
    if ((flags & O_TRUNC) && REAL(ftruncate)(fd, 0) != 0) {
        int const error = errno;
        close(fd);
        return fails(error);
    }
    if (flags & (O_APPEND | O_NONBLOCK)) fcntl(fd, F_SETFL, flags & (O_APPEND | O_NONBLOCK));
    REAL(fcntl)(fd, F_SETFD, flags & O_CLOEXEC ? FD_CLOEXEC : 0);
    return fd;
}

// False: it is in no picked folder.
APART static bool opened(int folder, const char *path, int flags, int *fd) {
    Place at;
    if (!find(folder, path, &at)) return false;
    *fd = through(&at, flags);
    return true;
}

static int opens(int folder, const char *path, int flags, mode_t mode) {
    int fd;
    if (is_near(folder, path) && opened(folder, path, flags & O_PATH ? flags & (O_PATH | O_DIRECTORY | O_CLOEXEC) : flags, &fd)) return fd;
    return REAL(openat)(folder, path, flags, mode);
}

#define MODE(flags) ({ \
    mode_t mode_ = 0; \
    if ((flags) & (O_CREAT | __O_TMPFILE)) { va_list list; va_start(list, flags); mode_ = (mode_t) va_arg(list, int); va_end(list); } \
    mode_; })

CALL int open(const char *path, int flags, ...) { return opens(AT_FDCWD, path, flags, MODE(flags)); }
CALL int open64(const char *path, int flags, ...) { return opens(AT_FDCWD, path, flags | O_LARGEFILE, MODE(flags)); }
CALL int openat(int folder, const char *path, int flags, ...) { return opens(folder, path, flags, MODE(flags)); }
CALL int openat64(int folder, const char *path, int flags, ...) { return opens(folder, path, flags | O_LARGEFILE, MODE(flags)); }
CALL int __open_2(const char *path, int flags) { return opens(AT_FDCWD, path, flags, 0); }
CALL int __openat_2(int folder, const char *path, int flags) { return opens(folder, path, flags, 0); }
CALL int creat(const char *path, mode_t mode) { return opens(AT_FDCWD, path, O_CREAT | O_TRUNC | O_WRONLY, mode); }

CALL FILE *fopen(const char *path, const char *mode) {
    int flags = strchr(mode, '+') ? O_RDWR : *mode == 'r' ? O_RDONLY : O_WRONLY, fd;
    if (*mode == 'w') flags |= O_CREAT | O_TRUNC;
    if (*mode == 'a') flags |= O_CREAT | O_APPEND;
    if (strchr(mode, 'x')) flags |= O_EXCL;
    if (strchr(mode, 'e')) flags |= O_CLOEXEC;
    if (!is_near(AT_FDCWD, path) || !opened(AT_FDCWD, path, flags, &fd)) return REAL(fopen)(path, mode);
    if (fd < 0) return NULL;
    FILE *file = fdopen(fd, mode);
    if (file == NULL) close(fd);
    return file;
}
CALL FILE *fopen64(const char *path, const char *mode) { return fopen(path, mode); }

CALL int truncate(const char *path, off_t size) {
    int fd;
    if (!is_near(AT_FDCWD, path) || !opened(AT_FDCWD, path, O_WRONLY | O_CLOEXEC, &fd)) return REAL(truncate)(path, size);
    if (fd < 0) return -1;
    int const done = REAL(ftruncate)(fd, size), error = errno;
    close(fd);
    errno = error;
    return done;
}
CALL int truncate64(const char *path, off64_t size) { return truncate(path, size); }

// Android 10's shared storage (sdcardfs) forgets that a file is only added to unless that was said while opening it: what is
// written would go over its beginning. (The WebAssembly engine says it before each write.)
APART static void to_end(int fd) {
    char path[PATH_MAX];
    int const error = errno;
    if (path_of(fd, path) && strncmp(path, "/storage/", 9) == 0) lseek(fd, 0, SEEK_END);
    errno = error;
}
CALL int fcntl(int fd, int what, ...) {
    va_list list;
    va_start(list, what);
    void *const value = va_arg(list, void *);
    va_end(list);
    int const r = REAL(fcntl)(fd, what, value);
    if (what == F_SETFL && r == 0 && ((intptr_t) value & O_APPEND) && android_get_device_api_level() < 30) to_end(fd);
    return r;
}

// mkstemp and its kin: the system's own open files without coming by here.
static void some_letters(char six[6]) {
    static const char letters[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    for (int i = 0; i < 6; i++) six[i] = letters[arc4random_uniform(62)];
}
static int temporary(char *template, int ending, int flags) {
    size_t const n = strlen(template);
    if (n < (size_t) ending + 6) return fails(EINVAL);
    for (int round = 0; round < 100; round++) {
        some_letters(template + n - ending - 6);
        int const fd = opens(AT_FDCWD, template, O_CREAT | O_EXCL | O_RDWR | flags, 0600);
        if (fd >= 0 || errno != EEXIST) return fd;
    }
    return -1;
}
APART static bool is_inside(const char *path) { Place at; return find(AT_FDCWD, path, &at); }
CALL int mkstemp(char *template) { return is_near(AT_FDCWD, template) && is_inside(template) ? temporary(template, 0, 0) : REAL(mkstemp)(template); }
CALL int mkstemp64(char *template) { return mkstemp(template); }
CALL int mkstemps(char *template, int ending) { return is_near(AT_FDCWD, template) && is_inside(template) ? temporary(template, ending, 0) : REAL(mkstemps)(template, ending); }
CALL int mkostemp(char *template, int flags) { return is_near(AT_FDCWD, template) && is_inside(template) ? temporary(template, 0, flags) : REAL(mkostemp)(template, flags); }

// MARK: Rights and times

APART static bool allowed(int folder, const char *path, int how, int *r) {
    Place at;
    Question q;
    if (!find(folder, path, &at)) return false;
    int const why = look(&at, &q);
    if (why != 0) *r = fails(why);
    else *r = ((how & W_OK) && !q.answer[5]) || ((how & X_OK) && !q.answer[1]) ? fails(EACCES) : 0;
    return true;
}
CALL int faccessat(int folder, const char *path, int how, int flags) {
    int r;
    return is_near(folder, path) && allowed(folder, path, how, &r) ? r : REAL(faccessat)(folder, path, how, flags);
}
CALL int access(const char *path, int how) { return faccessat(AT_FDCWD, path, how, 0); }

// Not kept, as on a disk with FAT.
APART static bool let_go(int folder, const char *path, int *r) {
    Place at;
    Question q;
    if (!find(folder, path, &at)) return false;
    int const why = look(&at, &q);
    *r = why == 0 ? 0 : fails(why);
    return true;
}
APART static bool let_go_open(int fd) {
    struct stat status;
    Known one;
    Place at;
    int const error = errno;
    bool const lets = any() && REAL(fstat)(fd, &status) == 0 && (is_ours(fd, &status, &one) || stands_for(fd, &status, &at));
    errno = error;
    return lets;
}
#define KEPT(folder, path, call) ({ int r_; is_near(folder, path) && let_go(folder, path, &r_) ? r_ : (call); })
CALL int chmod(const char *path, mode_t mode) { return KEPT(AT_FDCWD, path, REAL(chmod)(path, mode)); }
CALL int fchmodat(int folder, const char *path, mode_t mode, int flags) { return KEPT(folder, path, REAL(fchmodat)(folder, path, mode, flags)); }
CALL int chown(const char *path, uid_t user, gid_t group) { return KEPT(AT_FDCWD, path, REAL(chown)(path, user, group)); }
CALL int lchown(const char *path, uid_t user, gid_t group) { return KEPT(AT_FDCWD, path, REAL(lchown)(path, user, group)); }
CALL int fchownat(int folder, const char *path, uid_t user, gid_t group, int flags) { return KEPT(folder, path, REAL(fchownat)(folder, path, user, group, flags)); }
CALL int utimes(const char *path, const struct timeval times[2]) { return KEPT(AT_FDCWD, path, REAL(utimes)(path, times)); }
CALL int lutimes(const char *path, const struct timeval times[2]) { return KEPT(AT_FDCWD, path, REAL(lutimes)(path, times)); }
CALL int utime(const char *path, const struct utimbuf *times) { return KEPT(AT_FDCWD, path, REAL(utime)(path, times)); }
CALL int utimensat(int folder, const char *path, const struct timespec times[2], int flags) {
    if (path == NULL) return let_go_open(folder) ? 0 : REAL(utimensat)(folder, path, times, flags);
    return KEPT(folder, path, REAL(utimensat)(folder, path, times, flags));
}
CALL int fchmod(int fd, mode_t mode) { return let_go_open(fd) ? 0 : REAL(fchmod)(fd, mode); }
CALL int fchown(int fd, uid_t user, gid_t group) { return let_go_open(fd) ? 0 : REAL(fchown)(fd, user, group); }
CALL int futimens(int fd, const struct timespec times[2]) { return let_go_open(fd) ? 0 : REAL(futimens)(fd, times); }
CALL int futimes(int fd, const struct timeval times[2]) { return let_go_open(fd) ? 0 : REAL(futimes)(fd, times); }

// What there is not: `why`, when the file is there.
APART static bool lacks(int folder, const char *path, int why, int *r) {
    if (!let_go(folder, path, r)) return false;
    if (*r == 0) *r = fails(why);
    return true;
}
#define NONE(folder, path, why, call) ({ int r_; is_near(folder, path) && lacks(folder, path, why, &r_) ? r_ : (call); })
CALL ssize_t getxattr(const char *path, const char *name, void *value, size_t size) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(getxattr)(path, name, value, size)); }
CALL ssize_t lgetxattr(const char *path, const char *name, void *value, size_t size) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(lgetxattr)(path, name, value, size)); }
CALL int setxattr(const char *path, const char *name, const void *value, size_t size, int flags) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(setxattr)(path, name, value, size, flags)); }
CALL int lsetxattr(const char *path, const char *name, const void *value, size_t size, int flags) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(lsetxattr)(path, name, value, size, flags)); }
CALL ssize_t listxattr(const char *path, char *list, size_t size) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(listxattr)(path, list, size)); }
CALL ssize_t llistxattr(const char *path, char *list, size_t size) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(llistxattr)(path, list, size)); }
CALL int removexattr(const char *path, const char *name) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(removexattr)(path, name)); }
CALL int lremovexattr(const char *path, const char *name) { return NONE(AT_FDCWD, path, ENOTSUP, REAL(lremovexattr)(path, name)); }

// MARK: Links and paths

// Nothing but files and folders can be made there.
APART static bool refused(int folder, const char *path, int *r) {
    Place at;
    if (!find(folder, path, &at)) return false;
    Question q;
    int const why = look(&at, &q);
    *r = fails(why == 0 ? EEXIST : why == ENOENT ? EPERM : why);
    return true;
}
#define ONLY_FILES(folder, path, call) ({ int r_; is_near(folder, path) && refused(folder, path, &r_) ? r_ : (call); })
CALL int symlink(const char *target, const char *path) { return ONLY_FILES(AT_FDCWD, path, REAL(symlink)(target, path)); }
CALL int symlinkat(const char *target, int folder, const char *path) { return ONLY_FILES(folder, path, REAL(symlinkat)(target, folder, path)); }
CALL int link(const char *from, const char *path) { return ONLY_FILES(AT_FDCWD, path, NONE(AT_FDCWD, from, EXDEV, REAL(link)(from, path))); }
CALL int linkat(int from_folder, const char *from, int folder, const char *path, int flags) { return ONLY_FILES(folder, path, NONE(from_folder, from, EXDEV, REAL(linkat)(from_folder, from, folder, path, flags))); }
CALL int mknod(const char *path, mode_t mode, dev_t device_of) { return ONLY_FILES(AT_FDCWD, path, REAL(mknod)(path, mode, device_of)); }
CALL int mknodat(int folder, const char *path, mode_t mode, dev_t device_of) { return ONLY_FILES(folder, path, REAL(mknodat)(folder, path, mode, device_of)); }
CALL int mkfifo(const char *path, mode_t mode) { return ONLY_FILES(AT_FDCWD, path, REAL(mkfifo)(path, mode)); }
CALL int mkfifoat(int folder, const char *path, mode_t mode) { return ONLY_FILES(folder, path, REAL(mkfifoat)(folder, path, mode)); }

// Where a descriptor of ours is, as the app knows it: "/proc/self/fd/7" says where the file really is.
APART static ssize_t true_name(const char *path, char *out, size_t size) {
    char *end;
    long const fd = strtol(path + 14, &end, 10);
    struct stat status;
    Known one;
    int const error = errno;
    ssize_t n = -1;
    if (*end == 0 && REAL(fstat)((int) fd, &status) == 0 && is_ours((int) fd, &status, &one)) {
        const Grant **g = atomic_load(&grants);
        while (g != NULL && *g != NULL && (*g)->key != one.folder) g++;
        Question q = {.what = PATH, .folder = one.folder, .path = "", .flags = one.number};
        if (g != NULL && *g != NULL && ask(&q) == 0 && q.list != NULL) {
            char whole[PATH_MAX];
            int const length = snprintf(whole, sizeof whole, "%s/%s/%s", home[0].path, (*g)->stand, q.list);
            n = length < PATH_MAX ? length : -1;
            if (n > (ssize_t) size) n = (ssize_t) size;
            if (n > 0) memcpy(out, whole, (size_t) n);
        }
        free(q.list);
    }
    errno = error;
    return n;
}
CALL ssize_t readlinkat(int folder, const char *path, char *out, size_t size) {
    if (any() && strncmp(path, "/proc/self/fd/", 14) == 0) {
        ssize_t const n = true_name(path, out, size);
        if (n >= 0) return n;
    }
    return NONE(folder, path, EINVAL, REAL(readlinkat)(folder, path, out, size));
}
CALL ssize_t readlink(const char *path, char *out, size_t size) { return readlinkat(AT_FDCWD, path, out, size); }

APART static bool resolved(const char *path, char out[PATH_MAX], int *r) {
    Place at;
    if (!find(AT_FDCWD, path, &at)) return false;
    Question q;
    int const why = look(&at, &q);
    *r = why != 0 ? fails(why) : stand_in(&at, out) ? 0 : fails(ENAMETOOLONG);
    return true;
}
CALL char *realpath(const char *path, char *out) {
    int r;
    char *const room_for = out != NULL ? out : is_near(AT_FDCWD, path) ? malloc(PATH_MAX) : NULL;
    if (room_for != NULL && is_near(AT_FDCWD, path) && resolved(path, room_for, &r)) {
        if (r == 0) return room_for;
        int const error = errno;
        if (out == NULL) free(room_for);
        errno = error;
        return NULL;
    }
    if (out == NULL) free(room_for);
    return REAL(realpath)(path, out);
}
CALL int chdir(const char *path) {
    int fd;
    if (!is_near(AT_FDCWD, path) || !opened(AT_FDCWD, path, O_PATH | O_DIRECTORY | O_CLOEXEC, &fd)) return REAL(chdir)(path);
    if (fd < 0) return -1;
    int const r = fchdir(fd), error = errno;
    close(fd);
    errno = error;
    return r;
}

// MARK: What is in a folder

typedef struct Listing {
    DIR *folder;
    Place *place;
    char *text; // each: one byte that says whether it is a folder, eight with its number, its name, a zero
    size_t size, at, count; // "." and ".." are 0 and 1
    struct dirent entry;
    struct Listing *next;
} Listing;

static pthread_mutex_t shelf = PTHREAD_MUTEX_INITIALIZER;
static Listing *listings;
static atomic_int listed;

static Listing *listing(DIR *folder) {
    if (atomic_load_explicit(&listed, memory_order_relaxed) == 0) return NULL;
    pthread_mutex_lock(&shelf);
    Listing *l = listings;
    while (l != NULL && l->folder != folder) l = l->next;
    pthread_mutex_unlock(&shelf);
    return l;
}

// All that is in a folder; false with errno.
static bool names(const Place *at, char **text, size_t *size) {
    if (at->why != 0) { errno = at->why; return false; }
    Question q = about(at, LIST);
    long const r = ask(&q);
    if (r < 0) { free(q.list); errno = (int) -r; return false; }
    *text = q.list;
    *size = q.list == NULL ? 0 : q.size;
    return true;
}

APART static DIR *attach(DIR *folder) {
    if (folder == NULL || !is_near(dirfd(folder), ".")) return folder;
    int const error = errno;
    Listing *l = calloc(1, sizeof *l);
    if (l != NULL) l->place = malloc(sizeof *l->place);
    if (l == NULL || l->place == NULL || !find(dirfd(folder), ".", l->place) || !names(l->place, &l->text, &l->size)) {
        int const why = l == NULL || l->place == NULL ? ENOMEM : errno;
        if (l != NULL) free(l->place);
        free(l);
        REAL(closedir)(folder);
        errno = why;
        return NULL;
    }
    l->folder = folder;
    pthread_mutex_lock(&shelf);
    l->next = listings;
    listings = l;
    atomic_fetch_add(&listed, 1);
    pthread_mutex_unlock(&shelf);
    errno = error;
    return folder;
}

CALL DIR *fdopendir(int fd) { return attach(REAL(fdopendir)(fd)); }
CALL DIR *opendir(const char *path) {
    int fd;
    if (!is_near(AT_FDCWD, path) || !opened(AT_FDCWD, path, O_RDONLY | O_DIRECTORY | O_CLOEXEC, &fd)) return REAL(opendir)(path);
    if (fd < 0) return NULL;
    DIR *folder = REAL(fdopendir)(fd);
    if (folder == NULL) close(fd);
    return attach(folder);
}

CALL struct dirent *readdir(DIR *folder) {
    Listing *l = listing(folder);
    if (l == NULL) return REAL(readdir)(folder);
    l->entry.d_reclen = sizeof l->entry;
    if (l->count < 2) {
        l->entry.d_ino = 1;
        l->entry.d_type = DT_DIR;
        strcpy(l->entry.d_name, l->count == 0 ? "." : "..");
    } else {
        if (l->at + 10 > l->size) return NULL;
        const char *one = l->text + l->at;
        uint64_t number;
        memcpy(&number, one + 1, sizeof number);
        l->entry.d_ino = __builtin_bswap64(number);
        l->entry.d_type = *one ? DT_DIR : DT_REG;
        snprintf(l->entry.d_name, sizeof l->entry.d_name, "%s", one + 9);
        l->at += 10 + strlen(one + 9);
    }
    l->entry.d_off = (off_t) ++l->count;
    return &l->entry;
}
CALL struct dirent64 *readdir64(DIR *folder) { return (struct dirent64 *) readdir(folder); }

CALL void rewinddir(DIR *folder) {
    Listing *l = listing(folder);
    if (l == NULL) { REAL(rewinddir)(folder); return; }
    char *text;
    size_t size;
    l->at = l->count = 0;
    if (!names(l->place, &text, &size)) return;
    free(l->text);
    l->text = text;
    l->size = size;
}
CALL long telldir(DIR *folder) {
    Listing *l = listing(folder);
    return l == NULL ? REAL(telldir)(folder) : (long) l->count;
}
CALL void seekdir(DIR *folder, long place) {
    Listing *l = listing(folder);
    if (l == NULL) { REAL(seekdir)(folder, place); return; }
    l->at = l->count = 0;
    while (l->count < (size_t) (place < 0 ? 0 : place) && readdir(folder) != NULL) {}
}
CALL int closedir(DIR *folder) {
    Listing *l = listing(folder);
    if (l != NULL) {
        pthread_mutex_lock(&shelf);
        for (Listing **p = &listings; *p != NULL; p = &(*p)->next)
            if (*p == l) { *p = l->next; break; }
        atomic_fetch_sub(&listed, 1);
        pthread_mutex_unlock(&shelf);
        free(l->text);
        free(l->place);
        free(l);
    }
    return REAL(closedir)(folder);
}

// MARK: Making folders, renaming, deleting

APART static bool made(int folder, const char *path, int *r) {
    Place at;
    if (!find(folder, path, &at)) return false;
    *r = does(&at, MKDIR, 0);
    return true;
}
CALL int mkdirat(int folder, const char *path, mode_t mode) { int r; return is_near(folder, path) && made(folder, path, &r) ? r : REAL(mkdirat)(folder, path, mode); }
CALL int mkdir(const char *path, mode_t mode) { return mkdirat(AT_FDCWD, path, mode); }
CALL char *mkdtemp(char *template) {
    if (!is_near(AT_FDCWD, template) || !is_inside(template)) return REAL(mkdtemp)(template);
    size_t const n = strlen(template);
    if (n < 6 || strcmp(template + n - 6, "XXXXXX") != 0) { errno = EINVAL; return NULL; }
    for (int round = 0; round < 100; round++) {
        some_letters(template + n - 6);
        if (mkdir(template, 0700) == 0) return template;
        if (errno != EEXIST) return NULL;
    }
    return NULL;
}

APART static bool removed(int folder, const char *path, int flags, int *r) {
    Place at;
    if (!find(folder, path, &at)) return false;
    bool const is_folder = flags & AT_REMOVEDIR;
    *r = at.slash && !is_folder ? fails(ENOTDIR) : does(&at, REMOVE, is_folder);
    if (*r == 0 && is_folder) take_down(&at);
    return true;
}
static int removes(int folder, const char *path, int flags) {
    int r;
    return is_near(folder, path) && removed(folder, path, flags, &r) ? r : REAL(unlinkat)(folder, path, flags);
}
CALL int unlink(const char *path) { return removes(AT_FDCWD, path, 0); }
CALL int unlinkat(int folder, const char *path, int flags) { return removes(folder, path, flags); }
CALL int rmdir(const char *path) { return removes(AT_FDCWD, path, AT_REMOVEDIR); }
CALL int remove(const char *path) {
    struct stat status;
    int const error = errno;
    bool const is_folder = lstat(path, &status) == 0 && S_ISDIR(status.st_mode);
    errno = error;
    return removes(AT_FDCWD, path, is_folder ? AT_REMOVEDIR : 0);
}

APART static bool renamed(int from_folder, const char *from, int to_folder, const char *to, unsigned flags, int *r) {
    Place *a = malloc(2 * sizeof *a), *b = a + 1;
    *r = -1;
    if (a == NULL) { errno = ENOMEM; return true; }
    bool const inside = find(from_folder, from, a), into = find(to_folder, to, b);
    if (!inside && !into) { free(a); return false; }
    Question q;
    int why = 0;
    // Between a picked folder and elsewhere a file is copied, as between two disks.
    if (!inside || !into || a->grant != b->grant) why = EXDEV;
    else if (flags & ~1u) why = EINVAL; // RENAME_NOREPLACE is 1
    else if ((why = look(a, &q)) == 0 && b->why != 0) why = b->why;
    bool const is_folder = why == 0 && q.answer[1];
    if (why == 0 && b->slash && !is_folder) why = ENOTDIR;
    if (why == 0) {
        q = about(a, RENAME);
        q.other = b->path;
        q.flags = flags;
        why = (int) -ask(&q);
    }
    if (why == 0 && is_folder && strcmp(a->path, b->path) != 0) follow(a, b);
    free(a);
    *r = why == 0 ? 0 : fails(why);
    return true;
}
static int renames(int from_folder, const char *from, int to_folder, const char *to, unsigned flags) {
    int r;
    if ((is_near(from_folder, from) || is_near(to_folder, to)) && renamed(from_folder, from, to_folder, to, flags, &r)) return r;
    return flags == 0 ? REAL(renameat)(from_folder, from, to_folder, to) : (int) REAL(syscall)(__NR_renameat2, from_folder, from, to_folder, to, flags);
}
CALL int rename(const char *from, const char *to) { return renames(AT_FDCWD, from, AT_FDCWD, to, 0); }
CALL int renameat(int from_folder, const char *from, int to_folder, const char *to) { return renames(from_folder, from, to_folder, to, 0); }
CALL int renameat2(int from_folder, const char *from, int to_folder, const char *to, unsigned flags) { return renames(from_folder, from, to_folder, to, flags); }

// Those that call the kernel by number.
CALL long syscall(long number, ...) {
    long a[6];
    va_list list;
    va_start(list, number);
    for (int i = 0; i < 6; i++) a[i] = va_arg(list, long);
    va_end(list);
    if (any()) {
        int fd;
        switch (number) {
            case __NR_openat: return opens((int) a[0], (const char *) a[1], (int) a[2], (mode_t) a[3]);
            case __NR_openat2:
                if (is_near((int) a[0], (const char *) a[1]) && opened((int) a[0], (const char *) a[1], (int) ((const struct open_how *) a[2])->flags, &fd)) return fd;
                break;
            case __NR_unlinkat: return removes((int) a[0], (const char *) a[1], (int) a[2]);
            case __NR_renameat: return renames((int) a[0], (const char *) a[1], (int) a[2], (const char *) a[3], 0);
            case __NR_renameat2: return renames((int) a[0], (const char *) a[1], (int) a[2], (const char *) a[3], (unsigned) a[4]);
            case __NR_newfstatat: return fstatat((int) a[0], (const char *) a[1], (struct stat *) a[2], (int) a[3]);
            case __NR_fstat: return fstat((int) a[0], (struct stat *) a[1]);
            case __NR_statx: return status_of((int) a[0], (const char *) a[1], (int) a[2], (unsigned) a[3], (struct statx *) a[4]);
            case __NR_mkdirat: return mkdirat((int) a[0], (const char *) a[1], (mode_t) a[2]);
            case __NR_readlinkat: return readlinkat((int) a[0], (const char *) a[1], (char *) a[2], (size_t) a[3]);
            case __NR_faccessat: return faccessat((int) a[0], (const char *) a[1], (int) a[2], 0);
        }
    }
    return REAL(syscall)(number, a[0], a[1], a[2], a[3], a[4], a[5]);
}

// MARK: Walking a tree (fts(3)): the system's reads folders without coming by here. Foundation copies and deletes with it.

typedef struct Step {
    struct Step *above;
    DIR *folder;
    FTSENT *entry;
} Step;
typedef struct Walk {
    struct Walk *next;
    char **roots;
    size_t count, at;
    Step *step; // the folders the current entry is in
    FTSENT *now;
    int (*order)(const FTSENT **, const FTSENT **);
} Walk;

static Walk *walks; // under `shelf`
static atomic_int walking;

static Walk *walk(FTS *tree) {
    if (atomic_load_explicit(&walking, memory_order_relaxed) == 0) return NULL;
    pthread_mutex_lock(&shelf);
    Walk *w = walks;
    while (w != NULL && (void *) w != (void *) tree) w = w->next;
    pthread_mutex_unlock(&shelf);
    return w;
}

static FTSENT *entry(const char *folder, const char *name, int level, FTSENT *parent) {
    size_t const n = strlen(name), all = (folder != NULL ? strlen(folder) + 1 : 0) + n;
    // In one piece: the entry with its name, the path, the status.
    FTSENT *e = calloc(1, sizeof *e + n + all + 1 + sizeof(struct stat) + 16);
    if (e == NULL) return NULL;
    strcpy(e->fts_name, name);
    e->fts_path = e->fts_accpath = e->fts_name + n + 1;
    e->fts_statp = (struct stat *) (((uintptr_t) e->fts_path + all + 1 + 15) & ~(uintptr_t) 15);
    if (folder != NULL) snprintf(e->fts_path, all + 1, "%s%s%s", folder, folder[strlen(folder) - 1] == '/' ? "" : "/", name);
    else strcpy(e->fts_path, name);
    e->fts_pathlen = strlen(e->fts_path);
    e->fts_namelen = n;
    e->fts_level = level;
    e->fts_parent = parent;
    if (lstat(e->fts_path, e->fts_statp) != 0) {
        e->fts_info = FTS_NS;
        e->fts_errno = errno;
        return e;
    }
    mode_t const mode = e->fts_statp->st_mode;
    e->fts_ino = e->fts_statp->st_ino;
    e->fts_dev = e->fts_statp->st_dev;
    e->fts_nlink = e->fts_statp->st_nlink;
    e->fts_info = S_ISDIR(mode) ? FTS_D : S_ISREG(mode) ? FTS_F : S_ISLNK(mode) ? FTS_SL : FTS_DEFAULT;
    return e;
}

CALL FTS *fts_open(char *const *roots, int options, int (*order)(const FTSENT **, const FTSENT **)) {
    bool ours = false;
    size_t n = 0;
    for (; roots[n] != NULL; n++) ours = ours || (is_near(AT_FDCWD, roots[n]) && is_inside(roots[n]));
    if (!ours) return REAL(fts_open)(roots, options, order);
    Walk *w = calloc(1, sizeof *w);
    if (w == NULL || (w->roots = calloc(n + 1, sizeof *w->roots)) == NULL) { free(w); return NULL; }
    for (; w->count < n; w->count++) w->roots[w->count] = strdup(roots[w->count]);
    pthread_mutex_lock(&shelf);
    w->next = walks;
    walks = w;
    atomic_fetch_add(&walking, 1);
    pthread_mutex_unlock(&shelf);
    return (FTS *) w;
}

CALL FTSENT *fts_read(FTS *tree) {
    Walk *w = walk(tree);
    if (w == NULL) return REAL(fts_read)(tree);
    FTSENT *now = w->now;
    if (now != NULL && now->fts_info == FTS_D) {
        // Into it, unless it is to be left out.
        if (now->fts_instr == FTS_SKIP) { now->fts_info = FTS_DP; return now; }
        Step *step = calloc(1, sizeof *step);
        DIR *folder = step != NULL ? opendir(now->fts_path) : NULL;
        if (folder == NULL) {
            now->fts_errno = errno;
            now->fts_info = FTS_DNR;
            free(step);
            return now;
        }
        step->folder = folder;
        step->entry = now;
        step->above = w->step;
        w->step = step;
    } else free(now);
    w->now = NULL;
    if (w->step != NULL) {
        FTSENT *in = w->step->entry;
        for (struct dirent *next; (next = readdir(w->step->folder)) != NULL;)
            if (strcmp(next->d_name, ".") != 0 && strcmp(next->d_name, "..") != 0) return w->now = entry(in->fts_path, next->d_name, in->fts_level + 1, in);
        Step *done = w->step;
        w->step = done->above;
        closedir(done->folder);
        free(done);
        in->fts_info = FTS_DP;
        return w->now = in;
    }
    if (w->at < w->count) return w->now = entry(NULL, w->roots[w->at++], FTS_ROOTLEVEL, NULL);
    errno = 0;
    return NULL;
}

CALL int fts_close(FTS *tree) {
    Walk *w = walk(tree);
    if (w == NULL) return REAL(fts_close)(tree);
    pthread_mutex_lock(&shelf);
    for (Walk **p = &walks; *p != NULL; p = &(*p)->next)
        if (*p == w) { *p = w->next; break; }
    atomic_fetch_sub(&walking, 1);
    pthread_mutex_unlock(&shelf);
    free(w->now);
    for (Step *s = w->step, *above; s != NULL; s = above) {
        above = s->above;
        closedir(s->folder);
        free(s->entry);
        free(s);
    }
    for (size_t i = 0; i < w->count; i++) free(w->roots[i]);
    free(w->roots);
    free(w);
    return 0;
}

// MARK: Kotlin

static char *text(JNIEnv *env, jobjectArray all, jsize at) {
    jbyteArray one = (*env)->GetObjectArrayElement(env, all, at);
    jsize const n = (*env)->GetArrayLength(env, one);
    char *out = calloc(1, (size_t) n + 1);
    if (out != NULL) (*env)->GetByteArrayRegion(env, one, 0, n, (jbyte *) out);
    (*env)->DeleteLocalRef(env, one);
    return out;
}

// The stand-ins' paths, ".../<one for each>/<its name>", and what they are asked for by.
static void folders(JNIEnv *env, jclass type, jobjectArray all, jlongArray keys) {
    (void) type;
    jsize const n = (*env)->GetArrayLength(env, all);
    const Grant **list = n > 0 ? calloc((size_t) n + 1, sizeof *list) : NULL;
    for (jsize i = 0, k = 0; list != NULL && i < n; i++) {
        char *path = text(env, all, i), *cut = path;
        for (int up = 0; cut != NULL && up < 2; up++) {
            cut = cut == path ? strrchr(path, '/') : memrchr(path, '/', (size_t) (cut - path));
        }
        Grant *g = calloc(1, sizeof *g);
        jlong key;
        if (cut == NULL || cut == path || g == NULL) break;
        if (home[0].length == 0) {
            struct stat status;
            *cut = 0;
            int const fd = REAL(openat)(AT_FDCWD, path, O_PATH | O_DIRECTORY | O_CLOEXEC, 0);
            snprintf(home[0].path, PATH_MAX, "%s", path);
            if (fd < 0 || !path_of(fd, home[1].path) || REAL(fstat)(fd, &status) != 0) break;
            close(fd);
            disk = status.st_dev;
            home[1].length = strlen(home[1].path);
            home[0].length = strlen(home[0].path);
        }
        (*env)->GetLongArrayRegion(env, keys, i, 1, &key);
        g->stand = cut + 1;
        g->length = strlen(g->stand);
        g->key = (long) key;
        list[k++] = g;
    }
    atomic_store_explicit(&grants, list, memory_order_release);
}

// A card is taken out: what is still open on it is shut, whoever has it, and gives EBADF from now on. The system waits a few seconds,
// and then ends every app that has a file open there. (There is nothing that shuts them for all threads at once: whoever closes such a
// descriptor and opens another in this very moment loses that one.)
static void shut(JNIEnv *env, jclass type, jlong key) {
    (void) env, (void) type;
    int const nothing = REAL(openat)(AT_FDCWD, home[0].path, O_PATH | O_DIRECTORY | O_CLOEXEC, 0);
    int const list = REAL(openat)(AT_FDCWD, "/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
    DIR *all = list >= 0 ? REAL(fdopendir)(list) : NULL;
    for (struct dirent *one; nothing >= 0 && all != NULL && (one = REAL(readdir)(all)) != NULL;) {
        char *end;
        int const fd = (int) strtol(one->d_name, &end, 10);
        struct stat status;
        Known file;
        if (end != one->d_name && REAL(fstat)(fd, &status) == 0 && is_ours(fd, &status, &file) && file.folder == (long) key) dup3(nothing, fd, O_CLOEXEC);
    }
    if (all != NULL) REAL(closedir)(all); else if (list >= 0) close(list);
    if (nothing >= 0) close(nothing);
}

bool indium_files_begin(JavaVM *machine, JNIEnv *env, const char *name) {
    vm = machine;
    jclass found = (*env)->FindClass(env, name);
    if (found == NULL) return false;
    content = (*env)->NewGlobalRef(env, found);
    method = (*env)->GetStaticMethodID(env, content, "ask", "(IJ[B[BJ[J)[B");
    const JNINativeMethod natives[] = {{"folders", "([[B[J)V", (void *) folders}, {"shut", "(J)V", (void *) shut}};
    return method != NULL && (*env)->RegisterNatives(env, content, natives, 2) == JNI_OK;
}
