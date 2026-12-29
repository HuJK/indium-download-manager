// The Linux environment interface (../include/indium_linux.h) on the ish-arm64 fork's kernel.
// Compiled with the fork's own flags and headers, and linked with it into one library.
//
// The kernel is one per process, and a container is what Linux has for it, no more:
// - a root is a mount namespace with a user namespace, made by ilx_root_open: what is mounted in it, and nothing else, is there
//   for whoever is in it. Its uid 0 is root over that, not over the system, so it cannot mount a folder of the host's.
// - each start gives the first process namespaces of its own for processes, the network (which is let out to the host's), names,
//   IPC and control groups, in the control group /indium/<number>. By that the bridge knows whose a process is.
//
// Process 1 runs no guest code: a reaper thread waits as it for those that end (each container's first process is its child).
// Another one that runs none, `host`, is who the app's threads are while they work on files.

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
#include "kernel/errno.h"
#include "kernel/fs.h"
#include "kernel/init.h"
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

// (In no header of the kernel's.)
int do_wait(int idtype, pid_t_ id, struct siginfo_ *info, struct rusage_ *rusage, int options);
#define ILX_WEXITED (1 << 2)
#define ILX_WALL (1 << 30)
#define ILX_P_ALL 0

static pthread_mutex_t bridge_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t reap_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t reap_cond = PTHREAD_COND_INITIALIZER; // a process was started
static int booted;
static struct task *first_task, *host;
static ilx_exit_fn exit_fn;
static void *exit_context;
static ilx_firewall_fn firewall;
static uint64_t name_server; // the ports of the app's name server, which answers port 53: UDP over IPv4 and IPv6, then TCP; 0: none

struct root;

static struct container {
    unsigned net;           // its flags
    int pid;                // its first process, 0 when none is running. By reap_lock, as what follows
    struct net_ns *network;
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

// Runs `body` with `host` as current, one caller at a time.
#define AS_KERNEL(...) do { \
        pthread_mutex_lock(&bridge_lock); \
        struct task *saved_current_ = current; \
        current = host; \
        __VA_ARGS__; \
        current = saved_current_; \
        pthread_mutex_unlock(&bridge_lock); \
    } while (0)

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

static void *reaper(void *unused) {
    (void) unused;
    current = first_task;
    for (;;) {
        // (`host` is a child, too, and never ends: there is always somebody to wait for.)
        struct siginfo_ info = {};
        int err = do_wait(ILX_P_ALL, 0, &info, NULL, ILX_WEXITED | ILX_WALL);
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

#define HOST_PAGE 0x10000

int ilx_boot(const char *tmp_dir, ilx_exit_fn on_exit, void *context) {
    pthread_mutex_lock(&bridge_lock);
    if (booted) {
        pthread_mutex_unlock(&bridge_lock);
        return 0;
    }
    // The root of all: in memory, and nothing is in it.
    struct task *saved = current;
    int err = do_mount(&dbfs, "none", "", "", 0);
    if (err < 0)
        goto out;
    err = become_first_process();
    if (err < 0)
        goto out;
    first_task = current;
    first_task->thread = pthread_self();
    err = become_new_init_child();
    if (err >= 0) {
        host = current;
        host->thread = pthread_self();
        // For what it gives to the kernel's own calls (pivot).
        write_wrlock(&host->mem->lock);
        err = pt_map_nothing(host->mem, PAGE(HOST_PAGE), 1, P_READ | P_WRITE);
        write_wrunlock(&host->mem->lock);
    }
    if (err >= 0)
        err = cgroup_make(&cgroup_root, "indium", &all_groups);
    current = saved;
    if (err < 0)
        goto out;

    if (tmp_dir != NULL) {
        realfs_set_temp_dir(tmp_dir);
        char sockets[PATH_MAX];
        snprintf(sockets, sizeof(sockets), "%s/ilxsock", tmp_dir);
        sock_tmp_prefix = strdup(sockets);
    }
    exit_fn = on_exit;
    exit_context = context;
    ish_netpolicy_set_decider(decide, NULL);
    ish_netpolicy_set_enabled(true);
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
    struct nsproxy *inside; // its user and mount namespaces, and the first ones of the others: what a container's are made of
    struct nsproxy *outside; // its mount namespace, for who is root of all
    struct fs_info *fs;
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

// `host` is in the root from here on, until `leave`. Under bridge_lock.
struct outside { struct nsproxy *set; struct fs_info *fs; };
static struct outside enter(struct root *root) {
    lock(&host->general_lock);
    struct outside was = {host->nsproxy, host->fs};
    host->nsproxy = root->outside;
    host->fs = root->fs;
    unlock(&host->general_lock);
    return was;
}
static void leave(struct outside was) {
    lock(&host->general_lock);
    host->nsproxy = was.set;
    host->fs = was.fs;
    unlock(&host->general_lock);
}

// Runs `body` as AS_KERNEL does, in a container's root, which is `root_` there: its links lead nowhere else. `err` is set when
// there is no such root.
#define IN_ROOT(name, err, ...) AS_KERNEL({ \
        struct root *root_ = root_named(name); \
        if (root_ == NULL) { \
            err = _ENOENT; \
        } else { \
            struct outside was_ = enter(root_); \
            __VA_ARGS__; \
            leave(was_); \
        } \
    })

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
    char *point = strdup(mount->point);
    lock(&mounts_lock);
    int err = mount_add(mount);
    if (err == 0) {
        struct vfsmount *place = place_of(point);
        place->locked = true;
        place->locked_flags = place->flags;
        if (kept != NULL) {
            mount->refcount++;
            *kept = mount;
        }
    }
    unlock(&mounts_lock);
    free(point);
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

int ilx_mount(const char *root, const char *path, const char *host_dir, const struct ilx_folder *folder) {
    if (!booted)
        return _ENODEV;
    struct stat about;
    int err, fd = open_folder(host_dir);
    if (fd < 0)
        return fd;
    struct rules *rules = fstat(fd, &about) == 0 ? rules_of(folder) : NULL;
    if (rules == NULL) {
        close(fd);
        return _ENOMEM;
    }
    IN_ROOT(root, err, {
        char point[MAX_PATH];
        err = real_folder(path, point);
        if (err == 0 && is_taken(point))
            err = _EBUSY;
        if (err == 0) {
            struct mount *mount = mount_make_of(app_folder(), fd, "indium", point, "", folder->read_only ? MS_READONLY_ : 0);
            fd = -1;
            if (!IS_ERR(mount)) {
                mount->data = rules;
                rules = NULL;
            }
            err = mount_made(mount, "direct", NULL);
        }
        if (err == 0)
            err = describe(root_->sys, dev_fake_from_real(about.st_dev), "direct", folder);
    });
    if (fd >= 0)
        close(fd);
    free(rules);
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
    // Without it a program only knows less of the disk.
    AS_KERNEL({
        struct root *root = containers[rules->container].root;
        if (root != NULL)
            describe(root->sys, dev_fake_from_real(about.st_dev), "direct", folder);
    });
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
    // Where a file is open in it, it stays, and nothing can be reached. So it does in a mount namespace the container made.
    AS_KERNEL({
        struct root *root = containers[container].root;
        if (root != NULL) {
            struct outside was = enter(root);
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
            leave(was);
        }
    });
}

int ilx_mount_moved(const char *root, const char *path, const char *host_dir) {
    if (!booted)
        return _ENODEV;
    (void) host_dir; // it is known by its descriptor
    int err;
    IN_ROOT(root, err, {
        char point[MAX_PATH];
        err = path_normalize(AT_PWD, path, point, N_SYMLINK_FOLLOW);
        lock(&mounts_lock);
        struct vfsmount *place = err == 0 ? place_of(point) : NULL;
        if (err == 0 && (place == NULL || place->mount->fs != app_folder()))
            err = _ENOENT;
        unlock(&mounts_lock);
    });
    return err;
}

int ilx_umount(const char *root, const char *path) {
    if (!booted)
        return _ENODEV;
    int err;
    IN_ROOT(root, err, {
        char point[MAX_PATH];
        err = path_normalize(AT_PWD, path, point, N_SYMLINK_FOLLOW);
        if (err == 0 && (point[0] == '\0' || strcmp(point, "/") == 0))
            err = _EINVAL;
        if (err == 0)
            err = unmount_under(point);
        if (err == 0)
            generic_rmdirat(AT_PWD, point);
    });
    return err;
}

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
// overlay over them at "/~". Then that becomes the root, and the rest is taken out of sight: the overlay has it still.
#define NEW_ROOT "/~"

static int mount_layer(const struct fs_ops *fs, const char *source, char point[16], struct mount **kept) {
    int number = 1;
    while (snprintf(point, 16, NEW_ROOT "%d", number), is_taken(point))
        number++;
    int err = make_folders(point);
    return err < 0 ? err : mount_on(fs, source, point, "", "", 0, kept);
}

static int become_root(const char *path) {
    if (user_write_string(HOST_PAGE, path))
        return _EFAULT;
    int err = (int) sys_chdir(HOST_PAGE);
    if (err >= 0 && user_write_string(HOST_PAGE, "."))
        err = _EFAULT;
    lock(&mounts_lock);
    struct vfsmount *place;
    list_for_each_entry(&mounts_here()->mounts, place, mounts)
        place->locked = false;
    unlock(&mounts_lock);
    if (err >= 0)
        err = (int) sys_pivot_root(HOST_PAGE, HOST_PAGE);
    if (err >= 0)
        err = (int) sys_umount2(HOST_PAGE, 2); // MNT_DETACH: with all that is in it
    return err;
}

static void drop(struct mount **kept) {
    if (*kept != NULL)
        mount_release(*kept);
    *kept = NULL;
}

// With it go its mounts, and what was written is saved.
static void root_free(struct root *root) {
    if (root->fs != NULL)
        fs_info_release(root->fs);
    if (root->outside != NULL)
        nsproxy_release(root->outside);
    if (root->inside != NULL)
        nsproxy_release(root->inside);
    drop(&root->sys);
    drop(&root->settings);
    for (size_t i = 0; i < sizeof(root->stores) / sizeof(root->stores[0]); i++)
        drop(&root->stores[i]);
    free(root->name);
    free(root);
}

// Of what `host` is in, with others in place of those in `flags`; NULL as `error` says.
static struct nsproxy *new_namespaces(struct nsproxy *from, dword_t flags, int *error) {
    struct task *task = calloc(1, sizeof(*task)); // a place for the answer
    if (task == NULL) {
        *error = _ENOMEM;
        return NULL;
    }
    task->nsproxy = from;
    *error = nsproxy_fork(task, flags);
    struct nsproxy *set = *error < 0 ? NULL : task->nsproxy;
    free(task);
    return set;
}

// The folders of `host`, in another mount namespace that was made of the one they are in.
static struct fs_info *folders_in(struct nsproxy *set) {
    struct fs_info *fs = fs_info_copy(host->fs);
    if (fs != NULL)
        fs_info_follow(fs, (struct mnt_ns *) set->ns[NS_MNT]);
    return fs;
}

// Two namespaces with nothing in them yet.
static struct root *root_new(const char *name, int *error) {
    struct root *root = calloc(1, sizeof(*root));
    *error = _ENOMEM;
    if (root == NULL || (root->name = strdup(name)) == NULL)
        goto fail;
    if ((root->inside = new_namespaces(host->nsproxy, CLONE_NEWUSER_ | CLONE_NEWNS_, error)) == NULL)
        goto fail;
    *error = 0;
    for (int groups = 0; groups < 2 && *error == 0; groups++) {
        char everybody[] = "0 0 4294967295";
        *error = user_ns_write_map(root->inside->ns[NS_USER], groups, everybody);
    }
    if (*error < 0)
        goto fail;
    *error = _ENOMEM;
    if ((root->outside = calloc(1, sizeof(*root->outside))) == NULL)
        goto fail;
    root->outside->refcount = 1;
    for (int i = 0; i < NS_COUNT; i++)
        root->outside->ns[i] = ns_retain(i == NS_MNT ? root->inside->ns[i] : host->nsproxy->ns[i]);
    if ((root->fs = folders_in(root->inside)) == NULL)
        goto fail;
    *error = 0;
    return root;
fail:
    if (root != NULL)
        root_free(root);
    return NULL;
}

// EBUSY while a file is open in it.
static int root_close(struct root *root) {
    struct outside was = enter(root);
    bool busy = false;
    for (int again = 0; again < 2; again++) {
        busy = false;
        lock(&mounts_lock);
        struct vfsmount *place;
        list_for_each_entry(&mounts_here()->mounts, place, mounts)
            busy |= place->refcount > (place->point[0] == '\0' ? root->idle : 0);
        unlock(&mounts_lock);
        if (!busy)
            break;
        mm_wait_destroyed(); // a process that is gone may have had files of it mapped
    }
    leave(was);
    if (busy)
        return _EBUSY;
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
    return err < 0 ? err : become_root(NEW_ROOT);
}

int ilx_root_open(const char *name, const char *store, const char *const *images) {
    if (!booted)
        return _ENODEV;
    static const struct ilx_folder own = {
        .type = "indium", .case_sensitive = 1, .any_bytes = 1, .forbidden = "", .max_name = 255, .sparse = 1, .permissions = 1,
    };
    int err = 0;
    AS_KERNEL({
        // Left by one that could not be closed.
        struct root *root = root_named(name);
        if (root != NULL)
            err = root_close(root);
        root = err == 0 ? root_new(name, &err) : NULL;
        if (root != NULL) {
            struct outside was = enter(root);
            struct statbuf st;
            err = mount_root_of(root, store, images);
            if (err == 0)
                err = generic_statat(AT_PWD, "/", &st, true);
            if (err == 0)
                err = make_folders("/proc");
            if (err == 0)
                err = make_folders("/sys");
            if (err == 0)
                err = make_folders("/indium/settings");
            if (err == 0)
                err = furnish();
            if (err == 0)
                err = mount_on(&dbfs, "none", "/sys", "", "", MS_READONLY_, &root->sys);
            // The terminals of its own programs: another container's are not in it.
            if (err == 0)
                err = mount_on(&devptsfs, "devpts", "/dev/pts", "", "", 0, NULL);
            if (err == 0)
                err = describe(root->sys, st.dev, "escape", &own);
            if (err == 0) {
                char point[MAX_PATH];
                err = real_folder("/indium/settings", point);
                if (err == 0)
                    err = mount_on(&dbfs, "none", point, "", "", MS_READONLY_, &root->settings);
            }
            if (err == 0) {
                lock(&mounts_lock);
                root->idle = place_of("/")->refcount;
                unlock(&mounts_lock);
            }
            leave(was);
            if (err == 0) {
                root->next = roots;
                roots = root;
            } else {
                root_free(root);
            }
        }
    });
    return err;
}

int ilx_setting(const char *name, const char *setting, const void *value, size_t size) {
    if (!booted)
        return _ENODEV;
    size_t length = strlen(setting);
    char path[NAME_MAX + 2];
    if (length == 0 || length > NAME_MAX || strchr(setting, '/') != NULL || strcmp(setting, ".") == 0 || strcmp(setting, "..") == 0)
        return _EINVAL;
    snprintf(path, sizeof(path), "/%s", setting);
    int err;
    IN_ROOT(name, err, err = dbfs_put(root_->settings, path, value, size, 0444));
    return value == NULL && err == _ENOENT && size == 0 ? 0 : err;
}

int ilx_root_close(const char *name) {
    if (!booted)
        return _ENODEV;
    int err = 0;
    AS_KERNEL({
        struct root *root = root_named(name);
        if (root != NULL)
            err = root_close(root);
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
    IN_ROOT(root, err, {
        char point[MAX_PATH];
        err = real_folder(path, point);
        // In a copy of the namespace, over a folder that every root has: nobody else sees it.
        struct nsproxy *set = err == 0 ? new_namespaces(host->nsproxy, CLONE_NEWNS_, &err) : NULL;
        struct root copy = {.outside = set, .fs = set != NULL ? folders_in(set) : NULL};
        if (set != NULL && copy.fs == NULL)
            err = _ENOMEM;
        if (err == 0) {
            struct outside was = enter(&copy);
            err = mount_made(mount_make(&dbfs, store, "/sys", "", 0), "", NULL);
            if (err == 0) {
                err = copy_tree(point, "/sys", 0);
                lock(&mounts_lock);
                int closed = do_umount("/sys");
                unlock(&mounts_lock);
                if (err == 0)
                    err = closed;
            }
            leave(was);
        }
        if (copy.fs != NULL)
            fs_info_release(copy.fs);
        if (set != NULL)
            nsproxy_release(set);
    });
    return err;
}

int ilx_volume_open(const char *root, const char *path, const char *store) {
    if (!booted)
        return _ENODEV;
    int err;
    IN_ROOT(root, err, {
        char point[MAX_PATH];
        struct mount *kept = NULL;
        err = real_folder(path, point);
        if (err == 0)
            err = point[0] == '\0' || strcmp(point, "/") == 0 ? _EINVAL : mount_on(&dbfs, store, point, "", "escape", 0, &kept);
        if (kept != NULL)
            keep_store(root_, kept);
    });
    return err;
}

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

// The caller, a new process, becomes the first one of a container: in the control group, in the namespaces of the root and in new
// ones for the rest. (This is what any app needs that links the kernel: it may go there.)
static int enter_container(struct cgroup *group, struct root *root) {
    struct task *task = current;
    struct mm *memory = NULL;
    lock(&pids_lock);
    int err = cgroup_attach(task->group, group, &memory);
    unlock(&pids_lock);
    if (memory != NULL)
        cgroup_mem_move(memory, group);
    if (err < 0)
        return err;

    struct nsproxy *old = task->nsproxy;
    task->nsproxy = root->inside;
    err = nsproxy_fork(task, CLONE_NEWPID_ | CLONE_NEWNET_ | CLONE_NEWUTS_ | CLONE_NEWIPC_ | CLONE_NEWCGROUP_);
    if (err < 0) {
        task->nsproxy = old;
        return err;
    }
    nsproxy_release(old);
    user_ns_entered(task);
    net_ns_let_out((struct net_ns *) task->nsproxy->ns[NS_NET]);
    // (Not the device's, which may be its owner's name.)
    strcpy(((struct uts_ns *) task->nsproxy->ns[NS_UTS])->hostname, "localhost");
    lock(&pids_lock);
    err = pid_ns_join(task, (struct pid_ns *) task->nsproxy->ns[NS_PID]);
    unlock(&pids_lock);
    if (err < 0)
        return err;

    struct fs_info *fs = fs_info_copy(root->fs);
    if (fs == NULL)
        return _ENOMEM;
    lock(&task->general_lock);
    struct fs_info *was = task->fs;
    task->fs = fs;
    unlock(&task->general_lock);
    fs_info_release(was);
    // The processes that are seen there are those of who mounts it.
    lock(&mounts_lock);
    if (place_of("/proc") != NULL)
        do_umount("/proc");
    unlock(&mounts_lock);
    return mount_made(mount_make(&procfs, "proc", "/proc", "", 0), "", NULL);
}

int ilx_start(int container, unsigned flags, const char *root, const char *workdir,
              const char *const *argv, const char *const *envp, int stdout_fd, int stderr_fd) {
    if (!booted)
        return _ENODEV;
    if (container <= 0 || container > ILX_MAX_CONTAINERS || argv == NULL || argv[0] == NULL)
        return _EINVAL;
    static char argv_buf[ARGV_MAX], envp_buf[ARGV_MAX];
    struct container *own = &containers[container];
    int result;
    IN_ROOT(root, result, {
        size_t argc, envc;
        struct statbuf st;
        result = 0;
        // Its /proc shows the processes of one.
        pthread_mutex_lock(&reap_lock);
        for (int c = 1; c <= ILX_MAX_CONTAINERS; c++) {
            if (containers[c].root == root_ && containers[c].pid != 0)
                result = _EBUSY;
        }
        pthread_mutex_unlock(&reap_lock);
        if (result < 0)
            ;
        else if (pack(argv, argv_buf, sizeof(argv_buf), &argc) == 0 || pack(envp, envp_buf, sizeof(envp_buf), &envc) == 0)
            result = _E2BIG;
        else if ((result = generic_statat(AT_PWD, argv[0], &st, true)) == 0 && S_ISDIR(st.mode))
            result = _EACCES;
        if (result == 0 && own->group == NULL) {
            char number[16];
            snprintf(number, sizeof(number), "%d", container);
            result = cgroup_make(all_groups, number, &own->group);
        }
        if (result == 0) {
            __atomic_store_n(&own->net, flags, __ATOMIC_RELAXED);
            furnish_video(video_has_codecs() && flags & ILX_VIDEO);
            result = become_new_init_child();
        }
        if (result == 0) {
            struct task *task = current;
            // As anywhere on Linux. It is also what glibc gives each thread, and all of that counts as memory in use.
            task->group->limits[RLIMIT_STACK_].cur = 8 << 20;
            task->files->files[0] = host_fd(open("/dev/null", O_RDONLY | O_CLOEXEC));
            task->files->files[1] = host_fd(platform_dup_host_fd(stdout_fd));
            task->files->files[2] = host_fd(platform_dup_host_fd(stderr_fd));
            result = enter_container(own->group, root_);
            if (result == 0) {
                struct fd *pwd = generic_open(workdir != NULL ? workdir : "/", O_RDONLY_ | O_DIRECTORY_, 0);
                if (!IS_ERR(pwd))
                    fs_chdir(task->fs, pwd);
                pthread_mutex_lock(&reap_lock);
                struct net_ns *before = own->network;
                own->network = (struct net_ns *) ns_retain(task->nsproxy->ns[NS_NET]);
                own->root = root_;
                pthread_mutex_unlock(&reap_lock);
                if (before != NULL)
                    ns_release(&before->ns);
                // The path is resolved in the new root.
                result = do_execve(argv[0], argc, argv_buf, envp_buf);
            }
            if (result == 0) {
                pthread_mutex_lock(&reap_lock);
                own->pid = task->pid;
                pthread_cond_broadcast(&reap_cond);
                pthread_mutex_unlock(&reap_lock);
                result = task->pid;
                (void) !task_start(task);
            } else {
                // It never ran. Whatever it holds goes the way of all that ended.
                pthread_t thread;
                pthread_create(&thread, NULL, give_up, task);
                pthread_detach(thread);
            }
        }
        current = host;
    });
    return result;
}

int ilx_connect(int container, uint32_t port) {
    if (!booted || container <= 0 || container > ILX_MAX_CONTAINERS)
        return _ENODEV;
    pthread_mutex_lock(&reap_lock);
    struct net_ns *network = containers[container].network;
    if (network != NULL)
        ns_retain(&network->ns);
    pthread_mutex_unlock(&reap_lock);
    if (network == NULL)
        return _ECONNREFUSED;
    int fd = vsock_connect(network, port);
    ns_release(&network->ns);
    return fd;
}

// Calls `each` with every process of the container, with pids_lock. Returns how many there are.
static int each_process(int container, bool with_ending, void (*each)(struct task *leader, int signal), int signal) {
    int count = 0;
    lock(&pids_lock);
    for (int i = 2; i < MAX_PID; i++) {
        struct task *task = pid_get_task(i);
        if (task == NULL || task->group == NULL || task->group->leader != task || task->zombie || (task->exiting && !with_ending))
            continue;
        struct cgroup *group = cgroup_of(task);
        bool is_its = group != NULL && container_of_group(group) == container;
        if (group != NULL)
            cgroup_release(group);
        if (!is_its)
            continue;
        if (each != NULL)
            each(task, signal);
        count++;
    }
    unlock(&pids_lock);
    return count;
}

// The first process of a namespace does not get a signal that it has no handler for, as on Linux. Nobody but the app is above it,
// and what would have ended any other process ends it, too.
static void end_or_tell(struct task *task, int signal) {
    if (pid_ns_is_init(task) && (signal == SIGTERM_ || signal == SIGINT_ || signal == SIGHUP_ || signal == SIGQUIT_)) {
        lock(&task->sighand->lock);
        bool has_none = task->sighand->action[signal].handler == SIG_DFL_;
        unlock(&task->sighand->lock);
        if (has_none)
            signal = SIGKILL_;
    }
    deliver_signal(task, signal, SIGINFO_NIL);
}

int ilx_signal(int container, int signal) { return booted ? each_process(container, false, end_or_tell, signal) : 0; }
int ilx_count(int container) { return booted ? each_process(container, true, NULL, 0) : 0; }

int ilx_sockets_resume(int *failed) {
    if (failed != NULL)
        *failed = 0;
    if (!booted)
        return 0;
    return sockrestart_on_resume(failed);
}
