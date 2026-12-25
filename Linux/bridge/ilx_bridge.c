// The Linux environment interface (../include/indium_linux.h) on the ish-arm64 fork's kernel.
// Compiled with the fork's own flags and headers, and linked with it into one library.
//
// The kernel is one per process. Its first process (pid 1) runs no guest code: host threads borrow
// it as `current` for filesystem work, and a reaper thread waits on it for the processes that end
// (each container's first process is its child, and orphans come back to it).

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <pthread.h>
#include <resolv.h>
#include <arpa/inet.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "kernel/calls.h"
#include "kernel/errno.h"
#include "kernel/fs.h"
#include "kernel/init.h"
#include "kernel/signal.h"
#include "kernel/task.h"
#include "fs/dev.h"
#include "fs/devices.h"
#include "fs/fd.h"
#include "fs/layerfs.h"
#include "fs/path.h"
#include "fs/real.h"
#include "fs/sock.h"
#include "fs/stat.h"
#include "fs/video.h"
#include "fs/vsock.h"

#include "../include/indium_linux.h"

// From kernel/exit.c, which keeps them to itself.
int do_wait(int idtype, pid_t_ id, struct siginfo_ *info, struct rusage_ *rusage, int options);
#define ILX_WEXITED (1 << 2)
#define ILX_WALL (1 << 30)
#define ILX_P_ALL 0

static pthread_mutex_t bridge_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t reap_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t reap_cond = PTHREAD_COND_INITIALIZER; // a process was started
static int booted;
static struct task *first_task;
static ilx_exit_fn exit_fn;
static void *exit_context;
static ilx_firewall_fn firewall;
static int name_server; // whether the app's name server answers port 53

// A container's network flags, and its first process (0 when none is running).
static struct {
    unsigned net;
    int pid;
} containers[ILX_MAX_CONTAINERS + 1];

// Who asked the name server last from each port: the container in the high byte's place, then the mark.
static uint64_t name_clients[2][65536];

// The socket's own port, bound now when it has none yet: the name server knows the asker by it.
static void note_name_client(int container, uint32_t mark, int tcp, int fd) {
    struct sockaddr_storage local = {0};
    socklen_t length = sizeof(local);
    if (getsockname(fd, (struct sockaddr *) &local, &length) != 0)
        return;
    uint16_t *port = local.ss_family == AF_INET6 ? &((struct sockaddr_in6 *) &local)->sin6_port : &((struct sockaddr_in *) &local)->sin_port;
    if (*port == 0) {
        if (bind(fd, (struct sockaddr *) &local, length) != 0 || getsockname(fd, (struct sockaddr *) &local, &length) != 0)
            return;
    }
    __atomic_store_n(&name_clients[tcp != 0][ntohs(*port)], (uint64_t) container << 32 | mark, __ATOMIC_RELEASE);
}

int ilx_name_client(int tcp, uint16_t port, uint32_t *mark) {
    uint64_t client = __atomic_load_n(&name_clients[tcp != 0][port], __ATOMIC_ACQUIRE);
    if (mark != NULL)
        *mark = (uint32_t) client;
    return (int) (client >> 32);
}

// MARK: Host side

// Runs `body` with the first process as current, one caller at a time.
#define AS_KERNEL(...) do { \
        pthread_mutex_lock(&bridge_lock); \
        struct task *saved_current_ = current; \
        current = first_task; \
        __VA_ARGS__; \
        current = saved_current_; \
        pthread_mutex_unlock(&bridge_lock); \
    } while (0)

static int policy_hook(enum sock_policy_op op, int type, const struct sockaddr *addr, socklen_t len, int host_fd, uint32_t mark) {
    int container = current != NULL ? current->container : 0;
    if (container <= 0 || container > ILX_MAX_CONTAINERS)
        return 0;
    unsigned net = __atomic_load_n(&containers[container].net, __ATOMIC_RELAXED);
    unsigned port = 0;
    int loopback = 0;
    if (addr->sa_family == AF_INET && len >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *in = (const void *) addr;
        port = ntohs(in->sin_port);
        loopback = (ntohl(in->sin_addr.s_addr) >> 24) == 127;
    } else if (addr->sa_family == AF_INET6 && len >= sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *in6 = (const void *) addr;
        port = ntohs(in6->sin6_port);
        loopback = IN6_IS_ADDR_LOOPBACK(&in6->sin6_addr) ||
            (IN6_IS_ADDR_V4MAPPED(&in6->sin6_addr) && in6->sin6_addr.s6_addr[12] == 127);
    } else {
        return _EPERM;
    }
    ilx_firewall_fn allows = __atomic_load_n(&firewall, __ATOMIC_ACQUIRE);
    int asker = loopback ? -container : container;
    int protocol = type == SOCK_STREAM_ ? 6 : 17;
    switch (op) {
    case SOCK_POLICY_BIND:
        // A port the system picks (an outgoing socket) or loopback: always.
        if (port == 0 || loopback)
            return 0;
        return (net & ILX_NET_LISTEN) ? 0 : _EPERM;
    case SOCK_POLICY_ACCEPT:
    case SOCK_POLICY_RECEIVE:
        return allows == NULL || allows(asker, mark, 0, protocol, addr, host_fd) ? 0 : _EPERM;
    case SOCK_POLICY_CONNECT:
    case SOCK_POLICY_SEND:
        break;
    }
    // The app's name server answers port 53 (and checks the names): those packets never leave.
    int answered_here = port == 53 && !loopback && __atomic_load_n(&name_server, __ATOMIC_RELAXED);
    if (answered_here)
        note_name_client(container, mark, type == SOCK_STREAM_, host_fd);
    else if (allows != NULL && !allows(asker, mark, 1, protocol, addr, host_fd))
        return _EPERM;
    if (loopback)
        return 0;
    if (type == SOCK_STREAM_ && !(net & ILX_NET_TCP))
        return _EPERM;
    if (type == SOCK_DGRAM_ && !(net & ILX_NET_UDP))
        return _EPERM;
    if (type != SOCK_STREAM_ && type != SOCK_DGRAM_)
        return _EPERM;
    return (net & ILX_NET_ANY_HOST) ? 0 : _EPERM;
}

static unsigned starts; // by reap_lock

static void *reaper(void *unused) {
    (void) unused;
    unsigned seen = 0;
    current = first_task;
    for (;;) {
        struct siginfo_ info = {};
        int err = do_wait(ILX_P_ALL, 0, &info, NULL, ILX_WEXITED | ILX_WALL);
        if (err == _ECHILD) {
            // No children: wait for the next start.
            pthread_mutex_lock(&reap_lock);
            while (starts == seen)
                pthread_cond_wait(&reap_cond, &reap_lock);
            seen = starts;
            pthread_mutex_unlock(&reap_lock);
            continue;
        }
        if (err < 0 || info.child.pid == 0)
            continue;
        int container = 0;
        pthread_mutex_lock(&reap_lock);
        for (int c = 1; c <= ILX_MAX_CONTAINERS; c++) {
            if (containers[c].pid == info.child.pid) {
                containers[c].pid = 0;
                container = c;
            }
        }
        pthread_mutex_unlock(&reap_lock);
        if (container != 0 && exit_fn != NULL)
            exit_fn(exit_context, container, info.child.pid, info.child.status);
    }
    return NULL;
}

// What is written to small files stays in memory while they are open (fs/layerfs.h); this is how long at most.
#define SAVE_SECONDS 5

static void *saver(void *unused) {
    (void) unused;
    for (;;) {
        bool any = false;
        pthread_mutex_lock(&reap_lock);
        for (int c = 1; c <= ILX_MAX_CONTAINERS; c++)
            any |= containers[c].pid != 0;
        if (!any)
            pthread_cond_wait(&reap_cond, &reap_lock);
        pthread_mutex_unlock(&reap_lock);
        sleep(SAVE_SECONDS);
        ilx_sync();
    }
    return NULL;
}

int ilx_boot(const char *tmp_dir, ilx_exit_fn on_exit, void *context) {
    pthread_mutex_lock(&bridge_lock);
    if (booted) {
        pthread_mutex_unlock(&bridge_lock);
        return 0;
    }
    // Only the places containers are mounted at: in memory.
    int err = do_mount(&layerfs, "", "", "", 0);
    if (err < 0)
        goto out;
    struct task *saved = current;
    err = become_first_process();
    if (err < 0)
        goto out;
    first_task = current;
    first_task->thread = pthread_self();
    current = saved;

    if (tmp_dir != NULL) {
        char sockets[PATH_MAX];
        snprintf(sockets, sizeof(sockets), "%s/ilxsock", tmp_dir);
        sock_tmp_prefix = strdup(sockets);
    }
    exit_fn = on_exit;
    exit_context = context;
    __atomic_store_n(&sock_policy_hook, policy_hook, __ATOMIC_RELEASE);
    pthread_t thread;
    pthread_create(&thread, NULL, reaper, NULL);
    pthread_detach(thread);
    pthread_create(&thread, NULL, saver, NULL);
    pthread_detach(thread);
    booted = 1;
    err = 0;
out:
    pthread_mutex_unlock(&bridge_lock);
    return err;
}

void ilx_set_firewall(ilx_firewall_fn check) {
    __atomic_store_n(&firewall, check, __ATOMIC_RELEASE);
}

void ilx_set_name_server(uint16_t udp4, uint16_t udp6, uint16_t tcp4, uint16_t tcp6) {
    struct sock_dns_relay relay = {.udp4 = udp4, .udp6 = udp6, .tcp4 = tcp4, .tcp6 = tcp6};
    sock_set_dns_relay(relay);
    __atomic_store_n(&name_server, udp4 != 0, __ATOMIC_RELEASE);
}

// MARK: Files

// Runs `body` as AS_KERNEL does, with a container's root as the root: its links lead nowhere else. `err` is set when there is
// no such root.
#define IN_ROOT(root, err, ...) AS_KERNEL({ \
        struct fd *old_root_ = NULL; \
        struct fd *folder_ = generic_open(root, O_RDONLY_ | O_DIRECTORY_, 0); \
        if (IS_ERR(folder_)) { \
            err = PTR_ERR(folder_); \
        } else { \
            old_root_ = change_root(folder_, true); \
            __VA_ARGS__; \
            fd_close(change_root(old_root_, false)); \
        } \
    })

static struct fd *change_root(struct fd *root, bool chrooted) {
    struct fs_info *fs = current->fs;
    lock(&fs->lock);
    struct fd *old = fs->root;
    fs->root = root;
    fs->chrooted = chrooted;
    unlock(&fs->lock);
    return old;
}

static int make_folders(const char *path) {
    char buf[MAX_PATH];
    if (snprintf(buf, sizeof(buf), "%s", path) >= (int) sizeof(buf))
        return _ENAMETOOLONG;
    struct statbuf st;
    for (char *p = buf + 1; ; p++) {
        if (*p != '/' && *p != '\0')
            continue;
        char c = *p;
        *p = '\0';
        if (generic_statat(AT_PWD, buf, &st, true) < 0) {
            int err = generic_mkdirat(AT_PWD, buf, 0755);
            if (err < 0)
                return err;
        } else if (!S_ISDIR(st.mode)) {
            return _ENOTDIR;
        }
        *p = c;
        if (c == '\0')
            return 0;
    }
}

static int write_file(const char *path, const char *text) {
    generic_unlinkat(AT_PWD, path);
    struct fd *fd = generic_open(path, O_WRONLY_ | O_CREAT_ | O_TRUNC_, 0644);
    if (IS_ERR(fd))
        return PTR_ERR(fd);
    ssize_t n = fd->ops->write(fd, text, strlen(text));
    int err = fd_close(fd);
    return n < 0 ? (int) n : err;
}

// Hold mounts_lock.
static struct mount *mount_at(const char *point) {
    struct mount *mount;
    list_for_each_entry(&mounts, mount, mounts) {
        if (strcmp(mount->point, point) == 0)
            return mount;
    }
    return NULL;
}

// - info: what /proc/mounts says besides "rw".
static int mount_on(const struct fs_ops *fs, const char *source, const char *point, const char *with, const char *info, int flags) {
    lock(&mounts_lock);
    int err = mount_at(point) != NULL ? _EBUSY : do_mount(fs, source, point, with, flags);
    if (err == 0) {
        struct mount *mount = mount_at(point);
        free((void *) mount->info);
        mount->info = strdup(info);
    }
    unlock(&mounts_lock);
    return err;
}

// Unmounts everything at `dir` and under it, deepest first (the list is longest point first).
static int unmount_under(const char *dir) {
    size_t len = strlen(dir);
    int err = 0;
    lock(&mounts_lock);
    for (;;) {
        struct mount *found = NULL, *mount;
        list_for_each_entry(&mounts, mount, mounts) {
            if (strncmp(mount->point, dir, len) == 0 && (mount->point[len] == '/' || mount->point[len] == '\0')) {
                found = mount;
                break;
            }
        }
        if (found == NULL || (err = mount_remove(found)) < 0)
            break;
    }
    unlock(&mounts_lock);
    return err;
}

void ilx_sync(void) {
    if (!booted)
        return;
    // One that is being unmounted is not waited for: it is saved by that.
    struct mount *busy[256];
    size_t count = 0;
    lock(&mounts_lock);
    struct mount *mount;
    list_for_each_entry(&mounts, mount, mounts) {
        if (mount->fs == &layerfs && mount->source[0] != '\0' && count < sizeof(busy) / sizeof(busy[0])) {
            mount->refcount++;
            busy[count++] = mount;
        }
    }
    unlock(&mounts_lock);
    for (size_t i = 0; i < count; i++) {
        layerfs_sync(busy[i]);
        mount_release(busy[i]);
    }
}

// MARK: What a folder can do

// Under /sys/fs/indium/<device>/ of a container: what programs ask of the file system a path is on.
static int describe(const char *root, uint64_t dev, const char *mode, const struct ilx_folder *folder) {
    char point[MAX_PATH], place[64], text[64];
    snprintf(point, sizeof(point), "%s/sys", root);
    lock(&mounts_lock);
    struct mount *sys = mount_at(point);
    if (sys != NULL)
        sys->refcount++;
    unlock(&mounts_lock);
    if (sys == NULL)
        return _ENOENT;
    int err = 0;
#define TELL(name, ...) do { \
        snprintf(text, sizeof(text), __VA_ARGS__); \
        strlcat(text, "\n", sizeof(text)); \
        snprintf(place, sizeof(place), "/fs/indium/%d:%d/" name, dev_major((dev_t_) dev), dev_minor((dev_t_) dev)); \
        if (err == 0) \
            err = layerfs_put(sys, place, text, strlen(text), 0444); \
    } while (0)
    TELL("mode", "%s", mode);
    TELL("type", "%s", folder->type);
    TELL("case_sensitive", "%d", folder->case_sensitive);
    TELL("normalized", "%d", folder->normalized);
    TELL("names", "%s", folder->any_bytes ? "bytes" : "utf8");
    TELL("forbidden", "%s", folder->forbidden);
    TELL("reserved", "%d", folder->reserved);
    TELL("max_name", "%d", folder->max_name);
    TELL("max_file", "%llu", (unsigned long long) folder->max_file);
    TELL("sparse", "%d", folder->sparse);
    TELL("permissions", "%d", folder->permissions);
#undef TELL
    mount_release(sys);
    return err;
}

// ==== The app's folders in a container ====

// Both sides see the same names there, so one the host's file system would not take, or would change, is refused. And the app
// follows paths there, too: a link could lead it out of the folder, a pipe or a device would keep it waiting.

struct rules {
    char forbidden[40];
    bool reserved;
    int max_name;
    bool read_only;
    // The host took it back: nothing can be reached here any more. (It stays while a file in it is open.)
    bool gone;
};

static bool is_gone(struct mount *mount) { return __atomic_load_n(&((const struct rules *) mount->data)->gone, __ATOMIC_ACQUIRE); }

// The app's `FolderAbilities.check`, with an errno.
static int refuse(struct mount *mount, const char *path) {
    const struct rules *rules = mount->data;
    if (is_gone(mount))
        return _ENXIO;
    if (rules->read_only)
        return _EROFS;
    const char *name = strrchr(path, '/');
    name = name != NULL ? name + 1 : path;
    int units = 0;
    size_t length = strlen(name);
    for (size_t i = 0; i < length; ) {
        unsigned char c = (unsigned char) name[i];
        if (c < 0x80) {
            if (strchr(rules->forbidden, c) != NULL || (rules->reserved && c < 0x20))
                return _EINVAL;
            i++;
            units++;
            continue;
        }
        unsigned more = c >= 0xf0 ? 3 : c >= 0xe0 ? 2 : 1;
        if (c < 0xc2 || c > 0xf4)
            return _EILSEQ;
        uint32_t value = c & (0x3f >> more);
        for (unsigned k = 1; k <= more; k++) {
            unsigned char next = (unsigned char) name[i + k];
            if ((next & 0xc0) != 0x80)
                return _EILSEQ;
            value = value << 6 | (next & 0x3f);
        }
        if (value < (more == 3 ? 0x10000u : more == 2 ? 0x800u : 0x80u) || value > 0x10ffff || (value >= 0xd800 && value < 0xe000))
            return _EILSEQ;
        i += more + 1;
        units += more == 3 ? 2 : 1;
    }
    if (units > rules->max_name)
        return _ENAMETOOLONG;
    if (rules->reserved && length > 0) {
        if (name[length - 1] == '.' || name[length - 1] == ' ')
            return _EINVAL;
        size_t stem = strcspn(name, ".");
        static const char *const devices[] = {"CON", "PRN", "AUX", "NUL"};
        for (int i = 0; i < 4; i++) {
            if (stem == 3 && strncasecmp(name, devices[i], 3) == 0)
                return _EINVAL;
        }
        if (stem == 4 && name[3] >= '1' && name[3] <= '9' && (strncasecmp(name, "COM", 3) == 0 || strncasecmp(name, "LPT", 3) == 0))
            return _EINVAL;
    }
    return 0;
}

static int read_only(struct mount *mount) { return is_gone(mount) ? _ENXIO : ((const struct rules *) mount->data)->read_only ? _EROFS : 0; }

static struct fd *folder_open(struct mount *mount, const char *path, int flags, int mode) {
    if (is_gone(mount))
        return ERR_PTR(_ENXIO);
    if ((flags & O_ACCMODE_) != 0 || flags & O_TRUNC_) {
        int no = read_only(mount);
        if (no < 0)
            return ERR_PTR(no);
    }
    int err = flags & O_CREAT_ && path[0] != '\0' ? refuse(mount, path) : 0;
    // One that is there may be opened, whatever its name.
    struct statbuf st;
    if (err < 0 && realfs.stat(mount, path, &st) < 0)
        return ERR_PTR(err);
    return realfs.open(mount, path, err < 0 ? flags & ~O_CREAT_ : flags, mode);
}
static int folder_mkdir(struct mount *mount, const char *path, mode_t_ mode) {
    int err = refuse(mount, path);
    return err < 0 ? err : realfs.mkdir(mount, path, mode);
}
static int folder_rename(struct mount *mount, const char *src, const char *dst) {
    int err = refuse(mount, dst);
    return err < 0 ? err : realfs.rename(mount, src, dst);
}
static int folder_mknod(struct mount *mount, const char *path, mode_t_ mode, dev_t_ dev) {
    int err = (mode & S_IFMT) != 0 && !S_ISREG(mode) ? _EPERM : refuse(mount, path);
    return err < 0 ? err : realfs.mknod(mount, path, mode, dev);
}
static int folder_unlink(struct mount *mount, const char *path) {
    int err = read_only(mount);
    return err < 0 ? err : realfs.unlink(mount, path);
}
static int folder_rmdir(struct mount *mount, const char *path) {
    int err = read_only(mount);
    return err < 0 ? err : realfs.rmdir(mount, path);
}
static int folder_setattr(struct mount *mount, const char *path, struct attr attr) {
    int err = read_only(mount);
    return err < 0 ? err : realfs.setattr(mount, path, attr);
}
static int folder_fsetattr(struct fd *fd, struct attr attr) {
    int err = read_only(fd->mount);
    return err < 0 ? err : realfs.fsetattr(fd, attr);
}
static int folder_utime(struct mount *mount, const char *path, struct timespec atime, struct timespec mtime) {
    int err = read_only(mount);
    return err < 0 ? err : realfs.utime(mount, path, atime, mtime);
}
static int folder_stat(struct mount *mount, const char *path, struct statbuf *stat) {
    return is_gone(mount) ? _ENXIO : realfs.stat(mount, path, stat);
}
static ssize_t folder_readlink(struct mount *mount, const char *path, char *buf, size_t size) {
    return is_gone(mount) ? _ENXIO : realfs.readlink(mount, path, buf, size);
}
static int folder_umount(struct mount *mount) {
    free(mount->data);
    close(mount->root_fd);
    return 0;
}

// `realfs` with these, and without links.
static const struct fs_ops *app_folder(void) {
    static struct fs_ops ops;
    if (ops.name == NULL) {
        ops = realfs;
        ops.open = folder_open;
        ops.mkdir = folder_mkdir;
        ops.rename = folder_rename;
        ops.mknod = folder_mknod;
        ops.unlink = folder_unlink;
        ops.rmdir = folder_rmdir;
        ops.setattr = folder_setattr;
        ops.fsetattr = folder_fsetattr;
        ops.utime = folder_utime;
        ops.stat = folder_stat;
        ops.readlink = folder_readlink;
        ops.umount = folder_umount;
        ops.symlink = NULL;
        ops.link = NULL;
        ops.name = "shared";
    }
    return &ops;
}

// The same, mounted by a container.
static const struct fs_ops *handle_folder(void) {
    static struct fs_ops ops;
    if (ops.name == NULL) {
        ops = *app_folder();
        ops.name = "indium";
    }
    return &ops;
}

static struct rules *rules_of(const struct ilx_folder *folder) {
    struct rules *rules = calloc(1, sizeof(struct rules));
    if (rules == NULL)
        return NULL;
    snprintf(rules->forbidden, sizeof(rules->forbidden), "%s", folder->forbidden);
    rules->reserved = folder->reserved;
    rules->max_name = folder->max_name;
    rules->read_only = folder->read_only;
    return rules;
}

// Makes a folder of the container's and says where it really is.
static int real_folder(const char *path, char *point) {
    int err = make_folders(path);
    return err < 0 ? err : path_normalize(AT_PWD, path, point, N_SYMLINK_FOLLOW);
}

int ilx_mount(const char *root, const char *path, const char *host_dir, const struct ilx_folder *folder) {
    if (!booted)
        return _ENODEV;
    struct stat host;
    if (stat(host_dir, &host) < 0)
        return errno_map();
    struct rules *rules = rules_of(folder);
    if (rules == NULL)
        return _ENOMEM;
    int err;
    char point[MAX_PATH];
    IN_ROOT(root, err, err = real_folder(path, point));
    if (err == 0) {
        AS_KERNEL({
            err = mount_on(app_folder(), host_dir, point, "", "direct", folder->read_only ? MS_READONLY_ : 0);
            if (err == 0) {
                lock(&mounts_lock);
                mount_at(point)->data = rules;
                unlock(&mounts_lock);
                rules = NULL;
                err = describe(root, dev_fake_from_real(host.st_dev), "direct", folder);
            }
        });
    }
    free(rules);
    return err;
}

// ---- What a container mounts itself ----

static ilx_handle_fn find_handle;
// From asking the app until it is mounted: what it takes back meanwhile is unmounted after that.
static pthread_mutex_t handles_lock = PTHREAD_MUTEX_INITIALIZER;

struct found_handle {
    const char *point;
    const char *id;
    int flags;
    int err;
};

// The app has it: mounted while what it says is there.
static void mount_found(void *answer, const char *host_dir, const struct ilx_folder *folder) {
    struct found_handle *found = answer;
    struct stat host;
    if (stat(host_dir, &host) < 0) {
        found->err = _ENXIO;
        return;
    }
    // As Linux says it of a disk that is locked: `mount` tries again with "ro".
    if (folder->read_only && !(found->flags & MS_READONLY_)) {
        found->err = _EROFS;
        return;
    }
    struct rules *rules = rules_of(folder);
    if (rules == NULL) {
        found->err = _ENOMEM;
        return;
    }
    rules->read_only |= (found->flags & MS_READONLY_) != 0;
    lock(&mounts_lock);
    int err = mount_at(found->point) != NULL ? _EBUSY : do_mount(handle_folder(), host_dir, found->point, "direct", found->flags);
    if (err == 0) {
        struct mount *mount = mount_at(found->point);
        mount->data = rules;
        mount->container = current->container;
        mount->shown = strdup(found->id);
        rules = NULL;
    }
    unlock(&mounts_lock);
    free(rules);
    found->err = err;
    if (err < 0)
        return;
    char root[MAX_PATH];
    lock(&current->fs->lock);
    err = generic_getpath(current->fs->root, root);
    unlock(&current->fs->lock);
    // Without it a program only knows less of the disk.
    if (err >= 0)
        AS_KERNEL(describe(root, dev_fake_from_real(host.st_dev), "direct", folder));
}

static int mount_handle(const char *source, const char *point, int flags) {
    struct found_handle found = {.point = point, .id = source, .flags = flags, .err = _ENOENT};
    ilx_handle_fn find = find_handle;
    if (find == NULL)
        return _ENODEV;
    pthread_mutex_lock(&handles_lock);
    int err = find(current->container, source, &found, mount_found);
    pthread_mutex_unlock(&handles_lock);
    return err < 0 ? err : found.err;
}

void ilx_set_handles(ilx_handle_fn find) {
    find_handle = find;
    mount_handle_hook = mount_handle;
}

void ilx_unmount_handle(int container, const char *id) {
    if (!booted)
        return;
    pthread_mutex_lock(&handles_lock);
    lock(&mounts_lock);
    struct mount *mount, *next;
    list_for_each_entry_safe(&mounts, mount, next, mounts) {
        if (mount->fs != handle_folder() || mount->container != container || mount->shown == NULL || strcmp(mount->shown, id) != 0)
            continue;
        __atomic_store_n(&((struct rules *) mount->data)->gone, true, __ATOMIC_RELEASE);
        mount_remove(mount);
    }
    unlock(&mounts_lock);
    pthread_mutex_unlock(&handles_lock);
}

int ilx_mount_moved(const char *root, const char *path, const char *host_dir) {
    if (!booted)
        return _ENODEV;
    // As realfs_mount names it: the path that descriptors in it are found under.
    char *source = realpath(host_dir, NULL);
    if (source == NULL)
        return errno_map();
    int err;
    char point[MAX_PATH];
    IN_ROOT(root, err, err = path_normalize(AT_PWD, path, point, N_SYMLINK_FOLLOW));
    if (err == 0) {
        lock(&mounts_lock);
        struct mount *mount = mount_at(point);
        if (mount != NULL && mount->fs == app_folder()) {
            // The old name is left: a path may be made from it right now.
            mount->source = source;
            source = NULL;
        } else {
            err = _ENOENT;
        }
        unlock(&mounts_lock);
    }
    free(source);
    return err;
}

int ilx_umount(const char *root, const char *path) {
    if (!booted)
        return _ENODEV;
    int err;
    char point[MAX_PATH];
    IN_ROOT(root, err, err = path_normalize(AT_PWD, path, point, N_SYMLINK_FOLLOW));
    if (err == 0 && strcmp(point, root) == 0)
        err = _EINVAL;
    if (err == 0)
        AS_KERNEL({
            err = unmount_under(point);
            if (err == 0)
                generic_rmdirat(AT_PWD, point);
        });
    return err;
}

// MARK: Roots

static void host_resolv_conf(char *out, size_t size) {
    size_t n = 0;
    out[0] = '\0';
    struct __res_state res;
    memset(&res, 0, sizeof(res));
    if (res_ninit(&res) != 0)
        return;
    union res_sockaddr_union servers[8];
    int found = res_getservers(&res, servers, 8);
    for (int i = 0; i < found && n + 64 < size; i++) {
        char address[NI_MAXHOST];
        if (servers[i].sin.sin_len == 0)
            continue;
        if (getnameinfo((struct sockaddr *) &servers[i].sin, servers[i].sin.sin_len,
                        address, sizeof(address), NULL, 0, NI_NUMERICHOST) != 0)
            continue;
        // A scoped IPv6 address ("fe80::1%en0") means nothing in the guest.
        if (strchr(address, '%') != NULL)
            continue;
        n += snprintf(out + n, size - n, "nameserver %s\n", address);
    }
    res_ndestroy(&res);
}

// What every root has, whatever its image: the devices, /tmp, the name servers.
static int furnish(void) {
    static const struct { const char *path; int major, minor; } nodes[] = {
        {"/dev/null", MEM_MAJOR, DEV_NULL_MINOR}, {"/dev/zero", MEM_MAJOR, DEV_ZERO_MINOR}, {"/dev/full", MEM_MAJOR, DEV_FULL_MINOR},
        {"/dev/random", MEM_MAJOR, DEV_RANDOM_MINOR}, {"/dev/urandom", MEM_MAJOR, DEV_URANDOM_MINOR}, {"/dev/vsock", MISC_MAJOR, DEV_VSOCK_MINOR},
    };
    static const struct { const char *path, *target; } links[] = {
        {"/dev/fd", "/proc/self/fd"}, {"/dev/stdin", "/proc/self/fd/0"}, {"/dev/stdout", "/proc/self/fd/1"}, {"/dev/stderr", "/proc/self/fd/2"},
    };
    char resolv[1024];
    host_resolv_conf(resolv, sizeof(resolv));
    // Without one, resolvers ask 127.0.0.1, which is the container's own. An address for documentation.
    if (resolv[0] == '\0' && __atomic_load_n(&name_server, __ATOMIC_ACQUIRE))
        strcpy(resolv, "nameserver 192.0.2.53\n");
    int err = make_folders("/dev/shm");
    for (size_t i = 0; err == 0 && i < sizeof(nodes) / sizeof(nodes[0]); i++) {
        err = generic_mknodat(AT_PWD, nodes[i].path, S_IFCHR | 0666, dev_make(nodes[i].major, nodes[i].minor));
        if (err == _EEXIST)
            err = 0;
    }
    for (size_t i = 0; i < sizeof(links) / sizeof(links[0]); i++)
        generic_symlinkat(links[i].target, AT_PWD, links[i].path);
    if (err == 0 && (err = make_folders("/tmp")) == 0) {
        generic_setattrat(AT_PWD, "/tmp", make_attr(mode, 01777), true);
        generic_setattrat(AT_PWD, "/dev/shm", make_attr(mode, 01777), true);
    }
    if (err == 0 && resolv[0] != '\0' && (err = make_folders("/etc")) == 0)
        err = write_file("/etc/resolv.conf", resolv);
    return err;
}

// MARK: Video

static bool has_video;

static bool video_allowed(int container) {
    return container > 0 && container <= ILX_MAX_CONTAINERS && __atomic_load_n(&containers[container].net, __ATOMIC_RELAXED) & ILX_VIDEO;
}

void ilx_set_video(const struct ilx_video *video) {
    _Static_assert(sizeof(struct ilx_video) == sizeof(struct video_host), "the same functions");
    video_set_host((const struct video_host *) video, video_allowed);
    has_video = video != NULL;
}

// The devices are there for those who may have them only. In the root of the container that starts.
static void furnish_video(bool on) {
    static const char *const paths[] = {"/dev/video0", "/dev/video1"};
    for (int i = 0; i < 2; i++) {
        generic_unlinkat(AT_PWD, paths[i]);
        if (on)
            generic_mknodat(AT_PWD, paths[i], S_IFCHR | 0666, dev_make(VIDEO_MAJOR, i));
    }
}

int ilx_root_open(const char *root, const char *store, const char *const *images) {
    if (!booted)
        return _ENODEV;
    char list[PATH_MAX * LAYERFS_IMAGES] = "", proc[MAX_PATH], sys[MAX_PATH];
    for (; images != NULL && *images != NULL; images++) {
        if (list[0] != '\0')
            strlcat(list, "\n", sizeof(list));
        if (strlcat(list, *images, sizeof(list)) >= sizeof(list))
            return _ENAMETOOLONG;
    }
    snprintf(proc, sizeof(proc), "%s/proc", root);
    snprintf(sys, sizeof(sys), "%s/sys", root);
    int err;
    struct statbuf st;
    AS_KERNEL({
        // Left by one that could not be closed.
        err = unmount_under(root);
        if (err == 0)
            err = make_folders(root);
        if (err == 0)
            err = mount_on(&layerfs, store, root, list, "escape", 0);
    });
    if (err == 0) {
        IN_ROOT(root, err, {
            err = generic_statat(AT_PWD, "/", &st, true);
            if (err == 0)
                err = make_folders("/proc");
            if (err == 0)
                err = make_folders("/sys");
            if (err == 0)
                err = furnish();
        });
    }
    if (err == 0) {
        AS_KERNEL({
            static const struct ilx_folder own = {
                .type = "indium", .case_sensitive = 1, .any_bytes = 1, .forbidden = "", .max_name = 255, .sparse = 1, .permissions = 1,
            };
            err = mount_on(&procfs, "proc", proc, "", "", 0);
            if (err == 0)
                err = mount_on(&layerfs, "", sys, "", "", MS_READONLY_);
            if (err == 0)
                err = describe(root, st.dev, "escape", &own);
        });
    }
    if (err < 0)
        AS_KERNEL(unmount_under(root));
    return err;
}

int ilx_root_close(const char *root) {
    if (!booted)
        return _ENODEV;
    int err;
    AS_KERNEL({
        err = unmount_under(root);
        if (err == 0)
            generic_rmdirat(AT_PWD, root);
    });
    if (err < 0)
        ilx_sync();
    return err;
}

// MARK: Volumes

static int copy_tree(const char *from, const char *to, int depth) {
    struct statbuf st;
    int err = generic_statat(AT_PWD, from, &st, false);
    if (err < 0 || depth > 64)
        return err < 0 ? err : _ELOOP;
    if (S_ISLNK(st.mode)) {
        char target[MAX_PATH];
        ssize_t n = generic_readlinkat(AT_PWD, from, target, sizeof(target) - 1);
        if (n < 0)
            return (int) n;
        target[n] = '\0';
        err = generic_symlinkat(target, AT_PWD, to);
    } else if (S_ISDIR(st.mode)) {
        if (depth > 0)
            err = generic_mkdirat(AT_PWD, to, 0700);
        struct fd *dir = generic_open(from, O_RDONLY_ | O_DIRECTORY_, 0);
        if (IS_ERR(dir))
            return PTR_ERR(dir);
        struct dir_entry entry;
        while (err == 0 && dir->ops->readdir(dir, &entry) > 0) {
            char *paths = malloc(MAX_PATH * 2);
            if (paths == NULL) {
                err = _ENOMEM;
            } else if (strcmp(entry.name, ".") != 0 && strcmp(entry.name, "..") != 0) {
                if (snprintf(paths, MAX_PATH, "%s/%s", from, entry.name) >= MAX_PATH || snprintf(paths + MAX_PATH, MAX_PATH, "%s/%s", to, entry.name) >= MAX_PATH)
                    err = _ENAMETOOLONG;
                else
                    err = copy_tree(paths, paths + MAX_PATH, depth + 1);
            }
            free(paths);
        }
        fd_close(dir);
    } else if (S_ISREG(st.mode)) {
        struct fd *in = generic_open(from, O_RDONLY_, 0);
        if (IS_ERR(in))
            return PTR_ERR(in);
        struct fd *out = generic_open(to, O_WRONLY_ | O_CREAT_ | O_EXCL_, 0600);
        char *part = malloc(1 << 17);
        ssize_t n = IS_ERR(out) ? PTR_ERR(out) : part == NULL ? _ENOMEM : 0;
        while (n >= 0 && (n = in->ops->read(in, part, 1 << 17)) > 0) {
            ssize_t written = out->ops->write(out, part, (size_t) n);
            n = written < 0 ? written : written < n ? _EIO : n;
        }
        free(part);
        fd_close(in);
        if (!IS_ERR(out)) {
            int closed = fd_close(out);
            err = n < 0 ? (int) n : closed;
        } else {
            err = (int) n;
        }
    } else {
        return 0; // sockets and pipes are nothing without who made them
    }
    if (err < 0)
        return err;
    generic_setattrat(AT_PWD, to, make_attr(uid, st.uid), false);
    generic_setattrat(AT_PWD, to, make_attr(gid, st.gid), false);
    if (!S_ISLNK(st.mode))
        generic_setattrat(AT_PWD, to, make_attr(mode, st.mode & 07777), false);
    struct timespec time = {.tv_sec = st.mtime, .tv_nsec = st.mtime_nsec};
    generic_utime(AT_PWD, to, time, time, false);
    return 0;
}

int ilx_volume_fill(const char *root, const char *path, const char *store) {
    if (!booted)
        return _ENODEV;
    int err;
    char point[MAX_PATH];
    IN_ROOT(root, err, err = real_folder(path, point));
    if (err == 0)
        AS_KERNEL({
            err = make_folders("/volume");
            if (err == 0)
                err = mount_on(&layerfs, store, "/volume", "", "", 0);
            if (err == 0) {
                err = copy_tree(point, "/volume", 0);
                int closed = unmount_under("/volume");
                if (err == 0)
                    err = closed;
            }
        });
    return err;
}

int ilx_volume_open(const char *root, const char *path, const char *store) {
    if (!booted)
        return _ENODEV;
    int err;
    char point[MAX_PATH];
    IN_ROOT(root, err, err = real_folder(path, point));
    if (err == 0)
        AS_KERNEL(err = strcmp(point, root) == 0 ? _EINVAL : mount_on(&layerfs, store, point, "", "escape", 0));
    return err;
}

int ilx_store_list(const char *store, bool (*each)(void *context, const char *path), void *context) { return layerfs_list(store, each, context); }

// MARK: Containers

static size_t pack(const char *const *strings, char *out, size_t size, size_t *count) {
    size_t n = 0;
    *count = 0;
    for (; strings != NULL && *strings != NULL; strings++) {
        size_t len = strlen(*strings) + 1;
        if (n + len + 1 > size)
            return 0;
        memcpy(out + n, *strings, len);
        n += len;
        (*count)++;
    }
    out[n++] = '\0';
    return n;
}

static struct fd *host_fd(int fd) {
    struct fd *guest = adhoc_fd_create(&realfs_fdops);
    if (guest != NULL)
        guest->real_fd = fd;
    return guest;
}

static void *give_up(void *task) {
    current = task;
    current->thread = pthread_self();
    do_exit(127 << 8);
}

int ilx_start(int container, unsigned flags, const char *root, const char *workdir,
              const char *const *argv, const char *const *envp, int stdout_fd, int stderr_fd) {
    if (!booted)
        return _ENODEV;
    if (container <= 0 || container > ILX_MAX_CONTAINERS || argv == NULL || argv[0] == NULL)
        return _EINVAL;
    static char argv_buf[ARGV_MAX], envp_buf[ARGV_MAX];
    int result;
    IN_ROOT(root, result, {
        size_t argc, envc;
        struct statbuf st;
        struct fd *pwd = NULL;
        result = 0;
        if (pack(argv, argv_buf, sizeof(argv_buf), &argc) == 0 || pack(envp, envp_buf, sizeof(envp_buf), &envc) == 0)
            result = _E2BIG;
        else if ((result = generic_statat(AT_PWD, argv[0], &st, true)) == 0 && S_ISDIR(st.mode))
            result = _EACCES;
        if (result == 0) {
            pwd = generic_open(workdir != NULL ? workdir : "/", O_RDONLY_ | O_DIRECTORY_, 0);
            if (IS_ERR(pwd))
                pwd = fd_retain(folder_);
            __atomic_store_n(&containers[container].net, flags, __ATOMIC_RELAXED);
            furnish_video(has_video && flags & ILX_VIDEO);
            result = become_new_init_child();
        }
        if (result == 0) {
            struct task *task = current;
            task->container = container;
            // As anywhere on Linux. It is also what glibc gives each thread, and all of that counts as memory in use.
            task->group->limits[RLIMIT_STACK_].cur = 8 << 20;
            lock(&task->fs->lock);
            fd_close(task->fs->root);
            fd_close(task->fs->pwd);
            task->fs->root = fd_retain(folder_);
            task->fs->pwd = pwd;
            task->fs->chrooted = true;
            unlock(&task->fs->lock);
            pwd = NULL;
            task->files->files[0] = host_fd(open("/dev/null", O_RDONLY | O_CLOEXEC));
            task->files->files[1] = host_fd(dup(stdout_fd));
            task->files->files[2] = host_fd(dup(stderr_fd));
            // The path is resolved in the new root.
            result = do_execve(argv[0], argc, argv_buf, envp_buf);
            if (result == 0) {
                pthread_mutex_lock(&reap_lock);
                containers[container].pid = task->pid;
                pthread_mutex_unlock(&reap_lock);
                result = task->pid;
                (void) !task_start(task);
            } else {
                // It never ran. Whatever it holds goes the way of all that ended.
                pthread_t thread;
                pthread_create(&thread, NULL, give_up, task);
                pthread_detach(thread);
            }
            pthread_mutex_lock(&reap_lock);
            starts++;
            pthread_cond_broadcast(&reap_cond);
            pthread_mutex_unlock(&reap_lock);
        }
        if (pwd != NULL)
            fd_close(pwd);
        current = first_task;
    });
    return result;
}

int ilx_connect(int container, uint32_t port) { return booted ? vsock_connect(container, port) : _ENODEV; }

int ilx_signal(int container, int sig) {
    if (!booted)
        return 0;
    int count = 0;
    lock(&pids_lock);
    for (int i = 2; i < MAX_PID; i++) {
        struct task *task = pid_get_task(i);
        if (task != NULL && task->container == container && task->group != NULL && task->group->leader == task
                && !task->zombie && !task->exiting) {
            deliver_signal(task, sig, SIGINFO_NIL);
            count++;
        }
    }
    unlock(&pids_lock);
    return count;
}

int ilx_sockets_resume(int *failed) {
    if (failed != NULL)
        *failed = 0;
    if (!booted)
        return 0;
    return sockrestart_on_resume(failed);
}

int ilx_count(int container) {
    if (!booted)
        return 0;
    int count = 0;
    lock(&pids_lock);
    for (int i = 2; i < MAX_PID; i++) {
        struct task *task = pid_get_task(i);
        if (task != NULL && task->container == container && task->group != NULL && task->group->leader == task
                && !task->zombie)
            count++;
    }
    unlock(&pids_lock);
    return count;
}
