// The L3 firewall's rule tables, asked by everything that opens or accepts connections by address. The
// Swift side (DMCore's Firewall) fills them; the Linux environment and libtorrent call `indium_fw_check`
// through a function pointer, because they are prebuilt libraries.
//
// There is a table per scope: 0 is the app's, asked about every connection; the others belong to whoever
// connects (a Linux container's plugin, by its number; one of its tasks) and are asked besides. Rules are tried in order and
// the first match decides. Without one: an address learnt for a name the scope may use is allowed, else
// the table's fallback says. A scope never filled allows.

#ifndef INDIUM_CFIREWALL_H
#define INDIUM_CFIREWALL_H

#include <stddef.h>
#include <stdint.h>

struct sockaddr;

#ifdef __cplusplus
extern "C" {
#endif

enum { INDIUM_FW_INBOUND = 0, INDIUM_FW_OUTBOUND = 1 };
enum { INDIUM_FW_ANY = 0, INDIUM_FW_TCP = 6, INDIUM_FW_UDP = 17 };

typedef struct {
    uint8_t direction;   // INDIUM_FW_INBOUND or INDIUM_FW_OUTBOUND
    uint8_t allow;       // 1 allows, 0 drops
    uint8_t protocol;    // INDIUM_FW_ANY, _TCP or _UDP
    uint8_t family;      // 4 or 6; 0: any address
    uint8_t prefix;      // bits of `address` that count
    uint16_t low, high;  // the remote port going out, the local port coming in; both ends count
    uint8_t address[16]; // network order; the first 4 bytes for family 4
} indium_fw_rule;

#define INDIUM_FW_SCOPES 1024
/// Containers have the scopes of their numbers, below this.
#define INDIUM_FW_LIBTORRENT 100
#define INDIUM_FW_ED2K 101
/// Tasks' own rules have the scopes from here on.
#define INDIUM_FW_TASKS 128

/// Replaces a scope's table, and forgets the addresses learnt for it.
void indium_fw_set(int scope, const indium_fw_rule *rules, size_t count, int fallback);

/// A name the scope may use has this address (4 or 16 bytes), for so many seconds.
void indium_fw_learn(int scope, int family, const uint8_t *address, int seconds);

/// 1 when the rules allow it, the app's and, unless `scope` is 0, the scope's. `address` is 4 or 16 bytes
/// in network order; an IPv4 address mapped into IPv6 counts as the IPv4 address.
int indium_fw_allows(int scope, int direction, int protocol, int family, const uint8_t *address, uint16_t port);

/// The same for a socket call: `peer` is the other side, `fd` the socket (its local port is read
/// for incoming traffic; an unbound or invalid fd counts as port 0).
/// - Addresses other than IPv4 and IPv6 are allowed.
/// - Coming in, loopback is always allowed (the app talks to its own plugins that way), and so is
///   UDP from an address something was sent to in the last three minutes.
int indium_fw_check(int scope, int direction, int protocol, const struct sockaddr *peer, int fd);

#ifdef __cplusplus
}
#endif

#endif
