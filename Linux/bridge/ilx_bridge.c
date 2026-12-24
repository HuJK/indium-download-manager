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
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#include "kernel/calls.h"
#include "kernel/errno.h"
#include "kernel/fs.h"
#include "kernel/init.h"
#include "kernel/signal.h"
#include "kernel/task.h"
#include "fs/dev.h"
#include "fs/devices.h"
#include "fs/fake-db.h"
#include "fs/fd.h"
#include "fs/path.h"
#include "fs/real.h"
#include "fs/sock.h"
#include "fs/stat.h"

#include "../include/indium_linux.h"

// From kernel/exit.c, which keeps them to itself.
int do_wait(int idtype, pid_t_ id, struct siginfo_ *info, struct rusage_ *rusage, int options);
#define ILX_WEXITED (1 << 2)
#define ILX_WALL (1 << 30)
#define ILX_P_ALL 0

static pthread_mutex_t bridge_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t reap_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t reap_cond = PTHREAD_COND_INITIALIZER;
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

static int create_fakefs(const char *fs_dir) {
    char path[PATH_MAX];
    if (mkdir(fs_dir, 0755) < 0 && errno != EEXIST)
        return -errno;
    snprintf(path, sizeof(path), "%s/data", fs_dir);
    if (mkdir(path, 0755) < 0 && errno != EEXIST)
        return -errno;
    snprintf(path, sizeof(path), "%s/meta.db", fs_dir);
    struct stat st;
    if (stat(path, &st) == 0)
        return 0;
    // The schema fakefsify writes (tools/fakefs.c); mounting migrates it to the current version.
    sqlite3 *db;
    if (sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL) != SQLITE_OK)
        return _EIO;
    struct ish_stat root = {.mode = S_IFDIR | 0755};
    int ok = sqlite3_exec(db,
        "pragma journal_mode=wal;"
        "begin;"
        "create table meta (id integer unique default 0, db_inode integer);"
        "insert into meta (db_inode) values (0);"
        "create table stats (inode integer primary key, stat blob);"
        "create table paths (path blob primary key, inode integer references stats(inode));"
        "create index inode_to_path on paths (inode, path);"
        "pragma user_version=3;", NULL, NULL, NULL) == SQLITE_OK;
    sqlite3_stmt *stmt = NULL;
    if (ok && sqlite3_prepare_v2(db, "insert into stats (stat) values (?)", -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_blob(stmt, 1, &root, sizeof(root), SQLITE_TRANSIENT);
        ok = sqlite3_step(stmt) == SQLITE_DONE;
        sqlite3_finalize(stmt);
    } else {
        ok = 0;
    }
    if (ok && sqlite3_prepare_v2(db, "insert into paths values (?, ?)", -1, &stmt, NULL) == SQLITE_OK) {
        sqlite3_bind_blob(stmt, 1, "", 0, SQLITE_TRANSIENT);
        sqlite3_bind_int64(stmt, 2, sqlite3_last_insert_rowid(db));
        ok = sqlite3_step(stmt) == SQLITE_DONE;
        sqlite3_finalize(stmt);
    } else {
        ok = 0;
    }
    ok = ok && sqlite3_exec(db, "commit", NULL, NULL, NULL) == SQLITE_OK;
    sqlite3_close(db);
    if (!ok) {
        unlink(path);
        return _EIO;
    }
    return 0;
}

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

static void *reaper(void *unused) {
    (void) unused;
    current = first_task;
    for (;;) {
        struct siginfo_ info = {};
        int err = do_wait(ILX_P_ALL, 0, &info, NULL, ILX_WEXITED | ILX_WALL);
        if (err == _ECHILD) {
            // No children: wait for the next start.
            pthread_mutex_lock(&reap_lock);
            struct timespec until;
            clock_gettime(CLOCK_REALTIME, &until);
            until.tv_sec += 1;
            pthread_cond_timedwait(&reap_cond, &reap_lock, &until);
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

int ilx_boot(const char *fs_dir, const char *tmp_dir, ilx_exit_fn on_exit, void *context) {
    pthread_mutex_lock(&bridge_lock);
    if (booted) {
        pthread_mutex_unlock(&bridge_lock);
        return 0;
    }
    int err = create_fakefs(fs_dir);
    if (err < 0)
        goto out;
    char data[PATH_MAX];
    snprintf(data, sizeof(data), "%s/data", fs_dir);
    err = mount_root(&fakefs, data);
    if (err < 0)
        goto out;
    struct task *saved = current;
    err = become_first_process();
    if (err < 0)
        goto out;
    first_task = current;
    first_task->thread = pthread_self();
    generic_setattrat(AT_PWD, "/", make_attr(mode, S_IFDIR | 0755), false);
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

// "a/./b" under `dir` -> "dir/a/b"; false for "..", or when too long.
static int join_safe(const char *dir, const char *path, char *out, size_t size) {
    size_t n = strlen(dir);
    if (n + 1 >= size)
        return 0;
    memcpy(out, dir, n);
    while (n > 1 && out[n - 1] == '/')
        n--;
    out[n] = '\0';
    const char *p = path;
    while (*p) {
        while (*p == '/')
            p++;
        if (!*p)
            break;
        const char *end = strchr(p, '/');
        size_t len = end ? (size_t) (end - p) : strlen(p);
        if (len == 1 && p[0] == '.') {
            p += len;
            continue;
        }
        if (len == 2 && p[0] == '.' && p[1] == '.')
            return 0;
        if (n + 1 + len + 1 >= size)
            return 0;
        out[n++] = '/';
        memcpy(out + n, p, len);
        n += len;
        out[n] = '\0';
        p += len;
    }
    return 1;
}

// Whether a folder between `dir` and the last part of `path` (a path inside `dir`) is a symbolic
// link. An archive could otherwise make a link to somewhere else (another container's root, a
// mounted host folder) and then write through it.
static bool through_link(const char *dir, const char *path) {
    char buf[MAX_PATH];
    snprintf(buf, sizeof(buf), "%s", path);
    size_t start = strlen(dir);
    char *last = strrchr(buf, '/');
    if (last == NULL || start >= strlen(buf))
        return false;
    for (char *p = buf + start + 1; p <= last; p++) {
        if (*p != '/')
            continue;
        *p = '\0';
        struct statbuf st;
        bool link = generic_statat(AT_PWD, buf, &st, false) == 0 && S_ISLNK(st.mode);
        *p = '/';
        if (link)
            return true;
    }
    return false;
}

static int mkdirs_locked(const char *path) {
    char buf[MAX_PATH];
    snprintf(buf, sizeof(buf), "%s", path);
    for (char *p = buf + 1; ; p++) {
        if (*p == '/' || *p == '\0') {
            char c = *p;
            *p = '\0';
            int err = generic_mkdirat(AT_PWD, buf, 0755);
            if (err < 0 && err != _EEXIST) {
                // A mount point answers for the filesystem on it: procfs, mounted at <root>/proc since the
                // container's first start, has no mkdir (EPERM). A directory that is there is all we want.
                struct statbuf st;
                if (generic_statat(AT_PWD, buf, &st, true) < 0 || !S_ISDIR(st.mode))
                    return err;
            }
            *p = c;
            if (c == '\0')
                break;
        }
    }
    return 0;
}

int ilx_mkdirs(const char *guest_dir) {
    if (!booted)
        return _ENODEV;
    int err;
    AS_KERNEL(err = mkdirs_locked(guest_dir));
    return err;
}

static int write_locked(const char *path, const void *data, size_t size, unsigned mode) {
    generic_unlinkat(AT_PWD, path);
    struct fd *fd = generic_open(path, O_WRONLY_ | O_CREAT_ | O_TRUNC_, mode);
    if (IS_ERR(fd))
        return PTR_ERR(fd);
    const char *p = data;
    int err = 0;
    while (size > 0) {
        ssize_t n = fd->ops->write(fd, p, size > (1 << 20) ? (1 << 20) : size);
        if (n <= 0) {
            err = n < 0 ? (int) n : _EIO;
            break;
        }
        p += n;
        size -= n;
    }
    fd_close(fd);
    return err;
}

int ilx_write_file(const char *guest_path, const void *data, size_t size, unsigned mode) {
    if (!booted)
        return _ENODEV;
    int err;
    AS_KERNEL(err = write_locked(guest_path, data, size, mode));
    return err;
}

static int mounted_at(const char *point);

static int remove_locked(const char *path, int depth) {
    if (depth > 64)
        return _ELOOP;
    struct statbuf st;
    int err = generic_statat(AT_PWD, path, &st, false);
    if (err < 0)
        return err == _ENOENT ? 0 : err;
    if (!S_ISDIR(st.mode))
        return generic_unlinkat(AT_PWD, path);
    lock(&mounts_lock);
    int is_mount = mounted_at(path);
    unlock(&mounts_lock);
    if (is_mount)
        return _EBUSY;
    struct fd *dir = generic_open(path, O_RDONLY_ | O_DIRECTORY_, 0);
    if (IS_ERR(dir))
        return PTR_ERR(dir);
    // Names first, then removal: removing while reading may skip entries.
    size_t count = 0, capacity = 0;
    char **names = NULL;
    struct dir_entry entry;
    while (dir->ops->readdir != NULL && dir->ops->readdir(dir, &entry) > 0) {
        if (strcmp(entry.name, ".") == 0 || strcmp(entry.name, "..") == 0)
            continue;
        if (count == capacity) {
            capacity = capacity ? capacity * 2 : 32;
            names = realloc(names, capacity * sizeof(*names));
        }
        names[count++] = strdup(entry.name);
    }
    fd_close(dir);
    err = 0;
    for (size_t i = 0; i < count; i++) {
        char child[MAX_PATH];
        if (err == 0 && snprintf(child, sizeof(child), "%s/%s", path, names[i]) < (int) sizeof(child))
            err = remove_locked(child, depth + 1);
        free(names[i]);
    }
    free(names);
    if (err < 0)
        return err;
    return generic_rmdirat(AT_PWD, path);
}


// Whether something is mounted at `point`. Hold mounts_lock.
static int mounted_at(const char *point) {
    struct mount *mount;
    list_for_each_entry(&mounts, mount, mounts) {
        if (strcmp(mount->point, point) == 0)
            return 1;
    }
    return 0;
}

// Unmounts everything at `dir` and under it, deepest first (the list is longest point first):
// removing a tree must never reach into a host folder shown there.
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
        if (found == NULL)
            break;
        int e = mount_remove(found);
        if (e < 0) {
            err = e;
            break;
        }
    }
    unlock(&mounts_lock);
    return err;
}

int ilx_remove_tree(const char *guest_dir) {
    if (!booted)
        return _ENODEV;
    if (strcmp(guest_dir, "/") == 0 || guest_dir[0] != '/')
        return _EINVAL;
    int err;
    AS_KERNEL({
        err = unmount_under(guest_dir);
        if (err == 0)
            err = remove_locked(guest_dir, 0);
    });
    return err;
}

// The app's folders shown to a container: the app writes and moves files there too, by paths the
// container's program names. A symbolic link would be a real one and lead the app out of the folder,
// so none can be made; nor fifos and devices, which would keep the app waiting.
static int shared_symlink(struct mount *UNUSED(mount), const char *UNUSED(target), const char *UNUSED(link)) {
    return _EPERM;
}

static int shared_mknod(struct mount *mount, const char *path, mode_t_ mode, dev_t_ dev) {
    if ((mode & S_IFMT) != 0 && !S_ISREG(mode))
        return _EPERM;
    return realfs.mknod(mount, path, mode, dev);
}

static struct fs_ops shared_folder; // `realfs` without these

int ilx_mount(const char *host_dir, const char *guest_dir) {
    if (!booted)
        return _ENODEV;
    int err;
    AS_KERNEL({
        err = mkdirs_locked(guest_dir);
        if (err == 0) {
            lock(&mounts_lock);
            if (shared_folder.name == NULL) {
                shared_folder = realfs;
                shared_folder.symlink = shared_symlink;
                shared_folder.mknod = shared_mknod;
            }
            err = mounted_at(guest_dir) ? _EBUSY : do_mount(&shared_folder, host_dir, guest_dir, "", 0);
            unlock(&mounts_lock);
        }
    });
    return err;
}

int ilx_mount_moved(const char *host_dir, const char *guest_dir) {
    if (!booted)
        return _ENODEV;
    // As realfs_mount names it: the path that descriptors in it are found under.
    char *source = realpath(host_dir, NULL);
    if (source == NULL)
        return errno_map();
    int err = _ENOENT;
    AS_KERNEL({
        lock(&mounts_lock);
        struct mount *mount;
        list_for_each_entry(&mounts, mount, mounts) {
            if (strcmp(mount->point, guest_dir) == 0 && mount->fs == &shared_folder) {
                // The old name is left: a path may be made from it right now.
                mount->source = source;
                source = NULL;
                err = 0;
                break;
            }
        }
        unlock(&mounts_lock);
    });
    free(source);
    return err;
}

int ilx_umount(const char *guest_dir) {
    if (!booted)
        return _ENODEV;
    int err;
    AS_KERNEL({
        lock(&mounts_lock);
        err = do_umount(guest_dir);
        unlock(&mounts_lock);
    });
    return err;
}

// MARK: Tar

struct tar_reader {
    gzFile file;
    char *error;
    size_t error_size;
};

static int tar_read(struct tar_reader *r, void *buf, size_t size) {
    char *p = buf;
    while (size > 0) {
        int n = gzread(r->file, p, size > (1 << 30) ? (1 << 30) : (unsigned) size);
        if (n <= 0)
            return 0;
        p += n;
        size -= n;
    }
    return 1;
}

static int tar_skip(struct tar_reader *r, uint64_t size) {
    char buf[65536];
    while (size > 0) {
        size_t n = size > sizeof(buf) ? sizeof(buf) : size;
        if (!tar_read(r, buf, n))
            return 0;
        size -= n;
    }
    return 1;
}

static uint64_t tar_number(const char *field, size_t size) {
    // Base-256 for values too big for octal.
    if ((unsigned char) field[0] & 0x80) {
        uint64_t v = (unsigned char) field[0] & 0x7f;
        for (size_t i = 1; i < size; i++)
            v = (v << 8) | (unsigned char) field[i];
        return v;
    }
    uint64_t v = 0;
    size_t i = 0;
    while (i < size && (field[i] == ' ' || field[i] == '\0'))
        i++;
    for (; i < size && field[i] >= '0' && field[i] <= '7'; i++)
        v = v * 8 + (field[i] - '0');
    return v;
}

static char *tar_read_string(struct tar_reader *r, uint64_t size) {
    if (size > (1 << 20))
        return NULL;
    size_t padded = (size + 511) & ~511ULL;
    char *s = malloc(padded + 1);
    if (s == NULL || !tar_read(r, s, padded)) {
        free(s);
        return NULL;
    }
    s[size] = '\0';
    return s;
}

struct tar_entry {
    char path[MAX_PATH];
    char link[MAX_PATH];
    uint64_t size;
    unsigned mode, uid, gid;
    int64_t mtime;
    char type;
};

static void pax_apply(const char *records, size_t size, struct tar_entry *e, int *has_path, int *has_link) {
    const char *p = records, *end = records + size;
    while (p < end) {
        char *after;
        unsigned long len = strtoul(p, &after, 10);
        if (len == 0 || after >= end || *after != ' ' || p + len > end)
            break;
        const char *kv = after + 1, *rec_end = p + len - 1;  // without the newline
        const char *eq = memchr(kv, '=', rec_end - kv);
        if (eq != NULL) {
            size_t klen = eq - kv, vlen = rec_end - eq - 1;
            const char *v = eq + 1;
            if (klen == 4 && memcmp(kv, "path", 4) == 0 && vlen < sizeof(e->path)) {
                memcpy(e->path, v, vlen);
                e->path[vlen] = '\0';
                *has_path = 1;
            } else if (klen == 8 && memcmp(kv, "linkpath", 8) == 0 && vlen < sizeof(e->link)) {
                memcpy(e->link, v, vlen);
                e->link[vlen] = '\0';
                *has_link = 1;
            } else if (klen == 4 && memcmp(kv, "size", 4) == 0) {
                e->size = strtoull(v, NULL, 10);
            } else if (klen == 5 && memcmp(kv, "mtime", 5) == 0) {
                e->mtime = strtoll(v, NULL, 10);
            } else if (klen == 3 && memcmp(kv, "uid", 3) == 0) {
                e->uid = (unsigned) strtoul(v, NULL, 10);
            } else if (klen == 3 && memcmp(kv, "gid", 3) == 0) {
                e->gid = (unsigned) strtoul(v, NULL, 10);
            }
        }
        p += len;
    }
}

static int import_entry(struct tar_reader *r, const char *dir, struct tar_entry *e) {
    char path[MAX_PATH];
    if (!join_safe(dir, e->path, path, sizeof(path))) {
        snprintf(r->error, r->error_size, "skipped %s: outside the folder", e->path);
        return tar_skip(r, (e->size + 511) & ~511ULL) ? 0 : _EIO;
    }
    if (through_link(dir, path)) {
        snprintf(r->error, r->error_size, "skipped %s: inside a symbolic link", e->path);
        return tar_skip(r, (e->size + 511) & ~511ULL) ? 0 : _EIO;
    }
    // Archives may leave out the folders above an entry.
    char *slash = strrchr(path, '/');
    if (slash != NULL && slash != path) {
        *slash = '\0';
        mkdirs_locked(path);
        *slash = '/';
    }
    int err = 0;
    switch (e->type) {
    case '5':
        err = generic_mkdirat(AT_PWD, path, e->mode & 07777);
        if (err == _EEXIST)
            err = 0;
        break;
    case '2':
        generic_unlinkat(AT_PWD, path);
        err = generic_symlinkat(e->link, AT_PWD, path);
        break;
    case '1': {
        char target[MAX_PATH];
        if (!join_safe(dir, e->link, target, sizeof(target)) || through_link(dir, target))
            return 0;
        generic_unlinkat(AT_PWD, path);
        return generic_linkat(AT_PWD, target, AT_PWD, path);
    }
    case '0': case '\0': case '7': {
        generic_unlinkat(AT_PWD, path);
        struct fd *fd = generic_open(path, O_WRONLY_ | O_CREAT_ | O_TRUNC_, 0600);
        if (IS_ERR(fd))
            return PTR_ERR(fd);
        char buf[65536];
        uint64_t left = (e->size + 511) & ~511ULL, data = e->size;
        while (left > 0) {
            size_t n = left > sizeof(buf) ? sizeof(buf) : left;
            if (!tar_read(r, buf, n)) {
                fd_close(fd);
                return _EIO;
            }
            size_t keep = data > n ? n : data;
            if (keep > 0 && fd->ops->write(fd, buf, keep) != (ssize_t) keep) {
                fd_close(fd);
                return _EIO;
            }
            data -= keep;
            left -= n;
        }
        fd_close(fd);
        break;
    }
    default:
        // Devices, fifos and the rest: not in a container's image.
        return tar_skip(r, (e->size + 511) & ~511ULL) ? 0 : _EIO;
    }
    if (err < 0)
        return err;
    generic_setattrat(AT_PWD, path, make_attr(uid, e->uid), false);
    generic_setattrat(AT_PWD, path, make_attr(gid, e->gid), false);
    if (e->type != '2')
        generic_setattrat(AT_PWD, path, make_attr(mode, e->mode & 07777), false);
    struct timespec t = {.tv_sec = e->mtime};
    generic_utime(AT_PWD, path, t, t, false);
    return 0;
}

static int import_locked(const char *archive, const char *dir, char *error, size_t error_size) {
    struct tar_reader r = {.error = error, .error_size = error_size};
    r.file = gzopen(archive, "rb");
    if (r.file == NULL)
        return -errno ? -errno : _ENOENT;
    gzbuffer(r.file, 1 << 17);
    int err = mkdirs_locked(dir);
    char long_path[MAX_PATH] = "", long_link[MAX_PATH] = "";
    int has_long_path = 0, has_long_link = 0;
    struct tar_entry pax = {};
    int has_pax_path = 0, has_pax_link = 0, has_pax = 0;
    unsigned char block[512];
    while (err == 0) {
        if (!tar_read(&r, block, sizeof(block))) {
            err = _EIO;
            snprintf(error, error_size, "the archive ends early");
            break;
        }
        int zero = 1;
        for (int i = 0; i < 512; i++) {
            if (block[i]) {
                zero = 0;
                break;
            }
        }
        if (zero)
            break;
        unsigned sum = 0;
        for (int i = 0; i < 512; i++)
            sum += (i >= 148 && i < 156) ? ' ' : block[i];
        if (sum != tar_number((char *) block + 148, 8)) {
            err = _EINVAL;
            snprintf(error, error_size, "not a tar archive");
            break;
        }
        struct tar_entry e = {};
        e.type = block[156];
        e.size = tar_number((char *) block + 124, 12);
        e.mode = (unsigned) tar_number((char *) block + 100, 8);
        e.uid = (unsigned) tar_number((char *) block + 108, 8);
        e.gid = (unsigned) tar_number((char *) block + 116, 8);
        e.mtime = (int64_t) tar_number((char *) block + 136, 12);
        char name[101], prefix[156], link[101];
        memcpy(name, block, 100); name[100] = '\0';
        memcpy(link, block + 157, 100); link[100] = '\0';
        prefix[0] = '\0';
        if (memcmp(block + 257, "ustar", 5) == 0) {
            memcpy(prefix, block + 345, 155);
            prefix[155] = '\0';
        }
        if (prefix[0])
            snprintf(e.path, sizeof(e.path), "%s/%s", prefix, name);
        else
            snprintf(e.path, sizeof(e.path), "%s", name);
        snprintf(e.link, sizeof(e.link), "%s", link);

        if (e.type == 'L' || e.type == 'K' || e.type == 'x' || e.type == 'g') {
            char *s = tar_read_string(&r, e.size);
            if (s == NULL) {
                err = _EIO;
                snprintf(error, error_size, "bad extended header");
                break;
            }
            if (e.type == 'L') {
                snprintf(long_path, sizeof(long_path), "%s", s);
                has_long_path = 1;
            } else if (e.type == 'K') {
                snprintf(long_link, sizeof(long_link), "%s", s);
                has_long_link = 1;
            } else if (e.type == 'x') {
                pax = (struct tar_entry) {.mtime = -1};
                pax.uid = pax.gid = (unsigned) -1;
                pax.size = (uint64_t) -1;
                has_pax = 1;
                pax_apply(s, e.size, &pax, &has_pax_path, &has_pax_link);
            }
            free(s);
            continue;
        }
        if (has_long_path) snprintf(e.path, sizeof(e.path), "%s", long_path);
        if (has_long_link) snprintf(e.link, sizeof(e.link), "%s", long_link);
        if (has_pax) {
            if (has_pax_path) snprintf(e.path, sizeof(e.path), "%s", pax.path);
            if (has_pax_link) snprintf(e.link, sizeof(e.link), "%s", pax.link);
            if (pax.size != (uint64_t) -1) e.size = pax.size;
            if (pax.mtime != -1) e.mtime = pax.mtime;
            if (pax.uid != (unsigned) -1) e.uid = pax.uid;
            if (pax.gid != (unsigned) -1) e.gid = pax.gid;
        }
        has_long_path = has_long_link = has_pax = has_pax_path = has_pax_link = 0;
        err = import_entry(&r, dir, &e);
        if (err < 0 && error[0] == '\0')
            snprintf(error, error_size, "%s: error %d", e.path, err);
    }
    gzclose(r.file);
    return err;
}


// MARK: Zip

static uint32_t le32(const unsigned char *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t) p[3] << 24; }
static uint16_t le16(const unsigned char *p) { return p[0] | p[1] << 8; }

// A zip archive (stored or deflated entries; no zip64), read whole: overlays are small.
static int import_zip_locked(const char *archive, const char *dir, char *error, size_t error_size) {
    FILE *f = fopen(archive, "rb");
    if (f == NULL)
        return -errno;
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    if (size < 22 || size > (256L << 20)) {
        fclose(f);
        snprintf(error, error_size, "the zip archive is empty or over 256 MB");
        return _EFBIG;
    }
    unsigned char *zip = malloc(size);
    fseek(f, 0, SEEK_SET);
    size_t got = zip != NULL ? fread(zip, 1, size, f) : 0;
    fclose(f);
    if (got != (size_t) size) {
        free(zip);
        return _EIO;
    }
    int err = mkdirs_locked(dir);
    long eocd = -1;
    for (long i = size - 22; i >= 0 && i >= size - 22 - 65535; i--) {
        if (le32(zip + i) == 0x06054b50) {
            eocd = i;
            break;
        }
    }
    if (eocd < 0) {
        snprintf(error, error_size, "not a zip archive");
        free(zip);
        return _EINVAL;
    }
    unsigned entries = le16(zip + eocd + 10);
    uint32_t cd = le32(zip + eocd + 16);
    for (unsigned n = 0; err == 0 && n < entries; n++) {
        if ((long) cd + 46 > size || le32(zip + cd) != 0x02014b50) {
            snprintf(error, error_size, "bad zip directory");
            err = _EINVAL;
            break;
        }
        const unsigned char *h = zip + cd;
        unsigned made_by = le16(h + 4) >> 8, method = le16(h + 10);
        uint32_t csize = le32(h + 20), usize = le32(h + 24), attrs = le32(h + 38), local = le32(h + 42);
        unsigned name_len = le16(h + 28), extra_len = le16(h + 30), comment_len = le16(h + 32);
        char name[MAX_PATH];
        if (name_len >= sizeof(name) || (long) cd + 46 + name_len > size) {
            err = _ENAMETOOLONG;
            break;
        }
        memcpy(name, h + 46, name_len);
        name[name_len] = '\0';
        cd += 46 + name_len + extra_len + comment_len;
        if (csize == 0xffffffff || usize == 0xffffffff || (long) local + 30 > size || le32(zip + local) != 0x04034b50) {
            snprintf(error, error_size, "%s: zip64 or a bad entry", name);
            err = _EINVAL;
            break;
        }
        long data = local + 30 + le16(zip + local + 26) + le16(zip + local + 28);
        if (data + (long) csize > size) {
            err = _EINVAL;
            break;
        }
        unsigned mode = (made_by == 3) ? attrs >> 16 : 0;
        int is_dir = name_len > 0 && name[name_len - 1] == '/';
        if (mode == 0)
            mode = is_dir ? (S_IFDIR | 0755) : (S_IFREG | 0644);
        char path[MAX_PATH];
        if (!join_safe(dir, name, path, sizeof(path))) {
            snprintf(error, error_size, "skipped %s: outside the folder", name);
            continue;
        }
        if (through_link(dir, path)) {
            snprintf(error, error_size, "skipped %s: inside a symbolic link", name);
            continue;
        }
        unsigned char *content = NULL;
        if (!S_ISDIR(mode) && !is_dir) {
            content = malloc(usize + 1);
            if (content == NULL) {
                err = _ENOMEM;
                break;
            }
            if (method == 0 && csize == usize) {
                memcpy(content, zip + data, usize);
            } else if (method == 8) {
                z_stream z = {0};
                z.next_in = zip + data;
                z.avail_in = csize;
                z.next_out = content;
                z.avail_out = usize;
                if (inflateInit2(&z, -MAX_WBITS) != Z_OK || inflate(&z, Z_FINISH) != Z_STREAM_END || z.total_out != usize)
                    err = _EINVAL;
                inflateEnd(&z);
            } else {
                err = _EINVAL;
            }
            if (err < 0) {
                snprintf(error, error_size, "%s: unsupported or broken data", name);
                free(content);
                break;
            }
        }
        if (S_ISDIR(mode) || is_dir) {
            err = mkdirs_locked(path);
            if (err == 0)
                generic_setattrat(AT_PWD, path, make_attr(mode, mode & 07777), false);
        } else if (S_ISLNK(mode)) {
            content[usize] = '\0';
            generic_unlinkat(AT_PWD, path);
            err = generic_symlinkat((char *) content, AT_PWD, path);
        } else if (S_ISREG(mode)) {
            char *slash = strrchr(path, '/');
            if (slash != NULL && slash != path) {
                *slash = '\0';
                mkdirs_locked(path);
                *slash = '/';
            }
            err = write_locked(path, content, usize, mode & 07777);
            if (err == 0)
                generic_setattrat(AT_PWD, path, make_attr(mode, mode & 07777), false);
        }
        free(content);
        if (err < 0 && error[0] == '\0')
            snprintf(error, error_size, "%s: error %d", name, err);
    }
    free(zip);
    return err;
}

int ilx_import_archive(const char *archive, const char *guest_dir, char *error, size_t error_size) {
    char unused[2];
    if (error == NULL || error_size == 0) {
        error = unused;
        error_size = sizeof(unused);
    }
    error[0] = '\0';
    if (!booted)
        return _ENODEV;
    // A zip starts with a local file header.
    unsigned char magic[4] = {0};
    FILE *f = fopen(archive, "rb");
    if (f == NULL)
        return -errno;
    size_t got = fread(magic, 1, sizeof(magic), f);
    fclose(f);
    int is_zip = got == 4 && le32(magic) == 0x04034b50;
    int err;
    AS_KERNEL(err = is_zip ? import_zip_locked(archive, guest_dir, error, error_size)
                           : import_locked(archive, guest_dir, error, error_size));
    return err;
}

// MARK: Containers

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

int ilx_prepare_root(const char *root) {
    if (!booted)
        return _ENODEV;
    char resolv[1024];
    host_resolv_conf(resolv, sizeof(resolv));
    // Without one, resolvers ask 127.0.0.1, which is the container's own. An address for documentation.
    if (resolv[0] == '\0' && __atomic_load_n(&name_server, __ATOMIC_ACQUIRE))
        strcpy(resolv, "nameserver 192.0.2.53\n");
    int err;
    AS_KERNEL({
        char path[MAX_PATH];
        static const struct { const char *name; int minor; } nodes[] = {
            {"null", DEV_NULL_MINOR}, {"zero", DEV_ZERO_MINOR}, {"full", DEV_FULL_MINOR},
            {"random", DEV_RANDOM_MINOR}, {"urandom", DEV_URANDOM_MINOR},
        };
        snprintf(path, sizeof(path), "%s/dev", root);
        err = mkdirs_locked(path);
        for (size_t i = 0; err == 0 && i < sizeof(nodes) / sizeof(nodes[0]); i++) {
            snprintf(path, sizeof(path), "%s/dev/%s", root, nodes[i].name);
            int e = generic_mknodat(AT_PWD, path, S_IFCHR | 0666, dev_make(MEM_MAJOR, nodes[i].minor));
            if (e < 0 && e != _EEXIST)
                err = e;
        }
        if (err == 0) {
            snprintf(path, sizeof(path), "%s/tmp", root);
            err = mkdirs_locked(path);
            generic_setattrat(AT_PWD, path, make_attr(mode, 01777), false);
        }
        if (err == 0) {
            snprintf(path, sizeof(path), "%s/proc", root);
            err = mkdirs_locked(path);
            if (err == 0) {
                lock(&mounts_lock);
                if (!mounted_at(path))
                    err = do_mount(&procfs, "proc", path, "", 0);
                unlock(&mounts_lock);
            }
        }
        if (err == 0 && resolv[0]) {
            snprintf(path, sizeof(path), "%s/etc", root);
            mkdirs_locked(path);
            snprintf(path, sizeof(path), "%s/etc/resolv.conf", root);
            err = write_locked(path, resolv, strlen(resolv), 0644);
        }
    });
    return err;
}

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

int ilx_start(int container, unsigned net_flags, const char *root, const char *workdir,
              const char *const *argv, const char *const *envp, int stdout_fd, int stderr_fd) {
    if (!booted)
        return _ENODEV;
    if (container <= 0 || container > ILX_MAX_CONTAINERS || argv == NULL || argv[0] == NULL)
        return _EINVAL;
    static char argv_buf[ARGV_MAX], envp_buf[ARGV_MAX];
    int result;
    AS_KERNEL({
        size_t argc, envc;
        char exe[MAX_PATH];
        struct statbuf st;
        result = 0;
        if (pack(argv, argv_buf, sizeof(argv_buf), &argc) == 0 || pack(envp, envp_buf, sizeof(envp_buf), &envc) == 0)
            result = _E2BIG;
        else if (!join_safe(root, argv[0], exe, sizeof(exe)))
            result = _EINVAL;
        // Not followed: an absolute link means a path in the new root, which execve resolves.
        else if ((result = generic_statat(AT_PWD, exe, &st, false)) == 0 && S_ISDIR(st.mode))
            result = _EACCES;
        struct fd *root_fd = NULL, *pwd = NULL;
        if (result == 0) {
            root_fd = generic_open(root, O_RDONLY_ | O_DIRECTORY_, 0);
            if (IS_ERR(root_fd)) {
                result = PTR_ERR(root_fd);
                root_fd = NULL;
            }
        }
        if (result == 0) {
            char wd[MAX_PATH];
            if (workdir != NULL && join_safe(root, workdir, wd, sizeof(wd))) {
                pwd = generic_open(wd, O_RDONLY_ | O_DIRECTORY_, 0);
                if (IS_ERR(pwd))
                    pwd = NULL;
            }
            if (pwd == NULL)
                pwd = fd_retain(root_fd);
        }
        if (result == 0) {
            __atomic_store_n(&containers[container].net, net_flags, __ATOMIC_RELAXED);
            result = become_new_init_child();
        }
        if (result == 0) {
            struct task *task = current;
            task->container = container;
            lock(&task->fs->lock);
            fd_close(task->fs->root);
            fd_close(task->fs->pwd);
            task->fs->root = root_fd;
            task->fs->pwd = pwd;
            task->fs->chrooted = true;
            unlock(&task->fs->lock);
            root_fd = pwd = NULL;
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
                task_start(task);
                pthread_cond_signal(&reap_cond);
            }
        }
        if (root_fd != NULL)
            fd_close(root_fd);
        if (pwd != NULL)
            fd_close(pwd);
    });
    return result;
}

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
