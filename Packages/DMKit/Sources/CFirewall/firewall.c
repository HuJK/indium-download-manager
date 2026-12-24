#include "CFirewall.h"

#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <netinet/in.h>
#include <sys/socket.h>
#endif

// Addresses learnt for names: a hash and when it runs out, in one word per slot. A collision forgets the
// older one, so a connection may be refused until the name is asked for again; it never lets one through
// (short of a 48-bit collision).
#define LEARNT 1024

typedef struct {
    size_t count;
    bool inbound;
    bool fallback;
    _Atomic uint64_t learnt[LEARNT];
    indium_fw_rule rules[];
} table;

// Read without a lock on every packet, so a replaced table is never freed: a table is a few kilobytes and
// only the user's edits, or a plugin's start, replace it.
static _Atomic(table *) tables[INDIUM_FW_SCOPES];

static table *table_of(int scope) {
    return scope < 0 || scope >= INDIUM_FW_SCOPES ? NULL : atomic_load_explicit(&tables[scope], memory_order_acquire);
}

void indium_fw_set(int scope, const indium_fw_rule *rules, size_t count, int fallback) {
    if (scope < 0 || scope >= INDIUM_FW_SCOPES)
        return;
    table *next = calloc(1, sizeof(table) + count * sizeof(indium_fw_rule));
    if (next == NULL)
        return;
    next->count = count;
    next->fallback = fallback != 0;
    if (count > 0)
        memcpy(next->rules, rules, count * sizeof(indium_fw_rule));
    for (size_t i = 0; i < count; i++)
        next->inbound |= rules[i].direction == INDIUM_FW_INBOUND;
    atomic_store_explicit(&tables[scope], next, memory_order_release);
}

static bool in_network(const uint8_t *address, const uint8_t *network, unsigned prefix) {
    unsigned bytes = prefix / 8, bits = prefix % 8;
    if (memcmp(address, network, bytes) != 0)
        return false;
    if (bits == 0)
        return true;
    uint8_t mask = (uint8_t) (0xff << (8 - bits));
    return (address[bytes] & mask) == (network[bytes] & mask);
}

static const uint8_t mapped_prefix[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};

static uint32_t now32(void) {
    struct timespec ts;
    timespec_get(&ts, TIME_UTC);
    return (uint32_t) ts.tv_sec;
}

static uint64_t address_hash(int family, const uint8_t *address) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (int i = 0; i < (family == 4 ? 4 : 16); i++)
        h = (h ^ address[i]) * 0x100000001b3ull;
    h ^= h >> 32;
    return h == 0 ? 1 : h;
}

// The hash keeps 40 bits, the time 24 (about 194 days, compared modulo that).
#define TIME_MASK 0xffffffull

void indium_fw_learn(int scope, int family, const uint8_t *address, int seconds) {
    table *t = table_of(scope);
    if (t == NULL || address == NULL)
        return;
    if (family == 6 && memcmp(address, mapped_prefix, sizeof(mapped_prefix)) == 0) {
        family = 4;
        address += 12;
    }
    uint64_t hash = address_hash(family, address);
    uint64_t until = (now32() + (uint32_t) (seconds < 60 ? 60 : seconds)) & TIME_MASK;
    atomic_store_explicit(&t->learnt[hash % LEARNT], (hash & ~TIME_MASK) | until, memory_order_relaxed);
}

static bool was_learnt(const table *t, int family, const uint8_t *address) {
    uint64_t hash = address_hash(family, address);
    uint64_t slot = atomic_load_explicit(&t->learnt[hash % LEARNT], memory_order_relaxed);
    return slot != 0 && (slot & ~TIME_MASK) == (hash & ~TIME_MASK) && (((slot & TIME_MASK) - now32()) & TIME_MASK) < (TIME_MASK >> 1);
}

static int decide(const table *t, int direction, int protocol, int family, const uint8_t *address, uint16_t port) {
    if (family == 6 && memcmp(address, mapped_prefix, sizeof(mapped_prefix)) == 0) {
        family = 4;
        address += 12;
    }
    for (size_t i = 0; i < t->count; i++) {
        const indium_fw_rule *r = &t->rules[i];
        if (r->direction != direction || port < r->low || port > r->high)
            continue;
        if (r->protocol != INDIUM_FW_ANY && r->protocol != protocol)
            continue;
        if (r->family != 0 && (r->family != family || !in_network(address, r->address, r->prefix)))
            continue;
        return r->allow != 0;
    }
    return t->fallback || (direction == INDIUM_FW_OUTBOUND && was_learnt(t, family, address));
}

int indium_fw_allows(int scope, int direction, int protocol, int family, const uint8_t *address, uint16_t port) {
    const table *app = table_of(0), *own = scope > 0 ? table_of(scope) : NULL;
    return (app == NULL || decide(app, direction, protocol, family, address, port)) &&
        (own == NULL || decide(own, direction, protocol, family, address, port));
}

// MARK: UDP replies

// Where UDP was sent lately: a hash of the address and port, and when, in one word per slot. A
// collision forgets the older one, so a reply may be dropped; it never lets a stranger in
// (short of a 48-bit collision).
#define SLOTS 16384
#define KEEP_SECONDS 180
static _Atomic uint64_t sent[SLOTS];

static uint16_t now16(void) {
    struct timespec ts;
    timespec_get(&ts, TIME_UTC);
    return (uint16_t) ts.tv_sec;
}

static uint64_t peer_hash(int family, const uint8_t *address, uint16_t port) {
    uint64_t h = 0xcbf29ce484222325ull;
    if (family == 6 && memcmp(address, mapped_prefix, sizeof(mapped_prefix)) == 0) {
        family = 4;
        address += 12;
    }
    for (int i = 0; i < (family == 4 ? 4 : 16); i++)
        h = (h ^ address[i]) * 0x100000001b3ull;
    h = (h ^ (port & 0xff)) * 0x100000001b3ull;
    h = (h ^ (port >> 8)) * 0x100000001b3ull;
    h ^= h >> 32;
    return h == 0 ? 1 : h;
}

static void note_sent(uint64_t hash) {
    atomic_store_explicit(&sent[hash % SLOTS], (hash & ~0xffffull) | now16(), memory_order_relaxed);
}

static bool sent_lately(uint64_t hash) {
    uint64_t slot = atomic_load_explicit(&sent[hash % SLOTS], memory_order_relaxed);
    return slot != 0 && (slot & ~0xffffull) == (hash & ~0xffffull) &&
        (uint16_t) (now16() - (uint16_t) slot) <= KEEP_SECONDS;
}

// MARK: Sockets

static int check(const table *t, int direction, int protocol, const struct sockaddr *peer, int fd) {
    if (t == NULL || (t->count == 0 && t->fallback) || peer == NULL)
        return 1;
    if (direction == INDIUM_FW_INBOUND && !t->inbound && t->fallback)
        return 1;
    int family;
    const uint8_t *address;
    uint16_t port;
    if (peer->sa_family == AF_INET) {
        const struct sockaddr_in *in = (const void *) peer;
        family = 4;
        address = (const uint8_t *) &in->sin_addr;
        port = ntohs(in->sin_port);
    } else if (peer->sa_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const void *) peer;
        family = 6;
        address = (const uint8_t *) &in6->sin6_addr;
        port = ntohs(in6->sin6_port);
    } else {
        return 1;
    }
    if (direction == INDIUM_FW_OUTBOUND) {
        int allowed = decide(t, direction, protocol, family, address, port);
        if (allowed && protocol == INDIUM_FW_UDP && (t->inbound || !t->fallback))
            note_sent(peer_hash(family, address, port));
        return allowed;
    }
    static const uint8_t loopback6[16] = {[15] = 1};
    if (family == 4 ? address[0] == 127
                    : memcmp(address, loopback6, 16) == 0 ||
                      (memcmp(address, mapped_prefix, sizeof(mapped_prefix)) == 0 && address[12] == 127))
        return 1;
    if (protocol == INDIUM_FW_UDP && sent_lately(peer_hash(family, address, port)))
        return 1;
    struct sockaddr_storage local;
    socklen_t length = sizeof(local);
    uint16_t local_port = 0;
    if (getsockname(fd, (struct sockaddr *) &local, &length) == 0) {
        if (local.ss_family == AF_INET)
            local_port = ntohs(((struct sockaddr_in *) &local)->sin_port);
        else if (local.ss_family == AF_INET6)
            local_port = ntohs(((struct sockaddr_in6 *) &local)->sin6_port);
    }
    return decide(t, direction, protocol, family, address, local_port);
}

int indium_fw_check(int scope, int direction, int protocol, const struct sockaddr *peer, int fd) {
    return check(table_of(0), direction, protocol, peer, fd) &&
        (scope <= 0 || check(table_of(scope), direction, protocol, peer, fd));
}
