// What Linux has beside the calls that other systems have too (Packages/NativeGate/gate_replaces.cpp, Ed2kKit/Bridge/ed2kgate.cpp), as a
// library linked with it sees it. ../scripts/gate.sh builds and runs it.
#include "../../Packages/Ed2kKit/Bridge/ed2kgate.cpp"

#include <arpa/inet.h>
#include <cstdio>

static int failures, refused_port;
#define CHECK(condition) do { if (!(condition)) { std::printf("  FAILED %s:%d: %s (errno %d)\n", __FILE__, __LINE__, #condition, errno); ++failures; } } while (0)

static int allows(int outbound, int, sockaddr const *peer, int) {
    return outbound || ntohs(reinterpret_cast<sockaddr_in const *>(peer)->sin_port) != refused_port;
}
/// A socket at a port of its own.
static int made(int type, sockaddr_in &at) {
    int const fd = socket(AF_INET, type, 0);
    at = {};
    at.sin_family = AF_INET;
    at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t size = sizeof(at);
    CHECK(bind(fd, reinterpret_cast<sockaddr *>(&at), size) == 0 && getsockname(fd, reinterpret_cast<sockaddr *>(&at), &size) == 0);
    return fd;
}

int main() {
    edk_gate_set({allows, nullptr, nullptr});
    sockaddr_in server, bad, good;
    socklen_t const size = sizeof(sockaddr_in);

    int const listener = made(SOCK_STREAM, server), first = made(SOCK_STREAM, bad), second = made(SOCK_STREAM, good);
    CHECK(listen(listener, 4) == 0);
    refused_port = ntohs(bad.sin_port);
    CHECK(connect(first, reinterpret_cast<sockaddr *>(&server), size) == 0 && connect(second, reinterpret_cast<sockaddr *>(&server), size) == 0);
    sockaddr_in peer{};
    socklen_t length = size;
    int const client = accept4(listener, reinterpret_cast<sockaddr *>(&peer), &length, SOCK_CLOEXEC | SOCK_NONBLOCK);
    CHECK(client >= 0 && peer.sin_port == good.sin_port);
    CHECK((fcntl(client, F_GETFD) & FD_CLOEXEC) && (fcntl(client, F_GETFL) & O_NONBLOCK));
    fcntl(listener, F_SETFL, O_NONBLOCK);
    CHECK(accept4(listener, nullptr, nullptr, 0) == -1 && errno == EAGAIN);
    // Not for the programs that the app starts, whether the library thinks of that or not.
    int const third = made(SOCK_STREAM, good);
    CHECK(connect(third, reinterpret_cast<sockaddr *>(&server), size) == 0);
    int const other = accept(listener, nullptr, nullptr), device = open("/dev/urandom", O_RDONLY);
    CHECK(other >= 0 && device >= 0);
    for (int const fd : {listener, third, other, device}) CHECK(fcntl(fd, F_GETFD) & FD_CLOEXEC);

    int const receiver = made(SOCK_DGRAM, server), one = made(SOCK_DGRAM, bad), two = made(SOCK_DGRAM, good);
    refused_port = ntohs(bad.sin_port);
    for (int i = 0; i < 3; ++i) {
        CHECK(sendto(one, "bad", 3, 0, reinterpret_cast<sockaddr *>(&server), size) == 3);
        CHECK(sendto(two, "good", 4, 0, reinterpret_cast<sockaddr *>(&server), size) == 4);
    }
    char data[8][16];
    sockaddr_in from[8];
    iovec parts[8];
    mmsghdr messages[8]{};
    for (int i = 0; i < 8; ++i) {
        parts[i] = {data[i], sizeof(data[i])};
        messages[i].msg_hdr.msg_name = &from[i];
        messages[i].msg_hdr.msg_namelen = size;
        messages[i].msg_hdr.msg_iov = &parts[i];
        messages[i].msg_hdr.msg_iovlen = 1;
    }
    CHECK(recvmmsg(receiver, messages, 2, 0, nullptr) == 2);
    CHECK(recvmmsg(receiver, messages + 2, 6, MSG_WAITFORONE, nullptr) == 1);
    for (int i = 0; i < 3; ++i) CHECK(messages[i].msg_len == 4 && from[i].sin_port == good.sin_port);
    CHECK(recvmmsg(receiver, messages, 8, MSG_DONTWAIT, nullptr) == -1 && errno == EAGAIN);

    // By number: no files, no connections; what Rust needs is there.
    unsigned long long random = 0;
    CHECK(syscall(SYS_getrandom, &random, sizeof(random), 0) == sizeof(random) && random != 0);
    CHECK(syscall(SYS_openat, AT_FDCWD, "/etc/hostname", O_RDONLY) == -1 && errno == ENOSYS);
    CHECK(syscall(SYS_socket, AF_INET, SOCK_STREAM, 0) == -1 && errno == ENOSYS);
    CHECK(open("/etc/hostname", O_RDONLY) == -1 && openat(AT_FDCWD, "/etc/hostname", O_RDONLY) == -1);
    std::printf("%s gate\n", failures ? "FAILED" : "ok    ");
    return failures != 0;
}
