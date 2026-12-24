// The gate of this framework (Packages/NativeGate), which asks the host of whoever's work it is.
#include "../../NativeGate/gate_replaces.cpp"
#include "indiumhost.h"

namespace {
int port(sockaddr const *address) {
    return ntohs(address->sa_family == AF_INET6 ? reinterpret_cast<sockaddr_in6 const *>(address)->sin6_port : reinterpret_cast<sockaddr_in const *>(address)->sin_port);
}
int ask(int outbound, int protocol, sockaddr const *peer, int fd) {
    auto const *host = indium_media_current();
    if (!host) return 0;
    sockaddr_storage own{};
    socklen_t size = sizeof(own);
    if (!outbound) getsockname(fd, reinterpret_cast<sockaddr *>(&own), &size);
    return host->check(host->context, outbound, protocol, peer, port(outbound ? peer : reinterpret_cast<sockaddr *>(&own)));
}
int name(char const *asked) {
    auto const *host = indium_media_current();
    return host && host->allows_name(host->context, asked);
}
void learned(char const *asked, sockaddr const *address) {
    if (auto const *host = indium_media_current()) host->found(host->context, asked, address);
}
__attribute__((constructor)) void begin() { indium_gate_set({ask, name, learned}); }
} // namespace

extern "C" __attribute__((visibility("default"))) void indium_media_resume(void) { indium_gate_resume(); }
