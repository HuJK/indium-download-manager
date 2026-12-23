// The L3 firewall's rule table (防火牆設定 → L3 防火牆): one per process, asked by everything that
// opens or accepts connections by address. The Swift side (DMCore's Firewall) fills it; the Linux
// environment and libtorrent call `indium_fw_check` through a function pointer, because they are
// prebuilt libraries.
//
// Rules are tried in order and the first match decides; no match allows.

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

/// Replaces the table.
void indium_fw_set(const indium_fw_rule *rules, size_t count);

/// 1 when the rules allow it. `address` is 4 or 16 bytes in network order; an IPv4 address mapped
/// into IPv6 counts as the IPv4 address.
int indium_fw_allows(int direction, int protocol, int family, const uint8_t *address, uint16_t port);

/// The same for a socket call: `peer` is the other side, `fd` the socket (its local port is read
/// for incoming traffic; an unbound or invalid fd counts as port 0).
/// - Addresses other than IPv4 and IPv6 are allowed.
/// - Coming in, loopback is always allowed (the app talks to its own plugins that way), and so is
///   UDP from an address something was sent to in the last three minutes.
int indium_fw_check(int direction, int protocol, const struct sockaddr *peer, int fd);

#ifdef __cplusplus
}
#endif

#endif
