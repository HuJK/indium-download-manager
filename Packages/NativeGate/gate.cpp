// See gate.h.

#include "gate.h"

#include <algorithm>
#include <atomic>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include <cerrno>
#include <cstdarg>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <netdb.h>
#include <netinet/in.h>
#include <set>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/event.h>
#endif

// The system's own function. Where this file's functions have the system's names in the same library
// (gate_replaces.cpp), it has to be asked for: they are hidden, so only the real one is found.
#ifdef INDIUM_GATE_REPLACES
#include <dlfcn.h>
#define SYS(name) ([] { static auto const real = reinterpret_cast<decltype(&::name)>(dlsym(RTLD_DEFAULT, #name)); return real; }())
#else
#define SYS(name) ::name
#endif

struct indium_gate_job {
    std::string folder;
    void *context;
    int open; // the folder itself: it may be given another place while the work goes on
};

namespace {

thread_local indium_gate_job *job = nullptr;

std::mutex mutex;
std::set<std::string> folders;
std::atomic<int (*)(int, int, sockaddr const *, int)> check{nullptr};
std::atomic<int (*)(char const *)> allows_name{nullptr};
std::atomic<void (*)(char const *, sockaddr const *)> found{nullptr};

std::string clean(char const *path) {
    std::string out;
    for (char const *c = path; *c; ++c)
        if (*c != '/' || out.empty() || out.back() != '/') out.push_back(*c);
    while (out.size() > 1 && out.back() == '/') out.pop_back();
    return out;
}

// Where a path is: the outermost folder that holds it, and the rest. An empty rest is the folder itself.
struct Place {
    std::string folder, rest;
    bool above = false; // a folder that was given is inside of it
};

bool find(char const *path, Place &place) {
    std::string const whole = clean(job && *path && *path != '/' ? (job->folder + '/' + path).c_str() : path);
    std::set<std::string> held;
    {
        std::lock_guard<std::mutex> lock(mutex);
        held = job ? std::set<std::string>{job->folder} : folders;
    }
    for (auto const &folder : held) { // in order: the outer one comes first
        if (whole == folder || (whole.size() > folder.size() && whole.compare(0, folder.size(), folder) == 0 && whole[folder.size()] == '/')) {
            place.folder = folder;
            place.rest = whole.size() > folder.size() ? whole.substr(folder.size() + 1) : "";
            // ".." does not count as a name.
            for (std::size_t at = 0; at <= place.rest.size();) {
                std::size_t const end = std::min(place.rest.find('/', at), place.rest.size());
                if (place.rest.compare(at, end - at, "..") == 0) return false;
                at = end + 1;
            }
            return true;
        }
        if (folder.compare(0, whole.size(), whole) == 0 && (whole == "/" || folder[whole.size()] == '/')) {
            place.above = true;
            return true;
        }
    }
    return false;
}

// A folder that was given, open.
int root_of(Place const &place) {
    if (job) return SYS(fcntl)(job->open, F_DUPFD_CLOEXEC, 0);
    return SYS(open)(place.folder.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
}

// Opens what is in a folder; no part of the way may be a symbolic link.
int open_inside(int root, char const *path, int flags, mode_t mode = 0) {
#ifdef O_NOFOLLOW_ANY
    return SYS(openat)(root, path, flags | O_NOFOLLOW_ANY, mode);
#else
    // Elsewhere the kernel refuses one only as the last part: so one part after another, each from the one before.
    int folder = root;
    for (char const *end; (end = std::strchr(path, '/')); path = end + 1) {
        int const next = SYS(openat)(folder, std::string(path, end).c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        int const error = errno;
        if (folder != root) SYS(close)(folder);
        errno = error;
        if (next < 0) return -1;
        folder = next;
    }
    int const fd = SYS(openat)(folder, path, flags | O_NOFOLLOW, mode);
    int const error = errno;
    if (folder != root) SYS(close)(folder);
    errno = error;
    return fd;
#endif
}

// The folder a path's last part is in, open, with that part in `name`; -1 with errno.
int parent(char const *path, std::string &name) {
    Place place;
    if (!find(path, place) || place.above || place.rest.empty()) {
        errno = EPERM;
        return -1;
    }
    int const root = root_of(place);
    if (root < 0) return -1;
    auto const cut = place.rest.rfind('/');
    name = cut == std::string::npos ? place.rest : place.rest.substr(cut + 1);
    if (cut == std::string::npos) return root;
    int const folder = open_inside(root, place.rest.substr(0, cut).c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    int const error = errno;
    SYS(close)(root);
    errno = error;
    return folder;
}

// No program that the app starts has a socket of a library's: it would keep the port, or the connection, when the app has closed it.
int new_socket(int domain, int type, int protocol) {
#ifdef __linux__
    return SYS(socket)(domain, type | SOCK_CLOEXEC, protocol);
#else
    int const fd = SYS(socket)(domain, type, protocol);
    if (fd >= 0) SYS(fcntl)(fd, F_SETFD, FD_CLOEXEC);
    return fd;
#endif
}

int next_client(int fd, sockaddr *address, socklen_t *length) {
#ifdef __linux__
    return SYS(accept4)(fd, address, length, SOCK_CLOEXEC);
#else
    int const client = SYS(accept)(fd, address, length);
    if (client >= 0) SYS(fcntl)(client, F_SETFD, FD_CLOEXEC);
    return client;
#endif
}

int closing(int fd, int result) {
    int const error = errno;
    SYS(close)(fd);
    errno = error;
    return result;
}

} // namespace

extern "C" {

void indium_gate_allow_folder(char const *path) {
    if (!path || *path != '/') return;
    std::lock_guard<std::mutex> lock(mutex);
    folders.insert(clean(path));
}

indium_gate_job *indium_gate_enter(char const *folder, void *context) {
    std::string const path = clean(folder);
    return job = new indium_gate_job{path, context, SYS(open)(path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC)};
}

void indium_gate_leave(indium_gate_job *entered) {
    if (entered->open >= 0) SYS(close)(entered->open);
    if (job == entered) job = nullptr;
    delete entered;
}

void *indium_gate_context(void) { return job ? job->context : nullptr; }

void indium_gate_set(indium_gate_hooks hooks) {
    check.store(hooks.check, std::memory_order_release);
    allows_name.store(hooks.allows_name, std::memory_order_release);
    found.store(hooks.found, std::memory_order_release);
}

// MARK: Sockets the system takes back

} // extern "C"

namespace {

// What it takes to make a socket again.
struct Kept {
    int domain = 0, type = 0, protocol = 0;
    sockaddr_storage bound{};
    socklen_t bound_length = 0;
    int backlog = -1; // listening when not -1
    bool connected = false;
    struct Option {
        int level, name;
        std::vector<unsigned char> value;
    };
    std::vector<Option> options;
#ifdef __APPLE__
    // Where it is waited for: the kqueue and the registration, as it was last made.
    std::vector<std::pair<int, struct kevent>> waits;
#endif

    bool comes_back() const { return backlog != -1 || (type == SOCK_DGRAM && bound_length > 0 && !connected); }
};

std::mutex kept_mutex;
std::unordered_map<int, Kept> kept;
#ifdef __APPLE__
// The kqueues sockets are waited for in.
std::unordered_set<int> queues;
#endif
std::atomic<unsigned> asked{0}, done{0};
std::atomic<int> last_replaced{0}, last_failed{0};

void forget(int fd) {
    std::lock_guard<std::mutex> lock(kept_mutex);
    kept.erase(fd);
}

// A new socket in the old one's place: true when it listens or is bound again.
// 1 for an option that joins a group, minus the joining one for one that leaves it, 0 for the others.
int joins(int level, int name) {
    if (level == IPPROTO_IP && (name == IP_ADD_MEMBERSHIP || name == MCAST_JOIN_GROUP)) return 1;
    if (level == IPPROTO_IPV6 && (name == IPV6_JOIN_GROUP || name == MCAST_JOIN_GROUP)) return 1;
    if (level == IPPROTO_IP && name == IP_DROP_MEMBERSHIP) return -IP_ADD_MEMBERSHIP;
    if (level == IPPROTO_IPV6 && name == IPV6_LEAVE_GROUP) return -IPV6_JOIN_GROUP;
    if ((level == IPPROTO_IP || level == IPPROTO_IPV6) && name == MCAST_LEAVE_GROUP) return -MCAST_JOIN_GROUP;
    return 0;
}

bool replace(int fd, Kept const &old) {
    struct stat status;
    int type = 0;
    socklen_t size = sizeof(type);
    // Something else may have this number by now: only a socket of the same kind is replaced.
    if (fstat(fd, &status) != 0 || !S_ISSOCK(status.st_mode)
        || (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0 && type != old.type)) return false;
    int const flags = fcntl(fd, F_GETFL), descriptor = fcntl(fd, F_GETFD);
    int const fresh = new_socket(old.domain, old.type, old.protocol);
    if (fresh < 0) return false;
    for (auto const &option : old.options)
        SYS(setsockopt)(fresh, option.level, option.name, option.value.data(), socklen_t(option.value.size()));
    fcntl(fresh, F_SETFL, flags >= 0 ? flags : O_NONBLOCK);
    // The old one goes, and its port with it.
    bool const moved = dup2(fresh, fd) == fd;
    SYS(close)(fresh);
    if (!moved) return false;
    if (descriptor >= 0) fcntl(fd, F_SETFD, descriptor);
#ifdef __APPLE__
    for (auto const &[queue, wait] : old.waits) {
        struct kevent change = wait;
        change.flags = (wait.flags & ~(EV_RECEIPT | EV_DELETE)) | EV_ADD;
        SYS(kevent)(queue, &change, 1, nullptr, 0, nullptr);
    }
#endif
    if (SYS(bind)(fd, reinterpret_cast<sockaddr const *>(&old.bound), old.bound_length) != 0) return false;
    return old.backlog == -1 || SYS(listen)(fd, old.backlog) == 0;
}

// On the thread that waits for the sockets, once after each `indium_gate_resume`.
void put_back() {
    unsigned const wanted = asked.load(std::memory_order_acquire);
    if (wanted == done.load(std::memory_order_acquire)) return;
    std::lock_guard<std::mutex> lock(kept_mutex);
    if (wanted == done.load(std::memory_order_relaxed)) return;
    int replaced = 0, failed = 0;
    for (auto it = kept.begin(); it != kept.end();) {
        if (!it->second.comes_back()) {
            ++it;
            continue;
        }
        if (replace(it->first, it->second)) {
            ++replaced;
            ++it;
        } else {
            ++failed;
            it = kept.erase(it);
        }
    }
    last_replaced.store(replaced);
    last_failed.store(failed);
    done.store(wanted, std::memory_order_release);
}

} // namespace

extern "C" {

void indium_gate_resume(void) { asked.fetch_add(1, std::memory_order_acq_rel); }

void indium_gate_resumed(int *replaced, int *failed) {
    if (replaced) *replaced = last_replaced.load();
    if (failed) *failed = last_failed.load();
}

int indium_socket(int domain, int type, int protocol) {
    int const fd = new_socket(domain, type, protocol);
    if (fd >= 0 && (domain == AF_INET || domain == AF_INET6)) {
        std::lock_guard<std::mutex> lock(kept_mutex);
        Kept made;
        made.domain = domain;
        made.type = type;
        made.protocol = protocol;
        kept[fd] = std::move(made);
    }
    return fd;
}

int indium_bind(int fd, sockaddr const *address, socklen_t length) {
    int const result = SYS(bind)(fd, address, length);
    if (result == 0) {
        std::lock_guard<std::mutex> lock(kept_mutex);
        auto const it = kept.find(fd);
        if (it != kept.end()) {
            // Port 0 is the one it got: that is the one to have again.
            sockaddr_storage got{};
            socklen_t size = sizeof(got);
            if (getsockname(fd, reinterpret_cast<sockaddr *>(&got), &size) == 0) {
                it->second.bound = got;
                it->second.bound_length = size;
            }
        }
    }
    return result;
}

int indium_listen(int fd, int backlog) {
    int const result = SYS(listen)(fd, backlog);
    if (result == 0) {
        std::lock_guard<std::mutex> lock(kept_mutex);
        auto const it = kept.find(fd);
        if (it != kept.end()) it->second.backlog = backlog;
    }
    return result;
}

int indium_setsockopt(int fd, int level, int name, void const *value, socklen_t length) {
    int const result = SYS(setsockopt)(fd, level, name, value, length);
    if (result == 0) {
        std::lock_guard<std::mutex> lock(kept_mutex);
        auto const it = kept.find(fd);
        if (it != kept.end()) {
            auto &options = it->second.options;
            auto const *bytes = static_cast<unsigned char const *>(value);
            std::vector<unsigned char> const given(bytes, bytes + length);
            // The last value of each one counts, except groups: each join is one more, leaving takes the join back.
            int const join = joins(level, name);
            if (join < 0) {
                auto const found = std::find_if(options.begin(), options.end(), [&](Kept::Option const &o) { return o.level == level && o.name == -join && o.value == given; });
                if (found != options.end()) options.erase(found);
            } else {
                if (join == 0) options.erase(std::remove_if(options.begin(), options.end(), [&](Kept::Option const &o) { return o.level == level && o.name == name; }), options.end());
                options.push_back({level, name, given});
            }
        }
    }
    return result;
}

int indium_close(int fd) {
    {
        std::lock_guard<std::mutex> lock(kept_mutex);
        kept.erase(fd);
#ifdef __APPLE__
        // A kqueue that goes away takes its registrations with it.
        if (queues.erase(fd))
            for (auto &[socket, one] : kept)
                one.waits.erase(std::remove_if(one.waits.begin(), one.waits.end(), [&](auto const &w) { return w.first == fd; }), one.waits.end());
#endif
    }
    return SYS(close)(fd);
}

#ifdef __APPLE__
int indium_kevent(int kq, struct kevent const *changes, int count, struct kevent *events, int room, struct timespec const *timeout) {
    put_back();
    if (count > 0) {
        std::lock_guard<std::mutex> lock(kept_mutex);
        for (int i = 0; i < count; ++i) {
            auto const it = kept.find(int(changes[i].ident));
            if (it == kept.end() || (changes[i].filter != EVFILT_READ && changes[i].filter != EVFILT_WRITE)) continue;
            auto &waits = it->second.waits;
            waits.erase(std::remove_if(waits.begin(), waits.end(), [&](auto const &w) { return w.first == kq && w.second.filter == changes[i].filter; }), waits.end());
            if (!(changes[i].flags & EV_DELETE)) {
                waits.push_back({kq, changes[i]});
                queues.insert(kq);
            }
        }
    }
    return SYS(kevent)(kq, changes, count, events, room, timeout);
}
#endif

int indium_poll(struct pollfd *fds, nfds_t count, int timeout) {
    put_back();
    return SYS(poll)(fds, count, timeout);
}

// MARK: Network

int indium_connect(int fd, sockaddr const *address, socklen_t length) {
    if (auto allows = check.load(std::memory_order_acquire)) {
        int type = SOCK_STREAM;
        socklen_t size = sizeof(type);
        getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size);
        if (!allows(1, type == SOCK_DGRAM ? IPPROTO_UDP : IPPROTO_TCP, address, fd)) {
            errno = EPERM;
            return -1;
        }
    }
    {
        // Only one place to send to: nothing that comes back.
        std::lock_guard<std::mutex> lock(kept_mutex);
        auto const it = kept.find(fd);
        if (it != kept.end()) it->second.connected = true;
    }
    return SYS(connect)(fd, address, length);
}

int indium_accept(int fd, sockaddr *address, socklen_t *length) {
    socklen_t const room = length ? *length : 0;
    for (;;) {
        int const client = next_client(fd, address, length);
        if (client >= 0) forget(client); // a number that was another socket's
        auto allows = check.load(std::memory_order_acquire);
        if (client < 0 || !allows) return client;
        sockaddr_storage peer;
        socklen_t size = sizeof(peer);
        if (getpeername(client, reinterpret_cast<sockaddr *>(&peer), &size) != 0
            || allows(0, IPPROTO_TCP, reinterpret_cast<sockaddr *>(&peer), fd)) return client;
        // Refused: reset, and on to the next one waiting.
        linger const reset{1, 0};
        setsockopt(client, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset));
        SYS(close)(client);
        if (length) *length = room;
    }
}

// A refused datagram counts as sent: that is what being dropped on the way looks like.
ssize_t indium_sendmsg(int fd, msghdr const *message, int flags) {
    auto allows = check.load(std::memory_order_acquire);
    if (allows && message->msg_name
        && !allows(1, IPPROTO_UDP, static_cast<sockaddr const *>(message->msg_name), fd)) {
        ssize_t size = 0;
        for (int i = 0; i < int(message->msg_iovlen); ++i) size += ssize_t(message->msg_iov[i].iov_len);
        return size;
    }
    return SYS(sendmsg)(fd, message, flags);
}

ssize_t indium_sendto(int fd, void const *data, size_t size, int flags, sockaddr const *address, socklen_t length) {
    auto allows = check.load(std::memory_order_acquire);
    if (allows && address && !allows(1, IPPROTO_UDP, address, fd)) return ssize_t(size);
    return SYS(sendto)(fd, data, size, flags, address, length);
}

ssize_t indium_recvmsg(int fd, msghdr *message, int flags) {
    socklen_t const room = message->msg_namelen;
    for (;;) {
        ssize_t const got = SYS(recvmsg)(fd, message, flags);
        auto allows = check.load(std::memory_order_acquire);
        if (got < 0 || !allows || !message->msg_name || message->msg_namelen == 0
            || allows(0, IPPROTO_UDP, static_cast<sockaddr const *>(message->msg_name), fd)) return got;
        message->msg_namelen = room;
    }
}

ssize_t indium_recvfrom(int fd, void *data, size_t size, int flags, sockaddr *address, socklen_t *length) {
    socklen_t const room = length ? *length : 0;
    for (;;) {
        ssize_t const got = SYS(recvfrom)(fd, data, size, flags, address, length);
        auto allows = check.load(std::memory_order_acquire);
        if (got < 0 || !allows || !address || !length || *length == 0
            || allows(0, IPPROTO_UDP, address, fd)) return got;
        *length = room;
    }
}

int indium_getaddrinfo(char const *host, char const *service, addrinfo const *hints, addrinfo **result) {
    bool const named = host && *host && !(hints && hints->ai_flags & AI_NUMERICHOST);
    auto const allows = allows_name.load(std::memory_order_acquire);
    if (named && allows && !allows(host)) return EAI_NONAME;
    int const error = SYS(getaddrinfo)(host, service, hints, result);
    auto const tell = found.load(std::memory_order_acquire);
    if (error == 0 && named && tell)
        for (addrinfo *next = *result; next; next = next->ai_next)
            if (next->ai_addr) tell(host, next->ai_addr);
    return error;
}

// MARK: Files

int indium_open(char const *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list list;
        va_start(list, flags);
        mode = static_cast<mode_t>(va_arg(list, int));
        va_end(list);
    }
    Place place;
    if (!find(path, place) || place.above || place.rest.empty()) {
        errno = EPERM;
        return -1;
    }
    int const root = root_of(place);
    if (root < 0) return -1;
    int const fd = closing(root, open_inside(root, place.rest.c_str(), flags | O_CLOEXEC, mode));
    if (fd >= 0) forget(fd); // a number that was a socket's
    return fd;
}

FILE *indium_fopen(char const *path, char const *mode) {
    bool const update = std::strchr(mode, '+') != nullptr;
    int flags = update ? O_RDWR : O_RDONLY;
    if (*mode == 'w') flags = (update ? O_RDWR : O_WRONLY) | O_CREAT | O_TRUNC;
    if (*mode == 'a') flags = (update ? O_RDWR : O_WRONLY) | O_CREAT | O_APPEND;
    int const fd = indium_open(path, flags, 0666);
    if (fd < 0) return nullptr;
    FILE *file = SYS(fdopen)(fd, mode);
    if (!file) closing(fd, 0);
    return file;
}

DIR *indium_opendir(char const *path) {
    Place place;
    if (!find(path, place) || place.above) {
        errno = EPERM;
        return nullptr;
    }
    int const fd = place.rest.empty() ? root_of(place) : indium_open(path, O_RDONLY | O_DIRECTORY);
    if (fd < 0) return nullptr;
    DIR *folder = SYS(fdopendir)(fd);
    if (!folder) closing(fd, 0);
    return folder;
}

int indium_mkdir(char const *path, mode_t mode) {
    Place place;
    if (find(path, place) && (place.above || place.rest.empty())) return SYS(mkdir)(path, mode); // on the way to a folder that was given
    std::string name;
    int const folder = parent(path, name);
    return folder < 0 ? -1 : closing(folder, SYS(mkdirat)(folder, name.c_str(), mode));
}

int indium_rename(char const *from, char const *to) {
    std::string old, now;
    int const source = parent(from, old);
    if (source < 0) return -1;
    int const target = parent(to, now);
    if (target < 0) return closing(source, -1);
    return closing(source, closing(target, SYS(renameat)(source, old.c_str(), target, now.c_str())));
}

int indium_link(char const *from, char const *to) {
    std::string old, now;
    int const source = parent(from, old);
    if (source < 0) return -1;
    int const target = parent(to, now);
    if (target < 0) return closing(source, -1);
    return closing(source, closing(target, SYS(linkat)(source, old.c_str(), target, now.c_str(), 0)));
}

int indium_unlink(char const *path) {
    std::string name;
    int const folder = parent(path, name);
    return folder < 0 ? -1 : closing(folder, SYS(unlinkat)(folder, name.c_str(), 0));
}

int indium_access(char const *path, int mode) {
    if (!job || *path == '/') return SYS(access)(path, mode);
    Place place;
    if (!find(path, place)) {
        errno = EPERM;
        return -1;
    }
    if (place.rest.empty()) return faccessat(job->open, ".", mode, 0);
    std::string name;
    int const folder = parent(path, name);
    return folder < 0 ? -1 : closing(folder, faccessat(folder, name.c_str(), mode, 0));
}

int indium_rmdir(char const *path) {
    std::string name;
    int const folder = parent(path, name);
    return folder < 0 ? -1 : closing(folder, SYS(unlinkat)(folder, name.c_str(), AT_REMOVEDIR));
}

int indium_remove(char const *path) {
    int const result = indium_unlink(path);
    return result != 0 && (errno == EPERM || errno == EISDIR) ? indium_rmdir(path) : result;
}

} // extern "C"
