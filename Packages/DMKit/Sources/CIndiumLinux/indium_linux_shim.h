#ifndef INDIUM_LINUX_SHIM_H
#define INDIUM_LINUX_SHIM_H

#include "../../../../Linux/include/indium_linux.h"
#include <netinet/in.h>
#include <arpa/nameser.h>
#include <netdb.h>
#include <resolv.h>

/// Asks the system's name servers. The length of the answer, or minus the reason there is none (`h_errno`).
static inline int indium_dns_query(const char *name, int class_, int type, unsigned char *answer, int size) {
    int length = res_query(name, class_, type, answer, size);
    return length < 0 ? -h_errno : length;
}

#endif
