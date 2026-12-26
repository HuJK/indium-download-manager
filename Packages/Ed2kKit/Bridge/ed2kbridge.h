// njMule's engine as the app uses it, in Ed2k.framework (scripts/build-ed2k.sh). The framework's own copy of the gate
// (Packages/NativeGate) holds its files to the folders it was given and asks the firewall about its connections.
//
// One engine at a time. Every call may be made from any thread; they wait for the engine, so not from the main one.
// Strings returned are JSON or a message, and go back with edk_free.
#ifndef ED2KBRIDGE_H
#define ED2KBRIDGE_H

#include <stdint.h>
#ifdef _WIN32
#include <winsock2.h>
#else
#include <sys/socket.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    // Whether a file (its 16-byte hash) may be had from a peer: the task's own firewall. `family` 4 or 6 with
    // `address` in network order, or 0 with a `host` name.
    int (*allows)(const uint8_t *hash, int family, const uint8_t *address, const char *host, uint16_t port);
    // `{ "event": "progress" | "completed" (file) | "failed" (reason) | "server" | "serverLost" | "log", "download": ... }`,
    // or `{ "event": "broken", "reason": ... }`: a mistake in the engine ended one of its tasks; it is to be stopped.
    void (*event)(const char *json);
} edk_hooks;

// `root`: the engine's folder. `settings`: `{ nick, port, kad, downloadLimit, uploadLimit (KiB/s), maxConnections,
// filterLAN }`. NULL, or what went wrong.
char *edk_start(const char *root, const char *settings, edk_hooks hooks);
void edk_stop(void);
void edk_settings(const char *settings);
char *edk_connect(void);
// `{ name, size, hash }` of a file link; NULL: it is none. Works without a running engine.
char *edk_link(const char *link);
char *edk_add(const char *link);
void edk_pause(const uint8_t *hash);
void edk_remove(const uint8_t *hash);
// For tests: tells a download of a peer; makes such a mistake.
int edk_add_source(const uint8_t *hash, const char *address);
void edk_break(void);
char *edk_status(void);
void edk_free(char *value);

// The gate (gate.h).
typedef struct {
    int (*check)(int outbound, int protocol, const struct sockaddr *peer, int fd);
    int (*allows_name)(const char *host);
    void (*found)(const char *host, const struct sockaddr *address);
} edk_gate_hooks;
void edk_gate_set(edk_gate_hooks hooks);
void edk_gate_allow_folder(const char *path);
// The app was suspended: the engine's listening and UDP sockets are put back (Packages/NativeGate).
void edk_gate_resume(void);

#ifdef __cplusplus
}
#endif

#endif
