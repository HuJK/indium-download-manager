// Runs a plug-in's WebAssembly component (../host). What the program and the app say to each other is in ../wit/indium.wit;
// here it is a method ("report.setFileName") and JSON, as UTF-8 without a NUL.

#ifndef INDIUM_WASM_H
#define INDIUM_WASM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Called on the instance's own thread, `ask_bytes` also on others; they must come back soon, and may call `indium_wasm_answer`.
typedef struct {
    void *context;
    /// The first thing on the instance's thread.
    void (*began)(void *context);
    /// The program asks. The answer comes with `indium_wasm_answer`.
    void (*ask)(void *context, uint64_t id, const char *method, const uint8_t *params, size_t length);
    /// Nobody waits for that answer any more.
    void (*cancel)(void *context, uint64_t id);
    /// The program asks, and waits here: `{"value": ...}` or `{"error": {"name", "message"}}` from malloc, or NULL for null.
    uint8_t *(*ask_now)(void *context, const char *method, const uint8_t *params, size_t length, size_t *answer_length);
    /// The same with many bytes, and bytes from malloc for an answer. Not `ok`: they are the error's JSON.
    uint8_t *(*ask_bytes)(void *context, const char *method, const uint8_t *params, size_t length, const uint8_t *data, size_t data_length, bool *ok, size_t *answer_length);
    /// A call of the app's own is through. Not `ok`: the value is `{"name", "message"}`.
    void (*returned)(void *context, uint64_t id, bool ok, const uint8_t *value, size_t length);
    /// The instance is over, and nothing is called after this. NULL when the app stopped it; else why in the first line, and
    /// where it was in the others.
    void (*ended)(void *context, const char *error);
} indium_wasm_callbacks;

/// Programs run as code of this computer from now on, not interpreted: many times as fast. Only for an app that may make code
/// while it runs, and before the first program.
void indium_wasm_translate(bool on);

/// Reads and compiles a component. `cache`, if not NULL, keeps what was compiled. NULL when it cannot be used: `error`
/// gets a text to free().
const void *indium_wasm_load(const char *path, const char *cache, char **error);
void indium_wasm_unload(const void *module);
/// Whether the program has this method.
bool indium_wasm_has(const void *module, const char *method);
/// The methods it takes and has, with their types, as JSON to free().
char *indium_wasm_describe(const void *module);

/// Starts an instance on a thread of its own. `options` is JSON: `{"name", "folders": {"/task": FOLDER}, "memory", "plain"}`,
/// with FOLDER `{"place": "<path>", "forbidden": ":", "reserved": false, "readOnly": false}`: characters no new name can have
/// there, and whether none can end with a dot or a space, or be one of DOS's devices.
/// `/tasks` and `/mnt` are empty ones, where `indium_wasm_mount` puts others. `plain`: `ask_bytes` is not used.
void *indium_wasm_start(const void *module, const char *options, indium_wasm_callbacks callbacks);
/// Calls a method of the program; `returned` tells how it went, unless the instance ends. Several may be under way.
void indium_wasm_call(void *instance, uint64_t id, const char *method, const uint8_t *params, size_t length);
/// Shows a folder (a FOLDER as above) at `/tasks/<name>` or `/mnt/<name>` from now on, or with NULL no more. `returned` tells how it
/// went; calls after this find it there.
void indium_wasm_mount(void *instance, uint64_t id, const char *path, const char *folder);
void indium_wasm_answer(void *instance, uint64_t id, bool ok, const uint8_t *value, size_t length);
/// Ends it wherever it is; `ended` is still called. The pointer is no good after this.
void indium_wasm_stop(void *instance);

// Sockets for programs that have none of their own (scripts), with the same TLS. The app asks its firewall first.

/// Called on threads of the library's.
typedef struct {
    void *context;
    /// How something asked for went: `json` is its answer, or `{"name", "message"}`; `data` is what was read.
    void (*done)(void *context, uint64_t id, bool ok, const uint8_t *json, size_t json_length, const uint8_t *data, size_t length);
    /// Nothing is called after this.
    void (*ended)(void *context);
} indium_net_callbacks;

const void *indium_net_open(indium_net_callbacks callbacks);
/// `connect` {addresses, port, tls: null | {serverName, alpn}} gives {socket, remote, local}; `startTls` {socket, serverName, alpn};
/// `read` {socket, length} gives {ended}; `write` {socket}; `end` {socket}: no more to write; `save` {socket, path, offset,
/// length} and `sendFile`, the other way, give {bytes, ended} every now and then; `listen` {address, port} gives {socket,
/// local}, `accept` {socket}; `bind` {address, port} is UDP, with `send` {socket, address, port} and `receive` {socket}, which
/// gives {address, port}; `close` {socket}.
void indium_net_ask(const void *net, uint64_t id, const char *method, const uint8_t *params, size_t params_length, const uint8_t *data, size_t length);
/// Nobody waits for that any more: `done` is not called for it.
void indium_net_cancel(const void *net, uint64_t id);
void indium_net_close(const void *net);

#ifdef __cplusplus
}
#endif

#endif
