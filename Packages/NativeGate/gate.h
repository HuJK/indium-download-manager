// Where a library that opens files and connects by itself meets the app (docs/architecture-next.md, the file gate and firewall).
// The functions here take the place of system calls: in libtorrent and Boost.Asio their build script writes them in
// (scripts/build-libtorrent.sh); for libraries in other languages gate_replaces.cpp is linked with the library, and its
// calls end up here without a change to them. Each library has a copy of its own, with its own hooks and folders.
//
// Files: a path has to be inside a folder the library was given, and no part of it below that folder may be a symbolic
// link. The kernel refuses one while opening (O_NOFOLLOW_ANY), so nothing can be put in its place between a check and
// the use; Windows has the same (OBJ_DONT_REPARSE). Names of files are often a stranger's (a torrent's, a peer's). What is only
// asked about an absolute path (stat, access) is not held.
//
// Network: the app's firewall is asked before a connection or a datagram, about what came in, and whether a host name
// may be looked up.
//
// Sockets the system takes back: while the app is suspended iOS may reclaim a socket, after which every call on it fails
// (Apple's TN2277). The gate remembers each socket the library makes (its address, its settings, its place in kqueue),
// and after `indium_gate_resume` it puts a new one in the place of each socket that listens or receives UDP: same address,
// same settings, same fd number, so the library notices nothing. That happens on the library's own thread, the next time
// it waits for its sockets (kevent, poll). TCP connections cannot be saved: they fail, and their owner connects again.
#ifndef INDIUM_GATE_H
#define INDIUM_GATE_H

#include <stdio.h>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#else
#include <dirent.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>

struct addrinfo;
struct kevent;
struct timespec;
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    // `outbound` 1: before connecting or sending, `peer` is where to. 0: about what came in, `peer` is where from, `fd`
    // the listening socket. `protocol` is 6 (TCP) or 17 (UDP). 0 refuses. Asked often, on any thread.
    int (*check)(int outbound, int protocol, const struct sockaddr *peer, int fd);
    // Whether a name may be looked up, and an address that was found for it.
    int (*allows_name)(const char *host);
    void (*found)(const char *host, const struct sockaddr *address);
} indium_gate_hooks;

// NULLs allow everything.
void indium_gate_set(indium_gate_hooks hooks);
// An absolute path. Give the outermost folder: what is below one is looked at.
void indium_gate_allow_folder(const char *path);

// Where one library does several pieces of work at once, for different tasks (FFmpeg): from `enter` to `leave` this
// thread, and every thread it starts, belongs to one piece. It reaches the files of `folder` and no other, a relative
// path begins there, and the hooks can ask whose work it is. Its threads must have ended before `leave`. Threads are
// followed only with gate_replaces.cpp.
typedef struct indium_gate_job indium_gate_job;
indium_gate_job *indium_gate_enter(const char *folder, void *context);
void indium_gate_leave(indium_gate_job *job);
// Nobody's: NULL.
void *indium_gate_context(void);

#ifdef _WIN32
// gate_windows.cpp: what libtorrent and Asio (without its completion ports) ask of Windows. Paths may begin with "\\\\?\\".
// (Nothing takes sockets back there.)
int indium_connect(SOCKET fd, const struct sockaddr *address, int length);
SOCKET indium_accept(SOCKET fd, struct sockaddr *address, int *length);
int indium_WSASendTo(SOCKET fd, LPWSABUF data, DWORD count, LPDWORD sent, DWORD flags, const struct sockaddr *address, int length, LPWSAOVERLAPPED overlapped, LPWSAOVERLAPPED_COMPLETION_ROUTINE done);
int indium_WSARecvFrom(SOCKET fd, LPWSABUF data, DWORD count, LPDWORD got, LPDWORD flags, struct sockaddr *address, LPINT length, LPWSAOVERLAPPED overlapped, LPWSAOVERLAPPED_COMPLETION_ROUTINE done);
int indium_getaddrinfo(const char *host, const char *service, const struct addrinfo *hints, struct addrinfo **result);
void indium_gate_resume(void);
void indium_gate_resumed(int *replaced, int *failed);

HANDLE indium_CreateFileW(const wchar_t *path, DWORD access, DWORD share, LPSECURITY_ATTRIBUTES security, DWORD create, DWORD flags, HANDLE like);
FILE *indium_wfopen(const wchar_t *path, const wchar_t *mode);
HANDLE indium_FindFirstFileW(const wchar_t *pattern, LPWIN32_FIND_DATAW found);
BOOL indium_CopyFileW(const wchar_t *from, const wchar_t *to, BOOL only_new);
BOOL indium_CreateDirectoryW(const wchar_t *path, LPSECURITY_ATTRIBUTES security);
BOOL indium_CreateHardLinkW(const wchar_t *link, const wchar_t *file, LPSECURITY_ATTRIBUTES security);
BOOL indium_DeleteFileW(const wchar_t *path);
BOOL indium_RemoveDirectoryW(const wchar_t *path);
int indium_wrename(const wchar_t *from, const wchar_t *to);
#else
int indium_connect(int fd, const struct sockaddr *address, socklen_t length);
int indium_accept(int fd, struct sockaddr *address, socklen_t *length);
ssize_t indium_sendmsg(int fd, const struct msghdr *message, int flags);
ssize_t indium_sendto(int fd, const void *data, size_t size, int flags, const struct sockaddr *address, socklen_t length);
ssize_t indium_recvmsg(int fd, struct msghdr *message, int flags);
ssize_t indium_recvfrom(int fd, void *data, size_t size, int flags, struct sockaddr *address, socklen_t *length);
int indium_getaddrinfo(const char *host, const char *service, const struct addrinfo *hints, struct addrinfo **result);

int indium_socket(int domain, int type, int protocol);
int indium_bind(int fd, const struct sockaddr *address, socklen_t length);
int indium_listen(int fd, int backlog);
int indium_setsockopt(int fd, int level, int name, const void *value, socklen_t length);
int indium_close(int fd);
int indium_kevent(int kq, const struct kevent *changes, int count, struct kevent *events, int room, const struct timespec *timeout);
int indium_poll(struct pollfd *fds, nfds_t count, int timeout);

// The app was suspended: the sockets that listen or receive UDP are put back the next time the library waits for them.
void indium_gate_resume(void);
// What the last putting back did, for tests and logs.
void indium_gate_resumed(int *replaced, int *failed);

int indium_open(const char *path, int flags, ...);
FILE *indium_fopen(const char *path, const char *mode);
DIR *indium_opendir(const char *path);
int indium_mkdir(const char *path, mode_t mode);
int indium_rename(const char *from, const char *to);
int indium_link(const char *from, const char *to);
int indium_unlink(const char *path);
int indium_rmdir(const char *path);
// Either of the two, as remove(3).
int indium_remove(const char *path);
// Whether a file is there, before it is written over.
int indium_access(const char *path, int mode);
#endif

#ifdef __cplusplus
}
#endif

#endif
