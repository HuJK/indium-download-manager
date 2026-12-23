// The socket calls Boost.Asio makes for libtorrent, asking the app's firewall first
// (ltb_set_firewall in ltbridge.h). scripts/build-libtorrent.sh copies this header next to Asio's
// socket_ops.ipp and makes that file call these; ltbridge.cpp defines them. Every connection and
// datagram of libtorrent goes through there: peers, uTP, DHT, trackers, web seeds, local discovery.
#ifndef INDIUM_SOCKET_H
#define INDIUM_SOCKET_H

#include <sys/socket.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

int indium_connect(int fd, struct sockaddr const *address, socklen_t length);
int indium_accept(int fd, struct sockaddr *address, socklen_t *length);
ssize_t indium_sendmsg(int fd, struct msghdr const *message, int flags);
ssize_t indium_sendto(int fd, void const *data, size_t size, int flags, struct sockaddr const *address, socklen_t length);
ssize_t indium_recvmsg(int fd, struct msghdr *message, int flags);
ssize_t indium_recvfrom(int fd, void *data, size_t size, int flags, struct sockaddr *address, socklen_t *length);

#ifdef __cplusplus
}
#endif

#endif
