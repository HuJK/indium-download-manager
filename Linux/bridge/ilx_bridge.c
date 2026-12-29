// The Linux environment interface (../include/indium_linux.h) on the ish-arm64 fork's kernel.
// Compiled with the fork's own flags and headers, and linked with it into one library.
//
// The kernel is one per process, and starts programs for the app (kernel/embed.h). A container is what Linux has for it, no more:
// - a root is a place (struct embed_place) made by ilx_root_open: what is mounted in it, and nothing else, is there for whoever is
//   in it. Its uid 0 is root over that, not over the system, so it cannot mount a folder of the host's.
// - each start gives the first process namespaces of its own for processes, the network (which is let out to the host's), names,
//   IPC and control groups, in the control group /indium/<number>. By that the bridge knows whose a process is.

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <arpa/inet.h>
#if defined(__APPLE__)
#include <netdb.h>
#include <resolv.h>
#endif
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "kernel/calls.h"
#include "kernel/cgroup.h"
#include "kernel/clone.h"
#include "kernel/embed.h"
#include "kernel/errno.h"
#include "kernel/fs.h"
#include "kernel/ns.h"
#include "kernel/signal.h"
#include "kernel/task.h"
#include "fs/dbfs.h"
#include "fs/dev.h"
#include "fs/devices.h"
#include "fs/fd.h"
#include "fs/netns.h"
#include "fs/netpolicy.h"
#include "fs/path.h"
#include "fs/real.h"
#include "fs/sock.h"
#include "fs/stat.h"
#include "fs/video.h"
#include "fs/vsock.h"
#include "platform/platform.h"

#include "../include/indium_linux.h"

static pthread_mutex_t bridge_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t reap_lock = PTHREAD_MUTEX_INITIALIZER; // after bridge_lock, and before the kernel's own
static pthread_cond_t reap_cond = PTHREAD_COND_INITIALIZER; // a process was started
static int booted;
static ilx_exit_fn exit_fn;
static void *exit_context;
static ilx_firewall_fn firewall;
static uint64_t name_server; // the ports of the app's name server, which answers port 53: UDP over IPv4 and IPv6, then TCP; 0: none

struct root;

static struct container {
    unsigned net;           // its flags
    int pid;                // its first process, 0 when none is running. By reap_lock, as what follows
    struct root *root;
    struct cgroup *group;   // it stays for the next one with this number
} containers[ILX_MAX_CONTAINERS + 1];
static struct cgroup *all_groups; // "/indium"

// Whose a process is; 0: nobody's.
static int container_of_group(const struct cgroup *group) {
    while (group != NULL && group->parent != all_groups)
        group = group->parent;
    return group != NULL ? atoi(group->name) : 0;
}
static int container_here(void) { return current != NULL && all_groups != NULL ? container_of_group(current->cgroup) : 0; }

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

// Asks the app, in its own system's terms: on Windows, inside the kernel here, sockets and addresses have
// Linux's numbers.
static int app_allows(ilx_firewall_fn allows, int container, uint32_t mark, int outbound, int protocol,
                      const struct sockaddr *peer, socklen_t len, int fd) {
#if defined(_WIN32)
    struct sockaddr_in6 address = {0};
    memcpy(&address, peer, len < sizeof(address) ? len : sizeof(address));
    if (address.sin6_family == AF_INET6)
        address.sin6_family = 23;
    return allows(container, mark, outbound, protocol, (const struct sockaddr *) &address, px_socket_handle(fd));
#else
    (void) len;
    return allows(container, mark, outbound, protocol, peer, fd);
#endif
}

// Whoever a container asks for a name: the app's name server, on loopback, hears it. The container does not notice.
static void send_to_name_server(struct ish_netpolicy_query *query, uint64_t ports) {
    const bool tcp = query->proto == ISH_NETPOL_PROTO_TCP;
    query->redirect = true;
    memset(query->to_addr, 0, sizeof(query->to_addr));
    if (query->family == 4) {
        query->to_addr[0] = 127, query->to_addr[3] = 1;
        query->to_port = (uint16_t) (ports >> (tcp ? 32 : 0));
    } else {
        query->to_addr[15] = 1;
        query->to_port = (uint16_t) (ports >> (tcp ? 48 : 16));
    }
}

// What a container's sockets may do.
static int decide(struct ish_netpolicy_query *query, void *unused) {
    (void) unused;
    const int container = container_here();
    if (container <= 0 || container > ILX_MAX_CONTAINERS)
        return 0;
    const unsigned net = __atomic_load_n(&containers[container].net, __ATOMIC_RELAXED);
    static const uint8_t own[16] = {[15] = 1};
    const bool loopback = query->family == 4 ? query->addr[0] == 127 : memcmp(query->addr, own, 16) == 0;
    const bool tcp = query->proto == ISH_NETPOL_PROTO_TCP;
    union { struct sockaddr any; struct sockaddr_in v4; struct sockaddr_in6 v6; } peer;
    memset(&peer, 0, sizeof(peer));
    if (query->family == 4) {
        peer.v4.sin_family = AF_INET;
        peer.v4.sin_port = htons(query->port);
        memcpy(&peer.v4.sin_addr, query->addr, 4);
    } else {
        peer.v6.sin6_family = AF_INET6;
        peer.v6.sin6_port = htons(query->port);
        memcpy(&peer.v6.sin6_addr, query->addr, 16);
    }
    const socklen_t len = query->family == 4 ? sizeof(peer.v4) : sizeof(peer.v6);
#ifdef __APPLE__
    peer.any.sa_len = (uint8_t) len;
#endif
    ilx_firewall_fn allows = __atomic_load_n(&firewall, __ATOMIC_ACQUIRE);
    const int asker = loopback ? -container : container, protocol = tcp ? 6 : 17;
    switch (query->op) {
    case ISH_NETPOL_OP_BIND:
        // A port the system picks (an outgoing socket) or loopback: always.
        return query->port == 0 || loopback || (net & ILX_NET_LISTEN) ? 0 : _EPERM;
    case ISH_NETPOL_OP_JOIN:
        return (net & ILX_NET_UDP) && (net & ILX_NET_ANY_HOST) ? 0 : _EPERM;
    case ISH_NETPOL_OP_ACCEPT:
    case ISH_NETPOL_OP_RECEIVE:
        return allows == NULL || app_allows(allows, asker, query->mark, 0, protocol, &peer.any, len, query->host_fd) ? 0 : _EPERM;
    }
    // The app's name server answers port 53 (and checks the names): those packets never leave.
    const uint64_t ports = query->port == 53 && !loopback ? __atomic_load_n(&name_server, __ATOMIC_ACQUIRE) : 0;
    if (ports != 0)
        note_name_client(container, query->mark, tcp, query->host_fd);
    else if (allows != NULL && !app_allows(allows, asker, query->mark, 1, protocol, &peer.any, len, query->host_fd))
        return _EPERM;
    if (loopback)
        return 0;
    if (query->proto == ISH_NETPOL_PROTO_OTHER || !(net & (tcp ? ILX_NET_TCP : ILX_NET_UDP)) || !(net & ILX_NET_ANY_HOST))
        return _EPERM;
    if (ports != 0)
        send_to_name_server(query, ports);
    return 0;
}

// (The only children of process 1 are those that ilx_start made: what a container leaves behind stays in there.)
static void ended(void *unused, dword_t pid, int status) {
    (void) unused;
    int container = 0;
    pthread_mutex_lock(&reap_lock);
    for (int c = 1; c <= ILX_MAX_CONTAINERS; c++) {
        if (containers[c].pid == (int) pid) {
            containers[c].pid = 0;
            container = c;
        }
    }
    pthread_mutex_unlock(&reap_lock);
    if (container != 0 && exit_fn != NULL)
        exit_fn(exit_context, container, (int) pid, status);
}

// What is written to small files stays in memory while they are open (fs/dbfs.h); this is how long at most.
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

static int make_groups(void *unused) {
    (void) unused;
    return cgroup_make(&cgroup_root, "indium", &all_groups);
}

int ilx_boot(const char *tmp_dir, ilx_exit_fn on_exit, void *context) {
    pthread_mutex_lock(&bridge_lock);
    if (booted) {
        pthread_mutex_unlock(&bridge_lock);
        return 0;
    }
    exit_fn = on_exit;
    exit_context = context;
    // The root of all: in memory, and nothing is in it.
    int err = do_mount(&dbfs, "none", "", "", 0);
    if (err >= 0)
        err = embed_boot(ended, NULL);
    if (err >= 0)
        err = embed_do(NULL, make_groups, NULL);
    if (err < 0)
        goto out;

    if (tmp_dir != NULL) {
        realfs_set_temp_dir(tmp_dir);
        char sockets[PATH_MAX];
        snprintf(sockets, sizeof(sockets), "%s/ilxsock", tmp_dir);
        sock_tmp_prefix = strdup(sockets);
    }
    ish_netpolicy_set_decider(decide, NULL);
    ish_netpolicy_set_enabled(true);
    pthread_t thread;
    pthread_create(&thread, NULL, saver, NULL);
    pthread_detach(thread);
    booted = 1;
    err = 0;
out:
    pthread_mutex_unlock(&bridge_lock);
    return err;
}

int ilx_current(void) {
    int container = container_here();
    return container > 0 ? container : -1;
}
void ilx_on_failure(void (*tell)(const char *why)) { die_handler = tell; }

void ilx_set_firewall(ilx_firewall_fn check) {
    __atomic_store_n(&firewall, check, __ATOMIC_RELEASE);
}

void ilx_set_name_server(uint16_t udp4, uint16_t udp6, uint16_t tcp4, uint16_t tcp6) {
    __atomic_store_n(&name_server, (uint64_t) udp4 | (uint64_t) udp6 << 16 | (uint64_t) tcp4 << 32 | (uint64_t) tcp6 << 48, __ATOMIC_RELEASE);
}

// MARK: Files

struct root {
    char *name;             // as the app calls it
    struct embed_place *place;
    // Kept for the app, whatever the container does with their places.
    struct mount *sys, *settings, *stores[16];
    unsigned idle;          // files that are open in "/" while no process runs
    struct root *next;
};
static struct root *roots;  // by bridge_lock

static struct root *root_named(const char *name) {
    struct root *root = roots;
    while (root != NULL && strcmp(root->name, name) != 0)
        root = root->next;
    return root;
}

// Runs `body` as a process of the app's own in the root: its links lead nowhere else. Under bridge_lock.
typedef int (*root_fn)(struct root *root, void *arg);
struct visit { struct root *root; root_fn body; void *arg; };
static int visit(void *arg) {
    const struct visit *it = arg;
    return it->body(it->root, it->arg);
}
static int in_root(struct root *root, root_fn body, void *arg) { return embed_do(root->place, visit, &(struct visit) {root, body, arg}); }

static int in_root_named(const char *name, root_fn body, void *arg) {
    if (!booted)
        return _ENODEV;
    pthread_mutex_lock(&bridge_lock);
    struct root *root = root_named(name);
    int err = root != NULL ? in_root(root, body, arg) : _ENOENT;
    pthread_mutex_unlock(&bridge_lock);
    return err;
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

// What is mounted at a point of the namespace that the caller is in. Hold mounts_lock.
static struct vfsmount *place_of(const char *point) {
    struct vfsmount *place;
    if (strcmp(point, "/") == 0)
        point = "";
    list_for_each_entry(&mounts_here()->mounts, place, mounts) {
        if (strcmp(place->point, point) == 0)
            return place;
    }
    return NULL;
}

// Mounts what was made, where no program of the container's can take it away.
// - kept: gets a reference to it, unless NULL.
static int mount_made(struct mount *mount, const char *info, struct mount **kept) {
    if (IS_ERR(mount))
        return PTR_ERR(mount);
    if (info != NULL) {
        free((void *) mount->info);
        mount->info = strdup(info);
    }
    mount->user_ns = ns_current(NS_USER)->number;
    lock(&mounts_lock);
    int err = mount_add_locked(mount);
    if (err == 0 && kept != NULL) {
        mount->refcount++;
        *kept = mount;
    }
    unlock(&mounts_lock);
    return err;
}
static bool is_taken(const char *point) {
    lock(&mounts_lock);
    bool taken = place_of(point) != NULL;
    unlock(&mounts_lock);
    return taken;
}
// - info: what /proc/mounts says besides "rw".
static int mount_on(const struct fs_ops *fs, const char *source, const char *point, const char *with, const char *info, int flags, struct mount **kept) {
    return is_taken(point) ? _EBUSY : mount_made(mount_make(fs, source, point, with, flags), info, kept);
}

// Unmounts everything at `dir` and under it, deepest first (the list is longest point first). "/": all but that itself.
static int unmount_under(const char *dir) {
    size_t len = strcmp(dir, "/") == 0 ? 0 : strlen(dir);
    int err = 0;
    lock(&mounts_lock);
    for (;;) {
        struct vfsmount *place;
        char point[MAX_PATH] = "";
        list_for_each_entry(&mounts_here()->mounts, place, mounts) {
            if (place->point[0] != '\0' && strncmp(place->point, dir, len) == 0 && (place->point[len] == '/' || place->point[len] == '\0')) {
                snprintf(point, sizeof(point), "%s", place->point);
                break;
            }
        }
        if (point[0] == '\0' || (err = do_umount(point)) < 0)
            break;
    }
    unlock(&mounts_lock);
    return err;
}

// A store of the root's, or of a volume in it: ilx_sync saves it.
static int keep_store(struct root *root, struct mount *mount) {
    for (size_t i = 0; i < sizeof(root->stores) / sizeof(root->stores[0]); i++) {
        if (root->stores[i] == NULL) {
            root->stores[i] = mount;
            return 0;
        }
    }
    mount_release(mount);
    return _ENOMEM;
}

void ilx_sync(void) {
    if (!booted)
        return;
    struct mount *all[256];
    size_t count = 0;
    pthread_mutex_lock(&bridge_lock);
    for (struct root *root = roots; root != NULL; root = root->next) {
        for (size_t i = 0; i < sizeof(root->stores) / sizeof(root->stores[0]); i++) {
            if (root->stores[i] != NULL && count < sizeof(all) / sizeof(all[0])) {
                mount_retain(root->stores[i]);
                all[count++] = root->stores[i];
            }
        }
    }
    pthread_mutex_unlock(&bridge_lock);
    for (size_t i = 0; i < count; i++) {
        dbfs_sync(all[i]);
        mount_release(all[i]);
    }
}

// MARK: What a folder can do

// Under /sys/fs/indium/<device>/ of a container: what programs ask of the file system a path is on.
static int describe(struct mount *sys, uint64_t dev, const char *mode, const struct ilx_folder *folder) {
    char place[64], text[64];
    if (sys == NULL)
        return _ENOENT;
    int err = 0;
#define TELL(name, ...) do { \
        snprintf(text, sizeof(text), __VA_ARGS__); \
        strlcat(text, "\n", sizeof(text)); \
        snprintf(place, sizeof(place), "/fs/indium/%d:%d/" name, dev_major((dev_t_) dev), dev_minor((dev_t_) dev)); \
        if (err == 0) \
            err = dbfs_put(sys, place, text, strlen(text), 0444); \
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
    // Of a handle: whose it is and its name, among all of them. Hold mounts_lock.
    struct list handles;
    int container;
    char id[64];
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

// Opens a folder of the host's, by which realfs knows it from then on: it may be moved. -errno.
static int open_folder(const char *path) {
    int folder = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    return folder < 0 ? errno_map() : folder;
}

struct folder_mount { const char *path; int fd; dev_t dev; struct rules *rules; const struct ilx_folder *folder; };

static int mount_folder(struct root *root, void *arg) {
    struct folder_mount *it = arg;
    char point[MAX_PATH];
    int err = real_folder(it->path, point);
    if (err == 0 && is_taken(point))
        err = _EBUSY;
    if (err < 0)
        return err;
    struct mount *mount = mount_make_of(app_folder(), it->fd, "indium", point, "", it->folder->read_only ? MS_READONLY_ : 0);
    it->fd = -1;
    if (!IS_ERR(mount)) {
        mount->data = it->rules;
        it->rules = NULL;
    }
    err = mount_made(mount, "direct", NULL);
    return err < 0 ? err : describe(root->sys, dev_fake_from_real(it->dev), "direct", it->folder);
}

int ilx_mount(const char *root, const char *path, const char *host_dir, const struct ilx_folder *folder) {
    if (!booted)
        return _ENODEV;
    struct stat about;
    struct folder_mount it = {.path = path, .fd = open_folder(host_dir), .folder = folder};
    if (it.fd < 0)
        return it.fd;
    int err = _ENOMEM;
    if (fstat(it.fd, &about) == 0 && (it.rules = rules_of(folder)) != NULL) {
        it.dev = about.st_dev;
        err = in_root_named(root, mount_folder, &it);
    }
    if (it.fd >= 0)
        close(it.fd);
    free(it.rules);
    return err;
}

// ---- What a container mounts itself: the file system "indium" ----

static ilx_handle_fn find_handle;
static struct list handles = {&handles, &handles};
// From asking the app until it is among `handles`: what it takes back meanwhile is found there after that. Before mounts_lock.
static pthread_mutex_t handles_lock = PTHREAD_MUTEX_INITIALIZER;

struct found_handle {
    struct mount *mount;
    int err;
};

// The app has it: this mount is that folder's, and its source stays the name the container knows.
static int make_handle(struct mount *mount, const char *host_dir, const struct ilx_folder *folder) {
    // As Linux says it of a disk that is locked: `mount` tries again with "ro".
    if (folder->read_only && !(mount->flags & MS_READONLY_))
        return _EROFS;
    if (is_taken(mount->point))
        return _EBUSY;
    struct stat about;
    int fd = open_folder(host_dir);
    if (fd < 0)
        return _ENXIO;
    struct rules *rules = fstat(fd, &about) == 0 ? rules_of(folder) : NULL;
    if (rules == NULL) {
        close(fd);
        return _ENOMEM;
    }
    rules->read_only |= (mount->flags & MS_READONLY_) != 0;
    rules->container = container_here();
    snprintf(rules->id, sizeof(rules->id), "%s", mount->source);
    free((void *) mount->info);
    mount->info = strdup("direct");
    mount->root_fd = fd;
    mount->by_folder = true;
    int err = realfs.mount(mount);
    if (err < 0) {
        free(rules);
        return err;
    }
    mount->data = rules;
    lock(&mounts_lock);
    list_add(&handles, &rules->handles);
    unlock(&mounts_lock);
    // Without it a program only knows less of the disk. (Its root stays: the caller runs in it.)
    pthread_mutex_lock(&reap_lock);
    struct root *root = containers[rules->container].root;
    pthread_mutex_unlock(&reap_lock);
    if (root != NULL)
        describe(root->sys, dev_fake_from_real(about.st_dev), "direct", folder);
    return 0;
}

static void tell_handle(void *answer, const char *host_dir, const struct ilx_folder *folder) {
    struct found_handle *found = answer;
    found->err = make_handle(found->mount, host_dir, folder);
}

static int handle_mount(struct mount *mount) {
    struct found_handle found = {.mount = mount, .err = _ENOENT};
    pthread_mutex_lock(&handles_lock);
    const int container = container_here();
    int err = container > 0 ? find_handle(container, mount->source, &found, tell_handle) : _ENOENT;
    pthread_mutex_unlock(&handles_lock);
    return err < 0 ? err : found.err;
}

static int handle_umount(struct mount *mount) {
    list_remove(&((struct rules *) mount->data)->handles);
    return folder_umount(mount);
}

void ilx_set_handles(ilx_handle_fn find) {
    static struct fs_ops ops;
    find_handle = find;
    if (ops.name != NULL)
        return;
    ops = *app_folder();
    ops.name = "indium";
    ops.anybody = true;
    ops.mount = handle_mount;
    ops.umount = handle_umount;
    fs_register(&ops);
}

// Where a file is open in it, it stays, and nothing can be reached. So it does in a mount namespace the container made.
static int take_gone(struct root *root, void *unused) {
    (void) root, (void) unused;
    lock(&mounts_lock);
    struct vfsmount *place;
    bool again = true;
    while (again) {
        again = false;
        list_for_each_entry(&mounts_here()->mounts, place, mounts) {
            if (place->mount->fs->mount == handle_mount && is_gone(place->mount) && place->refcount == 0) {
                char point[MAX_PATH];
                snprintf(point, sizeof(point), "%s", place->point);
                again = do_umount(point) == 0;
                break;
            }
        }
    }
    unlock(&mounts_lock);
    return 0;
}

void ilx_unmount_handle(int container, const char *id) {
    if (!booted || container <= 0 || container > ILX_MAX_CONTAINERS)
        return;
    pthread_mutex_lock(&handles_lock);
    lock(&mounts_lock);
    struct rules *rules;
    list_for_each_entry(&handles, rules, handles) {
        if (rules->container == container && strcmp(rules->id, id) == 0)
            __atomic_store_n(&rules->gone, true, __ATOMIC_RELEASE);
    }
    unlock(&mounts_lock);
    pthread_mutex_unlock(&handles_lock);
    pthread_mutex_lock(&bridge_lock);
    pthread_mutex_lock(&reap_lock);
    struct root *root = containers[container].root;
    pthread_mutex_unlock(&reap_lock);
    if (root != NULL)
        in_root(root, take_gone, NULL);
    pthread_mutex_unlock(&bridge_lock);
}

static int find_folder(struct root *root, void *path) {
    (void) root;
    char point[MAX_PATH];
    int err = path_normalize(AT_PWD, path, point, N_SYMLINK_FOLLOW);
    if (err < 0)
        return err;
    lock(&mounts_lock);
    struct vfsmount *place = place_of(point);
    if (place == NULL || place->mount->fs != app_folder())
        err = _ENOENT;
    unlock(&mounts_lock);
    return err;
}

int ilx_mount_moved(const char *root, const char *path, const char *host_dir) {
    (void) host_dir; // it is known by its descriptor
    return in_root_named(root, find_folder, (void *) path);
}

static int unmount_folder(struct root *root, void *path) {
    (void) root;
    char point[MAX_PATH];
    int err = path_normalize(AT_PWD, path, point, N_SYMLINK_FOLLOW);
    if (err == 0 && (point[0] == '\0' || strcmp(point, "/") == 0))
        err = _EINVAL;
    if (err == 0)
        err = unmount_under(point);
    if (err == 0)
        generic_rmdirat(AT_PWD, point);
    return err;
}

int ilx_umount(const char *root, const char *path) { return in_root_named(root, unmount_folder, (void *) path); }

// MARK: Roots

static void host_resolv_conf(char *out, size_t size) {
#if defined(__APPLE__)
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
#else
    platform_name_servers(out, size);
#endif
}

// Takes out the servers on the host's loopback (dnsmasq, systemd-resolved). What a guest asks there is let through as its own
// business, so the app's name server would never see it.
static void drop_loopback_servers(char *resolv) {
    char *to = resolv;
    for (char *line = resolv, *next; *line != '\0'; line = next) {
        size_t length = strcspn(line, "\n");
        next = line + length + (line[length] == '\n');
        if (strncmp(line, "nameserver 127.", 15) == 0 || strncmp(line, "nameserver ::1", 14) == 0)
            continue;
        memmove(to, line, (size_t) (next - line));
        to += next - line;
    }
    *to = '\0';
}

// What every root has, whatever its image: the devices, /tmp, the name servers.
static int furnish(void) {
    static const struct { const char *path; int major, minor; } nodes[] = {
        {"/dev/null", MEM_MAJOR, DEV_NULL_MINOR}, {"/dev/zero", MEM_MAJOR, DEV_ZERO_MINOR}, {"/dev/full", MEM_MAJOR, DEV_FULL_MINOR},
        {"/dev/random", MEM_MAJOR, DEV_RANDOM_MINOR}, {"/dev/urandom", MEM_MAJOR, DEV_URANDOM_MINOR}, {"/dev/vsock", MISC_MAJOR, DEV_VSOCK_MINOR},
        {"/dev/tty", TTY_ALTERNATE_MAJOR, DEV_TTY_MINOR}, {"/dev/ptmx", TTY_ALTERNATE_MAJOR, DEV_PTMX_MINOR},
    };
    static const struct { const char *path, *target; } links[] = {
        {"/dev/fd", "/proc/self/fd"}, {"/dev/stdin", "/proc/self/fd/0"}, {"/dev/stdout", "/proc/self/fd/1"}, {"/dev/stderr", "/proc/self/fd/2"},
    };
    char resolv[1024];
    host_resolv_conf(resolv, sizeof(resolv));
    if (__atomic_load_n(&name_server, __ATOMIC_ACQUIRE)) {
        drop_loopback_servers(resolv);
        // Without one, resolvers ask 127.0.0.1, which is the container's own. An address for documentation.
        if (resolv[0] == '\0')
            strcpy(resolv, "nameserver 192.0.2.53\n");
    }
    int err = make_folders("/dev/shm");
    if (err == 0)
        err = make_folders("/dev/pts");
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

void ilx_set_video(const struct ilx_video *video) {
    _Static_assert(sizeof(struct ilx_video) == sizeof(struct video_codecs), "the same functions");
    video_set_codecs((const struct video_codecs *) video);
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

// ==== A root: overlay[ dbfs, erofs(the first image), erofs(the next one) ] ====

// All of it is put together in the root's own mount namespace, on top of the empty root of all: the layers at "/~1" and so on, the
// overlay over them at "/~". Then that becomes the root.
#define NEW_ROOT "/~"

static int mount_layer(const struct fs_ops *fs, const char *source, char point[16], struct mount **kept) {
    int number = 1;
    while (snprintf(point, 16, NEW_ROOT "%d", number), is_taken(point))
        number++;
    int err = make_folders(point);
    return err < 0 ? err : mount_on(fs, source, point, "", "", 0, kept);
}

static void drop(struct mount **kept) {
    if (*kept != NULL)
        mount_release(*kept);
    *kept = NULL;
}

// With it go its mounts, and what was written is saved.
static void root_free(struct root *root) {
    embed_place_release(root->place);
    drop(&root->sys);
    drop(&root->settings);
    for (size_t i = 0; i < sizeof(root->stores) / sizeof(root->stores[0]); i++)
        drop(&root->stores[i]);
    free(root->name);
    free(root);
}

struct telling { int signal, told; };
static void count_running(struct task *task, void *arg) {
    // (`exiting` is only set when its files are closed already.)
    lock(&task->group->lock);
    const bool ends = task->group->doing_group_exit || atomic_load(&task->exit_started);
    unlock(&task->group->lock);
    ((struct telling *) arg)->told += !ends;
}

// A process that ends keeps the root a little longer than its output: who reads that to its end starts the next one or closes the root
// before. Waits for those; EBUSY while one goes on.
static int wait_for_ends(struct root *root) {
    for (int tries = 0; tries < 500; tries++) {
        int left = 0;
        struct telling running = {0};
        pthread_mutex_lock(&reap_lock);
        for (int c = 1; c <= ILX_MAX_CONTAINERS; c++) {
            if (containers[c].root != root)
                continue;
            left += containers[c].pid != 0;
            if (containers[c].group != NULL)
                left += embed_each(containers[c].group, count_running, &running);
        }
        pthread_mutex_unlock(&reap_lock);
        if (left == 0)
            return 0;
        if (running.told > 0)
            break;
        usleep(10000);
    }
    return _EBUSY;
}

static int find_open_files(struct root *root, void *unused) {
    (void) unused;
    bool busy = false;
    lock(&mounts_lock);
    struct vfsmount *place;
    list_for_each_entry(&mounts_here()->mounts, place, mounts)
        busy |= place->refcount > (place->point[0] == '\0' ? root->idle : 0);
    unlock(&mounts_lock);
    return busy ? _EBUSY : 0;
}

// EBUSY while a file is open in it.
static int root_close(struct root *root) {
    if (wait_for_ends(root) < 0)
        return _EBUSY;
    if (in_root(root, find_open_files, NULL) < 0) {
        mm_wait_destroyed(); // a process that is gone may have had files of it mapped
        if (in_root(root, find_open_files, NULL) < 0)
            return _EBUSY;
    }
    pthread_mutex_lock(&reap_lock);
    for (int c = 1; c <= ILX_MAX_CONTAINERS; c++) {
        if (containers[c].root == root)
            containers[c].root = NULL;
    }
    pthread_mutex_unlock(&reap_lock);
    for (struct root **at = &roots; *at != NULL; at = &(*at)->next) {
        if (*at == root) {
            *at = root->next;
            break;
        }
    }
    root_free(root);
    return 0;
}

// The folders of a store that the overlay writes to. `image` is where the uppermost image is mounted: a new root looks as that
// one's does.
static int prepare_store(const char *store, const char *image) {
    char upper[32], work[32];
    struct statbuf st;
    snprintf(upper, sizeof(upper), "%s/upper", store);
    snprintf(work, sizeof(work), "%s/work", store);
    int err = generic_statat(AT_PWD, upper, &st, false);
    if (err != _ENOENT)
        return err;
    err = make_folders(work);
    if (err == 0)
        err = generic_statat(AT_PWD, image, &st, true);
    if (err == 0)
        err = generic_mkdirat(AT_PWD, upper, 0700);
    if (err == 0)
        err = generic_setattrat(AT_PWD, upper, make_attr(uid, st.uid), false);
    if (err == 0)
        err = generic_setattrat(AT_PWD, upper, make_attr(gid, st.gid), false);
    if (err == 0)
        err = generic_setattrat(AT_PWD, upper, make_attr(mode, st.mode & 07777), false);
    return err;
}

static int mount_root_of(struct root *root, const char *store, const char *const *images) {
    char options[1024] = "lowerdir=", first[16] = "", point[16];
    int err = images == NULL || *images == NULL ? _EINVAL : 0;
    for (; err == 0 && *images != NULL; images++) {
        err = mount_layer(&erofs, *images, point, NULL);
        if (first[0] == '\0')
            strcpy(first, point);
        else
            strlcat(options, ":", sizeof(options));
        if (strlcat(options, point, sizeof(options)) >= sizeof(options) - 64)
            err = _EINVAL;
    }
    struct mount *kept = NULL;
    if (err == 0)
        err = mount_layer(&dbfs, store, point, &kept);
    if (kept != NULL)
        keep_store(root, kept);
    if (err == 0)
        err = prepare_store(point, first);
    if (err == 0)
        err = make_folders(NEW_ROOT);
    if (err < 0)
        return err;
    size_t used = strlen(options);
    snprintf(options + used, sizeof(options) - used, ",upperdir=%s/upper,workdir=%s/work", point, point);
    err = mount_on(&overlay, "overlay", NEW_ROOT, options, "escape", 0, NULL);
    return err < 0 ? err : embed_pivot(NEW_ROOT); // the layers go out of sight, the overlay has them still
}

struct root_parts { const char *store; const char *const *images; };

static int make_root(struct root *root, void *arg) {
    static const struct ilx_folder own = {
        .type = "indium", .case_sensitive = 1, .any_bytes = 1, .forbidden = "", .max_name = 255, .sparse = 1, .permissions = 1,
    };
    const struct root_parts *parts = arg;
    struct statbuf st;
    char point[MAX_PATH];
    int err = mount_root_of(root, parts->store, parts->images);
    if (err == 0)
        err = generic_statat(AT_PWD, "/", &st, true);
    if (err == 0)
        err = make_folders("/proc");
    if (err == 0)
        err = make_folders("/sys");
    if (err == 0)
        err = real_folder("/indium/settings", point);
    if (err == 0)
        err = furnish();
    if (err == 0)
        err = mount_on(&dbfs, "none", "/sys", "", "", MS_READONLY_, &root->sys);
    // The terminals of its own programs: another container's are not in it.
    if (err == 0)
        err = mount_on(&devptsfs, "devpts", "/dev/pts", "", "", 0, NULL);
    if (err == 0)
        err = describe(root->sys, st.dev, "escape", &own);
    if (err == 0)
        err = mount_on(&dbfs, "none", point, "", "", MS_READONLY_, &root->settings);
    if (err == 0) {
        lock(&mounts_lock);
        root->idle = place_of("/")->refcount;
        unlock(&mounts_lock);
    }
    return err;
}

int ilx_root_open(const char *name, const char *store, const char *const *images) {
    if (!booted)
        return _ENODEV;
    pthread_mutex_lock(&bridge_lock);
    // Left by one that could not be closed.
    struct root *root = root_named(name);
    int err = root != NULL ? root_close(root) : 0;
    root = err == 0 ? calloc(1, sizeof(*root)) : NULL;
    if (err == 0 && (root == NULL || (root->name = strdup(name)) == NULL))
        err = _ENOMEM;
    if (err == 0 && IS_ERR(root->place = embed_place_new())) {
        err = PTR_ERR(root->place);
        root->place = NULL;
    }
    if (err == 0)
        err = in_root(root, make_root, &(struct root_parts) {store, images});
    if (err == 0) {
        root->next = roots;
        roots = root;
    } else if (root != NULL) {
        root_free(root);
    }
    pthread_mutex_unlock(&bridge_lock);
    return err;
}

struct setting { char path[NAME_MAX + 2]; const void *value; size_t size; };
static int put_setting(struct root *root, void *arg) {
    const struct setting *it = arg;
    return dbfs_put(root->settings, it->path, it->value, it->size, 0444);
}

int ilx_setting(const char *name, const char *setting, const void *value, size_t size) {
    struct setting it = {.value = value, .size = size};
    size_t length = strlen(setting);
    if (length == 0 || length > NAME_MAX || strchr(setting, '/') != NULL || strcmp(setting, ".") == 0 || strcmp(setting, "..") == 0)
        return _EINVAL;
    snprintf(it.path, sizeof(it.path), "/%s", setting);
    int err = in_root_named(name, put_setting, &it);
    return value == NULL && err == _ENOENT && size == 0 ? 0 : err;
}

int ilx_root_close(const char *name) {
    if (!booted)
        return _ENODEV;
    pthread_mutex_lock(&bridge_lock);
    struct root *root = root_named(name);
    int err = root != NULL ? root_close(root) : 0;
    pthread_mutex_unlock(&bridge_lock);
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

struct volume { const char *path, *store; };

// (No program runs in the root yet: nobody sees what is over /sys meanwhile.)
static int fill_volume(struct root *root, void *arg) {
    (void) root;
    const struct volume *volume = arg;
    char point[MAX_PATH];
    int err = real_folder(volume->path, point);
    if (err == 0)
        err = mount_made(mount_make(&dbfs, volume->store, "/sys", "", 0), "", NULL);
    if (err < 0)
        return err;
    err = copy_tree(point, "/sys", 0);
    int closed = embed_umount("/sys");
    return err < 0 ? err : closed;
}

int ilx_volume_fill(const char *root, const char *path, const char *store) { return in_root_named(root, fill_volume, &(struct volume) {path, store}); }

static int open_volume(struct root *root, void *arg) {
    const struct volume *volume = arg;
    char point[MAX_PATH];
    struct mount *kept = NULL;
    int err = real_folder(volume->path, point);
    if (err == 0)
        err = point[0] == '\0' || strcmp(point, "/") == 0 ? _EINVAL : mount_on(&dbfs, volume->store, point, "", "escape", 0, &kept);
    if (kept != NULL)
        keep_store(root, kept);
    return err;
}

int ilx_volume_open(const char *root, const char *path, const char *store) { return in_root_named(root, open_volume, &(struct volume) {path, store}); }

struct lister { bool is_root; bool (*each)(void *context, const char *path); void *context; };

// Of a root's store what the overlay keeps there, with the names the root shows, but not those that say a file is gone.
static bool list_file(void *context, const char *path, uint32_t mode, uint32_t rdev) {
    struct lister *lister = context;
    if (lister->is_root && ((S_ISCHR(mode) && rdev == 0) || strncmp(path, "/upper/", 7) != 0))
        return true;
    return lister->each(lister->context, lister->is_root ? path + 6 : path);
}

int ilx_store_list(const char *store, bool is_root, bool (*each)(void *context, const char *path), void *context) {
    struct lister lister = {is_root, each, context};
    return dbfs_list(store, list_file, &lister);
}

// MARK: Containers

struct start { int container; unsigned flags; };

static int before_start(struct root *root, void *arg) {
    (void) root;
    const struct start *start = arg;
    struct container *own = &containers[start->container];
    furnish_video(video_has_codecs() && start->flags & ILX_VIDEO);
    if (own->group != NULL)
        return 0;
    char number[16];
    snprintf(number, sizeof(number), "%d", start->container);
    return cgroup_make(all_groups, number, &own->group);
}

// The new process, in its namespaces.
static int prepare(void *unused) {
    (void) unused;
    // As anywhere on Linux. It is also what glibc gives each thread, and all of that counts as memory in use.
    current->group->limits[RLIMIT_STACK_].cur = 8 << 20;
    // The processes that are seen there are those of who mounts it.
    embed_umount("/proc");
    return embed_mount(&procfs, "proc", "/proc", "", 0);
}

int ilx_start(int container, unsigned flags, const char *root, const char *workdir,
              const char *const *argv, const char *const *envp, int stdout_fd, int stderr_fd) {
    if (!booted)
        return _ENODEV;
    if (container <= 0 || container > ILX_MAX_CONTAINERS || argv == NULL || argv[0] == NULL)
        return _EINVAL;
    struct container *own = &containers[container];
    pthread_mutex_lock(&bridge_lock);
    struct root *its = root_named(root);
    // (One at a time: its /proc shows the processes of one.)
    int result = its != NULL ? wait_for_ends(its) : _ENOENT;
    if (result == 0)
        result = in_root(its, before_start, &(struct start) {container, flags});
    if (result == 0) {
        __atomic_store_n(&own->net, flags, __ATOMIC_RELAXED);
        // Kept until its number is known: it may end before (`ended`).
        pthread_mutex_lock(&reap_lock);
        own->root = its;
        result = embed_start(&(struct embed_program) {
            .file = argv[0], .argv = argv, .envp = envp, .workdir = workdir, .fds = {-1, stdout_fd, stderr_fd},
            .place = its->place, .group = own->group,
            .namespaces = CLONE_NEWPID_ | CLONE_NEWNET_ | CLONE_NEWUTS_ | CLONE_NEWIPC_ | CLONE_NEWCGROUP_, .let_out = true,
            .hostname = "localhost", // (not the device's, which may be its owner's name)
            .prepare = prepare,
        });
        if (result > 0) {
            own->pid = result;
            pthread_cond_broadcast(&reap_cond);
        }
        pthread_mutex_unlock(&reap_lock);
    }
    pthread_mutex_unlock(&bridge_lock);
    return result;
}

int ilx_connect(int container, uint32_t port) {
    if (!booted || container <= 0 || container > ILX_MAX_CONTAINERS)
        return _ENODEV;
    pthread_mutex_lock(&reap_lock);
    const int pid = containers[container].pid;
    struct ns *network = pid != 0 ? embed_namespace((dword_t) pid, NS_NET) : NULL;
    pthread_mutex_unlock(&reap_lock);
    if (network == NULL)
        return _ECONNREFUSED;
    int fd = vsock_connect((struct net_ns *) network, port);
    ns_release(network);
    return fd;
}

static struct cgroup *group_of(int container) {
    return booted && container > 0 && container <= ILX_MAX_CONTAINERS ? __atomic_load_n(&containers[container].group, __ATOMIC_ACQUIRE) : NULL;
}

// The first process of a namespace does not get a signal that it has no handler for, as on Linux. Nobody but the app is above it,
// and what would have ended any other process ends it, too.
static void end_or_tell(struct task *task, void *arg) {
    struct telling *telling = arg;
    int signal = telling->signal;
    if (pid_ns_is_init(task) && (signal == SIGTERM_ || signal == SIGINT_ || signal == SIGHUP_ || signal == SIGQUIT_)) {
        lock(&task->sighand->lock);
        bool has_none = task->sighand->action[signal].handler == SIG_DFL_;
        unlock(&task->sighand->lock);
        if (has_none)
            signal = SIGKILL_;
    }
    deliver_signal(task, signal, SIGINFO_NIL);
    telling->told++;
}

int ilx_signal(int container, int signal) {
    struct cgroup *group = group_of(container);
    struct telling telling = {.signal = signal};
    if (group != NULL)
        embed_each(group, end_or_tell, &telling);
    return telling.told;
}
int ilx_count(int container) {
    struct cgroup *group = group_of(container);
    return group != NULL ? embed_each(group, NULL, NULL) : 0;
}

int ilx_sockets_resume(int *failed) {
    if (failed != NULL)
        *failed = 0;
    if (!booted)
        return 0;
    return sockrestart_on_resume(failed);
}
