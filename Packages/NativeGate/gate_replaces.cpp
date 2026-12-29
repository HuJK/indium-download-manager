// Linked with a library written in another language, into one framework: its system calls become the app's (gate.h). A
// static library's calls are found here first, because these have the system's names; they are hidden, so nothing outside
// the framework sees them. Programs are not started.
#define INDIUM_GATE_REPLACES
#include "gate.cpp"

#include <pthread.h>
#include <spawn.h>
#ifdef __ANDROID__
#include <atomic>
#include <sys/syscall.h>
#include <unistd.h>
#endif

#define HIDDEN extern "C" __attribute__((visibility("hidden"), used))

HIDDEN int connect(int fd, sockaddr const *address, socklen_t length) { return indium_connect(fd, address, length); }
HIDDEN int accept(int fd, sockaddr *address, socklen_t *length) { return indium_accept(fd, address, length); }
HIDDEN ssize_t sendmsg(int fd, msghdr const *message, int flags) { return indium_sendmsg(fd, message, flags); }
HIDDEN ssize_t sendto(int fd, void const *data, size_t size, int flags, sockaddr const *address, socklen_t length) {
    return indium_sendto(fd, data, size, flags, address, length);
}
HIDDEN ssize_t recvmsg(int fd, msghdr *message, int flags) { return indium_recvmsg(fd, message, flags); }
HIDDEN ssize_t recvfrom(int fd, void *data, size_t size, int flags, sockaddr *address, socklen_t *length) {
    return indium_recvfrom(fd, data, size, flags, address, length);
}
HIDDEN int socket(int domain, int type, int protocol) { return indium_socket(domain, type, protocol); }
HIDDEN int bind(int fd, sockaddr const *address, socklen_t length) { return indium_bind(fd, address, length); }
HIDDEN int listen(int fd, int backlog) { return indium_listen(fd, backlog); }
HIDDEN int setsockopt(int fd, int level, int name, void const *value, socklen_t length) { return indium_setsockopt(fd, level, name, value, length); }
HIDDEN int close(int fd) { return indium_close(fd); }
#ifdef __APPLE__
HIDDEN int kevent(int kq, struct kevent const *changes, int count, struct kevent *events, int room, struct timespec const *timeout) {
    return indium_kevent(kq, changes, count, events, room, timeout);
}
#endif
HIDDEN int poll(struct pollfd *fds, nfds_t count, int timeout) { return indium_poll(fds, count, timeout); }
HIDDEN int getaddrinfo(char const *host, char const *service, addrinfo const *hints, addrinfo **result) {
    return indium_getaddrinfo(host, service, hints, result);
}

HIDDEN int open(char const *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list list;
        va_start(list, flags);
        mode = static_cast<mode_t>(va_arg(list, int));
        va_end(list);
    }
    // What every program reads: random numbers, the null device.
    if (!std::strncmp(path, "/dev/", 5) && !(flags & O_CREAT)) return SYS(open)(path, flags | O_CLOEXEC);
    return indium_open(path, flags, mode);
}
HIDDEN FILE *fopen(char const *path, char const *mode) { return indium_fopen(path, mode); }
HIDDEN DIR *opendir(char const *path) { return indium_opendir(path); }
HIDDEN int mkdir(char const *path, mode_t mode) { return indium_mkdir(path, mode); }
HIDDEN int rename(char const *from, char const *to) { return indium_rename(from, to); }
HIDDEN int link(char const *from, char const *to) { return indium_link(from, to); }
HIDDEN int unlink(char const *path) { return indium_unlink(path); }
HIDDEN int rmdir(char const *path) { return indium_rmdir(path); }
HIDDEN int access(char const *path, int mode) { return indium_access(path, mode); }

// A thread belongs to the work of the one that starts it.
struct Start {
    void *(*run)(void *);
    void *argument;
    indium_gate_job *owner;
};
HIDDEN int pthread_create(pthread_t *thread, pthread_attr_t const *attributes, void *(*run)(void *), void *argument) {
    if (!job) return SYS(pthread_create)(thread, attributes, run, argument);
    auto *start = new Start{run, argument, job};
    int const error = SYS(pthread_create)(thread, attributes, [](void *given) -> void * {
        Start const start = *static_cast<Start *>(given);
        delete static_cast<Start *>(given);
        job = start.owner;
        return start.run(start.argument);
    }, start);
    if (error) delete start;
    return error;
}

#ifdef __GLIBC__
// The same functions, by the names that glibc's headers give them for large files.
HIDDEN int open64(char const *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list list;
        va_start(list, flags);
        mode = static_cast<mode_t>(va_arg(list, int));
        va_end(list);
    }
    return open(path, flags, mode);
}
HIDDEN FILE *fopen64(char const *path, char const *mode) { return indium_fopen(path, mode); }
#endif

#ifdef __linux__
// Linux's own ways to take a connection and datagrams.
HIDDEN int accept4(int fd, sockaddr *address, socklen_t *length, int flags) {
    int const client = indium_accept(fd, address, length);
    if (client < 0) return client;
    if (flags & SOCK_CLOEXEC) fcntl(client, F_SETFD, FD_CLOEXEC);
    if (flags & SOCK_NONBLOCK) fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK);
    return client;
}
// Several datagrams with one call: each is asked about.
#ifdef __GLIBC__
typedef timespec *Patience;
typedef mmsghdr *Messages;
#else
typedef timespec const *Patience;
typedef mmsghdr const *Messages;
#endif
HIDDEN int recvmmsg(int fd, mmsghdr *messages, unsigned int count, int flags, Patience) {
    unsigned int got = 0;
    // It waits for the first at most (whoever gives a time to wait gets what is there by then).
    for (; got < count; ++got) {
        ssize_t const size = indium_recvmsg(fd, &messages[got].msg_hdr, (flags & ~MSG_WAITFORONE) | (got ? MSG_DONTWAIT : 0));
        if (size < 0) break;
        messages[got].msg_len = static_cast<unsigned int>(size);
    }
    return got || !count ? static_cast<int>(got) : -1;
}
HIDDEN int sendmmsg(int fd, Messages messages, unsigned int count, int flags) {
    unsigned int sent = 0;
    for (; sent < count; ++sent) {
        ssize_t const size = indium_sendmsg(fd, &messages[sent].msg_hdr, flags);
        if (size < 0) break;
        const_cast<mmsghdr *>(messages)[sent].msg_len = static_cast<unsigned int>(size);
    }
    return sent || !count ? static_cast<int>(sent) : -1;
}
#endif

#ifdef __ANDROID__
// Asked of the kernel by number. Rust does that for its locks, for random numbers, and on Android to take a connection.
// (C++ does it to begin a `static` in a function, so there may be none here: not SYS.)
static std::atomic<long (*)(long, ...)> ask_kernel{nullptr};
HIDDEN long syscall(long number, ...) {
    long a[6];
    va_list list;
    va_start(list, number);
    for (long &one : a) one = va_arg(list, long);
    va_end(list);
    switch (number) {
    case SYS_accept4: {
        int const fd = indium_accept(static_cast<int>(a[0]), reinterpret_cast<sockaddr *>(a[1]), reinterpret_cast<socklen_t *>(a[2]));
        if (fd >= 0 && (a[3] & SOCK_NONBLOCK)) fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        if (fd >= 0 && (a[3] & SOCK_CLOEXEC)) fcntl(fd, F_SETFD, FD_CLOEXEC);
        return fd;
    }
    case SYS_futex: case SYS_getrandom: case SYS_gettid: case SYS_rt_sigprocmask: case SYS_copy_file_range: {
        auto real = ask_kernel.load(std::memory_order_relaxed);
        if (!real) ask_kernel.store(real = reinterpret_cast<long (*)(long, ...)>(dlsym(RTLD_DEFAULT, "syscall")), std::memory_order_relaxed);
        return real(number, a[0], a[1], a[2], a[3], a[4], a[5]);
    }
    default:
        errno = ENOSYS;
        return -1;
    }
}
#endif

#ifndef __APPLE__
// An old way to look a name up, which nobody was asked about (libxml2's own HTTP, which nothing uses).
HIDDEN hostent *gethostbyname(char const *) { return nullptr; }
#endif

static int refused() {
    errno = EPERM;
    return -1;
}
// Ways around the above, and other programs.
HIDDEN int symlink(char const *, char const *) { return refused(); }
HIDDEN int openat(int, char const *, int, ...) { return refused(); }
HIDDEN int linkat(int, char const *, int, char const *, int) { return refused(); }
HIDDEN int renameat(int, char const *, int, char const *) { return refused(); }
HIDDEN int unlinkat(int, char const *, int) { return refused(); }
#ifdef __APPLE__
HIDDEN int fclonefileat(int, int, char const *, uint32_t) {
    errno = ENOTSUP; // a copy is made with open() then
    return -1;
}
HIDDEN int clonefile(char const *, char const *, uint32_t) { return fclonefileat(0, 0, nullptr, 0); }
#endif
HIDDEN int mkstemp(char *) { return refused(); }
HIDDEN int mkostemp(char *, int) { return refused(); }
#ifdef __APPLE__
HIDDEN int shm_open(char const *, int, ...) { return refused(); }
#endif
#ifdef __GLIBC__
HIDDEN int openat64(int, char const *, int, ...) { return refused(); }
HIDDEN int mkstemp64(char *) { return refused(); }
HIDDEN int mkostemp64(char *, int) { return refused(); }
#endif
HIDDEN int fork(void) { return refused(); }
HIDDEN int execve(char const *, char *const[], char *const[]) { return refused(); }
HIDDEN int execvp(char const *, char *const[]) { return refused(); }
HIDDEN int posix_spawn(pid_t *, char const *, posix_spawn_file_actions_t const *, posix_spawnattr_t const *, char *const[], char *const[]) { return EPERM; }
HIDDEN int posix_spawnp(pid_t *, char const *, posix_spawn_file_actions_t const *, posix_spawnattr_t const *, char *const[], char *const[]) { return EPERM; }
