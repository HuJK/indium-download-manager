// The folders the user picked, for everything in the app that knows files by their paths: the engines, plug-ins in JavaScript
// and WebAssembly, the Linux environment (docs/architecture.md, the section on `files.c`).
//
// Android gives an app a picked folder as `content://`, not as a path. Its path is there, and some of what is done by it is
// open to every app: to ask what is at it (stat), to open a folder, to make one. The rest the system refuses: to open, rename
// and delete files; and a list of the folder leaves out, without a word, what other apps made.
//
// So the functions here have the names of the system's. The dynamic linker looks for a library's calls in the library that was
// loaded first, libIndium.so, so all that it brings along comes here, unchanged. Which folders were picked is known: where a
// path leads decides once which way a call goes, and there is no second try. In a picked folder it is `content://` (Content.kt),
// which opens a real file, with a descriptor like any other; anywhere else it is the system, whatever it says.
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
#include <sys/syscall.h>
#include <sys/time.h>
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
    char *path, *tree, *document; // "/storage/emulated/0/Films", "content://.../tree/primary%3AFilms", "primary:Films"
    size_t length;
    bool writes;
} Grant;

// Ends with NULL. A list that was replaced is not freed: someone may be reading it, and there are few.
static _Atomic(const Grant **) grants;

static bool any(void) { return atomic_load_explicit(&grants, memory_order_relaxed) != NULL; }
static int fails(int error) { errno = error; return -1; }

// The innermost one that holds a path. (The storage does not tell upper from lower case.)
static const Grant *holder(const char *path) {
    const Grant *best = NULL;
    for (const Grant **g = atomic_load(&grants); g != NULL && *g != NULL; g++)
        if (strncasecmp(path, (*g)->path, (*g)->length) == 0 && (path[(*g)->length] == '/' || path[(*g)->length] == 0) && (best == NULL || (*g)->length > best->length)) best = *g;
    return best;
}

static bool path_of(int fd, char path[PATH_MAX]) {
    char link[40];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = REAL(readlink)(link, path, PATH_MAX - 1);
    if (n <= 0) return false;
    path[n] = 0;
    return *path == '/';
}

typedef struct {
    const Grant *grant;
    char path[PATH_MAX], document[PATH_MAX], parent[PATH_MAX]; // of the parent: its document
    char *name; // in `path`; "" for the picked folder itself
    bool slash; // the path said that it is a folder
} Place;

static void name_documents(Place *at) {
    const char *rest = at->path + at->grant->length;
    while (*rest == '/') rest++;
    size_t n = strlen(at->grant->document);
    const char *between = n > 0 && at->grant->document[n - 1] == ':' ? "" : "/";
    if (*rest == 0) {
        snprintf(at->document, PATH_MAX, "%s", at->grant->document);
        *at->parent = 0;
        at->name = at->path + strlen(at->path);
        return;
    }
    snprintf(at->document, PATH_MAX, "%s%s%s", at->grant->document, between, rest);
    at->name = strrchr(at->path, '/') + 1;
    snprintf(at->parent, PATH_MAX, "%s", at->document);
    char *cut = strrchr(at->parent, '/');
    if (cut != NULL && (size_t) (cut - at->parent) >= n) *cut = 0;
    else snprintf(at->parent, PATH_MAX, "%s", at->grant->document);
}

// The storage the apps share has no links, so a path in it is what it says. (errno stays in all of these.)
static bool is_shared(const char *path) { return strncmp(path, "/storage/", 9) == 0; }

// Whether a path may lead there: all that most calls cost.
static bool is_near_storage(int folder, const char *path) {
    if (path == NULL || *path == 0) return false;
    if (*path == '/') return is_shared(path) || strncmp(path, "/sdcard", 7) == 0 || strncmp(path, "/mnt/", 5) == 0;
    int const error = errno;
    char link[40] = "/proc/self/cwd", start[10] = "";
    if (folder != AT_FDCWD) snprintf(link, sizeof link, "/proc/self/fd/%d", folder);
    bool const near = REAL(readlink)(link, start, 9) == 9 && is_shared(start);
    errno = error;
    return near;
}
static bool is_near(int folder, const char *path) { return any() && is_near_storage(folder, path); }

// The path without "." and "//".
static bool plain(const char *path, char out[PATH_MAX]) {
    size_t n = 0;
    while (*path != 0) {
        while (*path == '/') path++;
        size_t const part = strcspn(path, "/");
        if (part > 0 && !(part == 1 && *path == '.')) {
            if (n + part + 2 > PATH_MAX) return false;
            out[n++] = '/';
            memcpy(out + n, path, part);
            n += part;
        }
        path += part;
    }
    out[n] = 0;
    return n > 0;
}

// Where a path leads, if that is in the shared storage.
static bool follow(int folder, const char *path, Place *at) {
    if (!is_near_storage(folder, path)) return false;
    int const error = errno;
    char whole[PATH_MAX];
    bool found = false;
    size_t const n = strlen(path);
    at->slash = n > 1 && path[n - 1] == '/';
    if (*path == '/') found = snprintf(whole, PATH_MAX, "%s", path) < PATH_MAX;
    else if (folder == AT_FDCWD) found = getcwd(at->path, PATH_MAX) != NULL && snprintf(whole, PATH_MAX, "%s/%s", at->path, path) < PATH_MAX;
    else found = path_of(folder, at->path) && snprintf(whole, PATH_MAX, "%s/%s", at->path, path) < PATH_MAX;
    // By another name of the storage, or back up: the system knows where that is. What is there not has no place.
    if (found && (!is_shared(whole) || strncmp(whole, "/storage/self/", 14) == 0 || strstr(whole, "/..") != NULL)) {
        char *cut = strrchr(whole, '/'), name[NAME_MAX + 2] = "";
        while (cut > whole && cut[1] == 0) { *cut = 0; cut = strrchr(whole, '/'); }
        if (strcmp(cut, "/..") != 0 && strcmp(cut, "/.") != 0) {
            found = strlen(cut + 1) <= NAME_MAX;
            if (found) strcpy(name, cut + 1);
            *cut = 0;
        }
        int const fd = found ? REAL(openat)(AT_FDCWD, *whole ? whole : "/", O_PATH | O_DIRECTORY | O_CLOEXEC) : -1;
        found = fd >= 0 && path_of(fd, at->path) && snprintf(whole, PATH_MAX, "%s/%s", at->path, name) < PATH_MAX;
        if (fd >= 0) close(fd);
    }
    found = found && plain(whole, at->path) && is_shared(at->path);
    errno = error;
    return found;
}

// The same, if that is in a picked folder.
static bool find(int folder, const char *path, Place *at) {
    if (!follow(folder, path, at) || (at->grant = holder(at->path)) == NULL) return false;
    name_documents(at);
    return true;
}

static bool look(const char *path, struct stat *status) {
    int const error = errno;
    bool const there = REAL(fstatat)(AT_FDCWD, path, status, AT_SYMLINK_NOFOLLOW) == 0;
    errno = error;
    return there;
}

// 0, or the errno for what is not there.
static int missing(const Place *at, struct stat *status) {
    int const error = errno, r = REAL(fstatat)(AT_FDCWD, at->path, status, AT_SYMLINK_NOFOLLOW), why = r == 0 ? 0 : errno;
    errno = error;
    return why == 0 && at->slash && !S_ISDIR(status->st_mode) ? ENOTDIR : why;
}

// MARK: Asking Content.kt

enum { OPEN, CREATE, RENAME, MOVE, DELETE, LIST };

typedef struct Question {
    int what;
    const char *tree, *document, *other, *third;
    long answer; // an fd or 0; -errno
    char *list; // LIST: the names, each with its zero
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
    q->answer = -EIO;
    if ((*env)->PushLocalFrame(env, 16) != 0) { (*env)->ExceptionClear(env); return; }
    jintArray number = (*env)->NewIntArray(env, 1);
    jbyteArray list = (*env)->CallStaticObjectMethod(env, content, method, q->what, bytes(env, q->tree), bytes(env, q->document), bytes(env, q->other), bytes(env, q->third), number);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    else {
        jint n;
        (*env)->GetIntArrayRegion(env, number, 0, 1, &n);
        q->answer = n;
        if (list != NULL) {
            q->size = (size_t) (*env)->GetArrayLength(env, list);
            q->list = malloc(q->size + 1);
            if (q->list != NULL) (*env)->GetByteArrayRegion(env, list, 0, (jsize) q->size, (jbyte *) q->list);
            else q->answer = -ENOMEM;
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
        if (env != NULL) answer(env, q); else q->answer = -EIO;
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
    if (workers == 0) q->answer = -EIO; // there is no thread to be had
    else while (!q->done) pthread_cond_wait(&answered, &desk);
    pthread_mutex_unlock(&desk);
    return q->answer;
}

// 0, or -1 with errno.
static int does(int what, const Place *at, const char *document, const char *other, const char *third) {
    Question q = {.what = what, .tree = at->grant->tree, .document = document, .other = other, .third = third};
    long const r = ask(&q);
    return r < 0 ? fails((int) -r) : (int) r;
}

// MARK: Opening

// `content://` fails when two make the same name at the same time, or gives the second one another name.
static int make(const Place *at) {
    static pthread_mutex_t locks[32] = {[0 ... 31] = PTHREAD_MUTEX_INITIALIZER};
    unsigned hash = 5381;
    for (const char *c = at->path; *c != 0; c++) hash = hash * 33 + (unsigned char) (*c >= 'A' && *c <= 'Z' ? *c + 32 : *c);
    pthread_mutex_t *lock = &locks[hash % 32];
    struct stat status;
    pthread_mutex_lock(lock);
    int result = look(at->path, &status) ? fails(EEXIST) : does(CREATE, at, at->parent, at->name, NULL);
    // Another app may have been first.
    if (result != 0 && errno == EIO && look(at->path, &status)) errno = EEXIST;
    pthread_mutex_unlock(lock);
    return result;
}

// Opens what is at a place in a picked folder.
static int through(const Place *at, int flags) {
    bool const writes = (flags & O_ACCMODE) != O_RDONLY || (flags & (O_CREAT | O_TRUNC)) != 0;
    if ((flags & __O_TMPFILE) == __O_TMPFILE) return fails(EOPNOTSUPP);
    // Another thread may make it, or delete it, in between.
    for (int round = 0; round < 5; round++) {
        struct stat status;
        int const why = missing(at, &status);
        if (why != 0 && (why != ENOENT || !(flags & O_CREAT))) return fails(why);
        if (why == 0) {
            if ((flags & (O_CREAT | O_EXCL)) == (O_CREAT | O_EXCL)) return fails(EEXIST);
            // To look into a folder everyone may.
            if (S_ISDIR(status.st_mode)) return writes ? fails(EISDIR) : REAL(openat)(AT_FDCWD, at->path, flags, 0);
            if (flags & O_DIRECTORY) return fails(ENOTDIR);
        }
        if (writes && !at->grant->writes) return fails(EACCES);
        if (why != 0) {
            if (at->slash) return fails(EISDIR);
            if (make(at) != 0) {
                if (errno == EEXIST && !(flags & O_EXCL)) continue;
                return -1;
            }
        }
        // For reading, too: "r" has the system look through the file first, and it may answer with a converted copy.
        int const fd = does(OPEN, at, at->document, at->grant->writes ? "rw" : "r", NULL);
        if (fd < 0) {
            if (errno == ENOENT && (flags & (O_CREAT | O_EXCL)) == O_CREAT) continue;
            return -1;
        }
        if ((flags & O_TRUNC) && REAL(ftruncate)(fd, 0) != 0) {
            int const error = errno;
            close(fd);
            return fails(error);
        }
        if (flags & (O_APPEND | O_NONBLOCK)) fcntl(fd, F_SETFL, flags & (O_APPEND | O_NONBLOCK));
        fcntl(fd, F_SETFD, flags & O_CLOEXEC ? FD_CLOEXEC : 0);
        return fd;
    }
    return fails(EAGAIN);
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
    if (is_near(folder, path) && (flags & O_PATH) == 0 && opened(folder, path, flags, &fd)) return fd;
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
    if (path_of(fd, path) && is_shared(path)) lseek(fd, 0, SEEK_END);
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
static int temporary(char *template, int ending, int flags) {
    static const char letters[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    size_t const n = strlen(template);
    if (n < (size_t) ending + 6) return fails(EINVAL);
    for (int round = 0; round < 100; round++) {
        for (char *c = template + n - ending - 6; c < template + n - ending; c++) *c = letters[arc4random_uniform(62)];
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
    struct stat status;
    if (!find(folder, path, &at)) return false;
    int const why = missing(&at, &status);
    if (why != 0) *r = fails(why);
    else *r = ((how & W_OK) && !at.grant->writes) || ((how & X_OK) && !S_ISDIR(status.st_mode)) ? fails(EACCES) : 0;
    return true;
}
CALL int faccessat(int folder, const char *path, int how, int flags) {
    int r;
    return is_near(folder, path) && allowed(folder, path, how, &r) ? r : REAL(faccessat)(folder, path, how, flags);
}
CALL int access(const char *path, int how) { return faccessat(AT_FDCWD, path, how, 0); }

// Not kept, as on a disk with FAT: in a picked folder, and of any folder in the shared storage. (Of its own files there the
// app can set them; its own place, Android/data, is a disk like any other.)
static bool forgets(const char *path, mode_t mode) { return holder(path) != NULL || (S_ISDIR(mode) && is_shared(path) && strstr(path, "/Android/data/") == NULL); }
APART static bool let_go(int folder, const char *path, int *r) {
    Place at;
    struct stat status;
    if (!follow(folder, path, &at)) return false;
    int const why = missing(&at, &status);
    if (why == 0 && !forgets(at.path, status.st_mode)) return false;
    *r = why == 0 ? 0 : fails(why);
    return true;
}
APART static bool let_go_open(int fd) {
    char path[PATH_MAX];
    struct stat status;
    int const error = errno;
    bool const lets = path_of(fd, path) && is_shared(path) && fstat(fd, &status) == 0 && forgets(path, status.st_mode);
    errno = error;
    return lets;
}
#define KEPT(folder, path, call) ({ int r_; is_near_storage(folder, path) && let_go(folder, path, &r_) ? r_ : (call); })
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

// MARK: What is in a folder

typedef struct Listing {
    DIR *folder;
    const Grant *grant;
    char *document, *names, **all;
    size_t count, at; // "." and ".." are 0 and 1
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

// The names of all that is in a folder; false with errno.
static bool names(const Grant *grant, const char *document, char **text, char ***all, size_t *count) {
    Question q = {.what = LIST, .tree = grant->tree, .document = document};
    long const r = ask(&q);
    if (r < 0) { free(q.list); errno = (int) -r; return false; }
    size_t n = 0;
    for (size_t i = 0; i < q.size; i++) n += q.list[i] == 0;
    char **list = malloc((n + 1) * sizeof *list);
    if (list == NULL) { free(q.list); errno = ENOMEM; return false; }
    size_t k = 0;
    for (char *c = q.list; k < n; c += strlen(c) + 1) list[k++] = c;
    *text = q.list;
    *all = list;
    *count = n;
    return true;
}

APART static DIR *attach(DIR *folder) {
    if (folder == NULL || !any()) return folder;
    Place at;
    int const error = errno;
    if (!path_of(dirfd(folder), at.path) || (at.grant = holder(at.path)) == NULL) { errno = error; return folder; }
    name_documents(&at);
    Listing *l = calloc(1, sizeof *l);
    if (l == NULL || (l->document = strdup(at.document)) == NULL || !names(at.grant, at.document, &l->names, &l->all, &l->count)) {
        int const why = errno;
        if (l != NULL) free(l->document);
        free(l);
        REAL(closedir)(folder);
        errno = why;
        return NULL;
    }
    l->folder = folder;
    l->grant = at.grant;
    pthread_mutex_lock(&shelf);
    l->next = listings;
    listings = l;
    atomic_fetch_add(&listed, 1);
    pthread_mutex_unlock(&shelf);
    errno = error;
    return folder;
}

CALL DIR *opendir(const char *path) { return attach(REAL(opendir)(path)); }
CALL DIR *fdopendir(int fd) { return attach(REAL(fdopendir)(fd)); }

CALL struct dirent *readdir(DIR *folder) {
    Listing *l = listing(folder);
    if (l == NULL) return REAL(readdir)(folder);
    while (l->at < l->count + 2) {
        const char *name = l->at == 0 ? "." : l->at == 1 ? ".." : l->all[l->at - 2];
        l->at++;
        struct stat status;
        int const error = errno;
        bool const there = REAL(fstatat)(dirfd(folder), name, &status, AT_SYMLINK_NOFOLLOW) == 0;
        errno = error;
        if (!there || strlen(name) > NAME_MAX) continue; // gone since
        l->entry.d_ino = status.st_ino;
        l->entry.d_off = (off_t) l->at;
        l->entry.d_reclen = sizeof l->entry;
        l->entry.d_type = S_ISDIR(status.st_mode) ? DT_DIR : DT_REG;
        strcpy(l->entry.d_name, name);
        return &l->entry;
    }
    return NULL;
}
CALL struct dirent64 *readdir64(DIR *folder) { return (struct dirent64 *) readdir(folder); }

CALL void rewinddir(DIR *folder) {
    Listing *l = listing(folder);
    if (l == NULL) { REAL(rewinddir)(folder); return; }
    char *text, **all;
    size_t count;
    l->at = 0;
    if (!names(l->grant, l->document, &text, &all, &count)) return;
    free(l->names);
    free(l->all);
    l->names = text;
    l->all = all;
    l->count = count;
}
CALL long telldir(DIR *folder) {
    Listing *l = listing(folder);
    return l == NULL ? REAL(telldir)(folder) : (long) l->at;
}
CALL void seekdir(DIR *folder, long place) {
    Listing *l = listing(folder);
    if (l == NULL) REAL(seekdir)(folder, place);
    else l->at = place < 0 ? 0 : (size_t) place;
}
CALL int closedir(DIR *folder) {
    Listing *l = listing(folder);
    if (l != NULL) {
        pthread_mutex_lock(&shelf);
        for (Listing **p = &listings; *p != NULL; p = &(*p)->next)
            if (*p == l) { *p = l->next; break; }
        atomic_fetch_sub(&listed, 1);
        pthread_mutex_unlock(&shelf);
        free(l->names);
        free(l->all);
        free(l->document);
        free(l);
    }
    return REAL(closedir)(folder);
}

// MARK: Renaming, deleting (a folder everyone may make)

static int is_empty(const Place *at) {
    char *text, **all;
    size_t count;
    if (!names(at->grant, at->document, &text, &all, &count)) return -1;
    free(text);
    free(all);
    return count == 0;
}

// A file that was large and just written may refuse to go once (seen in Android 16).
static int discard(const Place *at, const char *path, const char *document) {
    for (int round = 0;; round++) {
        struct stat status;
        if (does(DELETE, at, document, NULL, NULL) == 0 || !look(path, &status)) return 0;
        if (round == 5) return -1;
        usleep(20000 << round);
    }
}

APART static bool removed(int folder, const char *path, int flags, int *r) {
    Place at;
    struct stat status;
    if (!find(folder, path, &at)) return false;
    *r = -1;
    int const why = missing(&at, &status);
    bool const is_folder = why == 0 && S_ISDIR(status.st_mode);
    if (why != 0) errno = why;
    else if ((flags & AT_REMOVEDIR) && !is_folder) errno = ENOTDIR;
    else if (!(flags & AT_REMOVEDIR) && is_folder) errno = EISDIR;
    else if (!at.grant->writes) errno = EACCES;
    else if (*at.name == 0) errno = EBUSY;
    else {
        // `content://` deletes a folder with all that is in it.
        int const empty = is_folder ? is_empty(&at) : 1;
        if (empty == 0) errno = ENOTEMPTY;
        if (empty > 0) *r = discard(&at, at.path, at.document);
    }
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
    return removes(AT_FDCWD, path, look(path, &status) && S_ISDIR(status.st_mode) ? AT_REMOVEDIR : 0);
}

// The same folder, another name.
static void beside(char out[PATH_MAX], const char *whole, const char *name) {
    const char *cut = strrchr(whole, '/'), *root = strrchr(whole, ':');
    if (cut == NULL || (root != NULL && root > cut)) cut = root;
    snprintf(out, PATH_MAX, "%.*s%s", (int) (cut + 1 - whole), whole, name);
}

// One of them picked, inside of another: the picked folder that holds both.
static void agree(Place *a, Place *b) {
    for (const Grant **g = atomic_load(&grants); a->grant != b->grant && g != NULL && *g != NULL; g++) {
        size_t const n = (*g)->length;
        if (strncasecmp(a->path, (*g)->path, n) != 0 || a->path[n] != '/' || strncasecmp(b->path, (*g)->path, n) != 0 || b->path[n] != '/') continue;
        a->grant = b->grant = *g;
        name_documents(a);
        name_documents(b);
    }
}

APART static bool renamed(int from_folder, const char *from, int to_folder, const char *to, unsigned flags, int *r) {
    Place *a = malloc(3 * sizeof *a), *b = a + 1;
    *r = -1;
    if (a == NULL) { errno = ENOMEM; return true; }
    bool const inside = find(from_folder, from, a), into = find(to_folder, to, b);
    if (!inside && !into) { free(a); return false; }
    int result = -1;
    struct stat old, new;
#define STOP(why) do { errno = (why); goto end; } while (0)
    if (inside && into) agree(a, b);
    // Between a picked folder and elsewhere a file is copied, as between two disks.
    if (!inside || !into || a->grant != b->grant) STOP(EXDEV);
    if (!a->grant->writes) STOP(EACCES);
    if (*a->name == 0 || *b->name == 0) STOP(EBUSY);
    if (flags & ~1u) STOP(EINVAL); // RENAME_NOREPLACE is 1
    int const gone = missing(a, &old), nowhere = missing(b, &new);
    if (gone != 0) STOP(gone);
    if (nowhere != 0 && nowhere != ENOENT) STOP(nowhere);
    size_t const n = strlen(a->path);
    if (strncasecmp(a->path, b->path, n) == 0 && b->path[n] == '/') STOP(EINVAL);
    bool const same_folder = strcasecmp(a->parent, b->parent) == 0;
    bool there = nowhere == 0;
    if (there && (flags & 1u)) STOP(EEXIST);
    if (there && new.st_ino == old.st_ino && new.st_dev == old.st_dev) {
        if (strcmp(a->path, b->path) == 0) { result = 0; goto end; }
        there = false; // only another case
    }
    char aside[40] = "", between[40], *document = a[2].document, *path = a[2].path;
    snprintf(between, sizeof between, ".indium-%08x%08x", arc4random(), arc4random());
    if (there) {
        if (S_ISDIR(old.st_mode) && !S_ISDIR(new.st_mode)) STOP(ENOTDIR);
        if (!S_ISDIR(old.st_mode) && S_ISDIR(new.st_mode)) STOP(EISDIR);
        if (S_ISDIR(new.st_mode)) {
            int const empty = is_empty(b);
            if (empty < 0) goto end;
            if (!empty) STOP(ENOTEMPTY);
        }
        // Out of the way, not deleted: it comes back if the other cannot take its place.
        snprintf(aside, sizeof aside, ".indium-%08x%08x", arc4random(), arc4random());
        if (does(RENAME, b, b->document, aside, NULL) != 0) goto end;
    }
    if (same_folder && strcasecmp(a->name, b->name) != 0) result = does(RENAME, a, a->document, b->name, NULL);
    else {
        // By a name that is free in both folders.
        result = does(RENAME, a, a->document, between, NULL);
        if (result == 0) {
            const char *home = a->parent;
            beside(document, a->document, between);
            if (!same_folder && (result = does(MOVE, a, document, a->parent, b->parent)) == 0) {
                home = b->parent;
                beside(document, b->document, between);
            }
            if (result == 0) result = does(RENAME, a, document, b->name, NULL);
            if (result != 0) {
                int const why = errno;
                if (home == b->parent && does(MOVE, a, document, b->parent, a->parent) == 0) beside(document, a->document, between);
                does(RENAME, a, document, a->name, NULL);
                errno = why;
            }
        }
    }
    if (*aside != 0) {
        int const why = errno;
        beside(document, b->document, aside);
        beside(path, b->path, aside);
        if (result == 0) discard(b, path, document);
        else does(RENAME, b, document, b->name, NULL);
        errno = why;
    }
end:;
    int const why = errno;
    free(a);
    errno = why;
    *r = result;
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
    if (REAL(fstatat)(AT_FDCWD, e->fts_path, e->fts_statp, AT_SYMLINK_NOFOLLOW) != 0) {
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

// Four for each: its path, its tree, its document there, "rw" or "r".
static void folders(JNIEnv *env, jclass type, jobjectArray all) {
    (void) type;
    jsize const n = (*env)->GetArrayLength(env, all) / 4;
    const Grant **list = n > 0 ? calloc((size_t) n + 1, sizeof *list) : NULL;
    for (jsize i = 0, k = 0; list != NULL && i < n; i++) {
        Grant *g = calloc(1, sizeof *g);
        char *writes = text(env, all, i * 4 + 3);
        if (g == NULL || writes == NULL) break;
        g->path = text(env, all, i * 4);
        g->tree = text(env, all, i * 4 + 1);
        g->document = text(env, all, i * 4 + 2);
        g->writes = strcmp(writes, "rw") == 0;
        free(writes);
        if (g->path == NULL || g->tree == NULL || g->document == NULL) break;
        g->length = strlen(g->path);
        list[k++] = g;
    }
    atomic_store(&grants, list);
}

bool indium_files_begin(JavaVM *machine, JNIEnv *env, const char *name) {
    vm = machine;
    jclass found = (*env)->FindClass(env, name);
    if (found == NULL) return false;
    content = (*env)->NewGlobalRef(env, found);
    method = (*env)->GetStaticMethodID(env, content, "ask", "(I[B[B[B[B[I)[B");
    const JNINativeMethod natives[] = {{"folders", "([[B)V", (void *) folders}};
    return method != NULL && (*env)->RegisterNatives(env, content, natives, 1) == JNI_OK;
}
