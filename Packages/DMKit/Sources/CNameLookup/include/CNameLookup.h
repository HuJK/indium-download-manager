// One question to the system's resolver, for the Linux environment's name server where there is no dnssd.
#ifndef INDIUM_NAME_LOOKUP_H
#define INDIUM_NAME_LOOKUP_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// As in a DNS answer (RFC 1035): 0 no error, 2 failed, 3 no such name.
typedef void (*indium_name_record)(void *context, uint16_t type, uint32_t ttl, const uint8_t *data, size_t size);

/// Asks for the records of a name (UTF-8, labels joined by dots) and waits for the answer. `found` gets each of that type, its data
/// as it goes over the wire. A type this does not know how to write has no records.
int indium_name_lookup(const char *name, uint16_t type, indium_name_record found, void *context);

#ifdef __cplusplus
}
#endif
#endif
