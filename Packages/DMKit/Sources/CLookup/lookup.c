#include "lookup.h"

#ifdef __ANDROID__
#include <android/multinetwork.h>
#include <poll.h>

int indium_lookup(const char *name, int dns_class, int type, unsigned char *answer, int size, int milliseconds) {
    int fd = android_res_nquery(NETWORK_UNSPECIFIED, name, dns_class, type, 0);
    if (fd < 0) return -1;
    struct pollfd wait = {.fd = fd, .events = POLLIN};
    if (poll(&wait, 1, milliseconds) <= 0) {
        android_res_cancel(fd);
        return -1;
    }
    int code = 0;
    int length = android_res_nresult(fd, &code, answer, (size_t) size); // closes it
    return length >= 0 ? length : -1;
}
#endif
