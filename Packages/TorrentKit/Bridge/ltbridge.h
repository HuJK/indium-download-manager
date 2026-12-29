// C bridge over libtorrent-rasterbar, compiled into Vendor/LibTorrent.xcframework by
// scripts/build-libtorrent.sh. Consumers (Swift module `CLibTorrent`) only see this header:
// opaque handles, plain C types and callbacks. No Boost or libtorrent headers are needed.
//
// Threading: every function may be called from any thread (libtorrent's session is thread
// safe), but ltb_session_pop_alerts must not run concurrently with itself. Callbacks run
// synchronously on the calling thread, except the alert-notify callback (see below).
// Strings returned as `char *` are malloc'd and must be released with ltb_free.

#ifndef LTBRIDGE_H
#define LTBRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LTB_API __attribute__((visibility("default")))

typedef struct ltb_session ltb_session;

struct sockaddr;

/// The app's firewall, for every session. 0 refuses: a connection fails, a datagram is dropped. `protocol` is
/// 6 (TCP) or 17 (UDP). Called on libtorrent's threads, often: it must be quick. NULL (the default) allows
/// everything.
typedef struct {
    /// Asked before libtorrent connects or sends a datagram (`outbound` 1, `peer` is where to), and about
    /// what came in (`outbound` 0, `peer` is where from, `fd` the listening socket).
    int (*check)(int outbound, int protocol, const struct sockaddr *peer, int fd);
    /// The rules of one torrent (`ltb_torrent_set_firewall`), asked before a peer, tracker or web seed is
    /// used for it, and about a peer that came in (then `port` is ours). `family` is 4 or 6, `address` 4 or
    /// 16 bytes in network order.
    int (*check_scope)(int scope, int outbound, int protocol, int family, const uint8_t *address, uint16_t port);
    /// Whether a host name may be looked up, and an address that was found for it.
    int (*allows_name)(const char *host);
    void (*found)(const char *host, const struct sockaddr *address);
} ltb_firewall;
LTB_API void ltb_set_firewall(ltb_firewall firewall);

/// libtorrent opens, makes, moves and removes files only in folders it was given: these, and the ones torrents are
/// saved in. Below such a folder no part of a path may be a symbolic link.
LTB_API void ltb_allow_folder(const char *path);
// The app was suspended: libtorrent's listening and UDP sockets are put back the next time it waits for them
// (Packages/NativeGate). What the last time did: for tests and logs.
LTB_API void ltb_gate_resume(void);
LTB_API void ltb_gate_resumed(int *replaced, int *failed);

/// Bridge-assigned torrent id, unique within a session. 0 means "none".
typedef int64_t ltb_torrent_id;

typedef enum {
    /// Simple pread/pwrite-style backend (one file open per block). No large mmaps: the
    /// safe choice on iOS, where address space and memory pressure are tight.
    LTB_DISK_IO_POSIX = 0,
    /// libtorrent 2.0's default: memory-maps whole files. Fast on desktops.
    LTB_DISK_IO_MMAP = 1,
} ltb_disk_io;

typedef struct {
    /// libtorrent `listen_interfaces`, e.g. "0.0.0.0:0,[::]:0" (random port) or "127.0.0.1:6881".
    const char *listen_interfaces;
    bool enable_dht;
    bool enable_lsd;
    bool enable_upnp;
    bool enable_natpmp;
    /// Watch the OS for IP address changes (SystemConfiguration). Off for local-only sessions.
    bool enable_ip_notifier;
    /// Session-wide limits in bytes per second; 0 = unlimited. Peers on the local network
    /// are exempt (libtorrent's local peer class) unless rate_limit_local_peers is set.
    int download_rate_limit;
    int upload_rate_limit;
    bool rate_limit_local_peers;
    /// 0 keeps libtorrent's default.
    int connections_limit;
    /// How many of the auto-managed torrents download at once; 0 = unlimited. The others wait in libtorrent's queue.
    int active_downloads;
    /// The same for those that seed; 0 keeps libtorrent's default, -1 = unlimited.
    int active_seeds;
    ltb_disk_io disk_io;
    /// HTTP user agent / peer fingerprint; NULL keeps libtorrent's defaults.
    const char *user_agent;
    const char *peer_fingerprint;
    /// PEM file of the CAs trusted for HTTPS trackers and web seeds (certificates and host
    /// names are verified). OpenSSL only reads it through the SSL_CERT_FILE environment
    /// variable, which is process wide: the bridge sets it while creating the session, and it
    /// stays set. NULL leaves the environment as it is.
    const char *ca_file;
} ltb_session_config;

/// Fills `cfg` with defaults for real use: random port on all interfaces, DHT/LSD/UPnP/NAT-PMP on.
LTB_API void ltb_session_config_init(ltb_session_config *cfg);

/// Returns NULL on failure and writes a message to `err` (may be NULL).
LTB_API ltb_session *ltb_session_create(const ltb_session_config *cfg, char *err, size_t err_len);
/// Shuts libtorrent down and frees the session. Blocks until done (trackers get ~1 s).
LTB_API void ltb_session_destroy(ltb_session *s);
/// The TCP port the session listens on, 0 if not listening (yet).
LTB_API int ltb_session_listen_port(ltb_session *s);
LTB_API void ltb_session_pause(ltb_session *s);
LTB_API void ltb_session_resume(ltb_session *s);
LTB_API bool ltb_session_is_paused(ltb_session *s);
LTB_API void ltb_session_set_rate_limits(ltb_session *s, int download_limit, int upload_limit);
/// Applies the part of `cfg` that can change while the session runs: listen interfaces, DHT, LSD,
/// UPnP, NAT-PMP, the IP notifier, rate limits, connections limit and queue sizes (0 puts
/// libtorrent's default back). disk_io, rate_limit_local_peers, user_agent, peer_fingerprint
/// and ca_file only take effect when a session is created.
LTB_API void ltb_session_apply_config(ltb_session *s, const ltb_session_config *cfg);

/// Called on a libtorrent thread when the alert queue becomes non-empty. Do not call back into
/// the bridge from it: schedule ltb_session_pop_alerts elsewhere. Pass NULL to clear.
typedef void (*ltb_notify_fn)(void *ctx);
LTB_API void ltb_session_set_alert_notify(ltb_session *s, ltb_notify_fn fn, void *ctx);

// MARK: Alerts

typedef enum {
    LTB_ALERT_OTHER = 0,
    LTB_ALERT_ADDED,
    LTB_ALERT_METADATA_RECEIVED,
    LTB_ALERT_METADATA_FAILED,
    LTB_ALERT_FINISHED,
    LTB_ALERT_FILE_COMPLETED,       // file_index
    LTB_ALERT_STATE_CHANGED,
    LTB_ALERT_CHECKED,
    LTB_ALERT_PAUSED,
    LTB_ALERT_RESUMED,
    LTB_ALERT_RESUME_DATA,          // data / data_len: bencoded resume data (with info dict)
    LTB_ALERT_RESUME_DATA_FAILED,
    LTB_ALERT_STORAGE_MOVED,        // path: the new save path
    LTB_ALERT_STORAGE_MOVE_FAILED,  // path: file involved, error
    LTB_ALERT_FILE_RENAMED,         // file_index, path: new name
    LTB_ALERT_FILE_RENAME_FAILED,   // file_index, error
    LTB_ALERT_FILES_PRIORITIZED,    // ltb_torrent_prioritize_files is done
    LTB_ALERT_TORRENT_ERROR,        // path: file involved (may be empty), error
    LTB_ALERT_FILE_ERROR,           // path, error
    LTB_ALERT_PIECE_FAILED,         // it came whole, but is not right
    LTB_ALERT_REMOVED,
    LTB_ALERT_DELETED,
    LTB_ALERT_DELETE_FAILED,        // error
    LTB_ALERT_LISTEN_SUCCEEDED,     // port, path: address
    LTB_ALERT_LISTEN_FAILED,        // port, path: address, error
    LTB_ALERT_TRACKER_ERROR,        // path: tracker url, error
} ltb_alert_type;

typedef struct {
    ltb_alert_type type;
    /// The torrent the alert is about, 0 for session alerts or torrents the bridge no longer knows.
    ltb_torrent_id torrent;
    int file_index;       // -1 when not applicable
    int port;             // listen alerts
    int error_code;       // 0 = no error
    const char *error;    // error message, "" when none
    const char *path;     // see the alert type, "" when none
    const char *message;  // libtorrent's human readable message
    const uint8_t *data;  // LTB_ALERT_RESUME_DATA only
    size_t data_len;
} ltb_alert;

/// All pointers inside `alert` are valid only during the callback.
typedef void (*ltb_alert_fn)(const ltb_alert *alert, void *ctx);
/// Drains the alert queue, calling `fn` for each alert in order.
LTB_API void ltb_session_pop_alerts(ltb_session *s, ltb_alert_fn fn, void *ctx);
/// Waits up to `timeout_ms` for an alert to be available. True if one is.
LTB_API bool ltb_session_wait_for_alert(ltb_session *s, int timeout_ms);

// MARK: Adding torrents

typedef struct {
    /// Exactly one source is needed; resume data wins, then the .torrent, then the magnet.
    /// Resume data that lacks the metadata is completed from the .torrent or magnet if given.
    const char *magnet_uri;
    const uint8_t *torrent_data;
    size_t torrent_len;
    const uint8_t *resume_data;
    size_t resume_len;
    /// Directory the torrent's paths are relative to. Overrides the resume data's save path.
    const char *save_path;
    /// Add stopped and not auto-managed (a user pause).
    bool paused;
    /// Assume the files are complete; pieces are verified lazily (seeding existing data).
    bool seed_mode;
    /// Per-torrent limits in bytes per second (apply to local peers too); 0 = unlimited.
    int download_limit;
    int upload_limit;
    /// File renames applied when the torrent is added (file index -> path relative to
    /// save_path). Only a mapping: nothing on disk is moved. Overrides the resume data's.
    const int *rename_indices;
    const char *const *rename_paths;
    int num_renames;
    /// Initial file priorities (0 = skip, 1-7, 4 is the default), by file index. Files past
    /// the end keep the default. Override the resume data's.
    const uint8_t *file_priorities;
    int num_file_priorities;
    /// The torrent's own rules (`ltb_firewall.check_scope`), in force before anything is connected.
    const int32_t *scopes;
    int num_scopes;
    /// Which trackers and web seeds stay, by their URLs; NULL: all.
    int (*allows_url)(void *context, const char *url);
    void *url_context;
} ltb_add_params;

/// Adds a torrent and returns its id, or 0 on failure with a message in `err`.
/// When the torrent is already in the session, returns 0 and sets `*existing` to its id.
LTB_API ltb_torrent_id ltb_add_torrent(ltb_session *s, const ltb_add_params *p,
                                       ltb_torrent_id *existing, char *err, size_t err_len);

// MARK: Torrent control

/// Removes the torrent (optionally deleting its files). Its id stays valid for the
/// REMOVED / DELETED alerts and is forgotten afterwards.
LTB_API bool ltb_torrent_remove(ltb_session *s, ltb_torrent_id t, bool delete_files);
/// Stops the torrent and takes it out of the auto-managed queue.
LTB_API void ltb_torrent_pause(ltb_session *s, ltb_torrent_id t);
/// Clears any error, puts the torrent back in the auto-managed queue and resumes it.
LTB_API void ltb_torrent_resume(ltb_session *s, ltb_torrent_id t);
/// After `stopped_writing`: goes on as if the write had not failed.
LTB_API void ltb_torrent_write_again(ltb_session *s, ltb_torrent_id t);
/// Asks for resume data (always including the info dict); answered by a RESUME_DATA or
/// RESUME_DATA_FAILED alert. Returns false if the torrent is unknown.
LTB_API bool ltb_torrent_save_resume_data(ltb_session *s, ltb_torrent_id t, bool only_if_modified);
LTB_API bool ltb_torrent_connect_peer(ltb_session *s, ltb_torrent_id t, const char *ip, int port);
/// Peers that did not answer three times, or sent a wrong piece, are given up for good (`connect_candidates` leaves them out): they are tried again.
LTB_API void ltb_torrent_try_peers_again(ltb_session *s, ltb_torrent_id t);
LTB_API void ltb_torrent_set_limits(ltb_session *s, ltb_torrent_id t, int download_limit, int upload_limit);
/// Downloads pieces in order (for playing while downloading) instead of rarest first.
LTB_API void ltb_torrent_set_sequential(ltb_session *s, ltb_torrent_id t, bool sequential);
/// Adds trackers in `tier`; URLs the torrent already has are left alone. Returns how many were added.
/// Replaces the torrent's own rules; none lets go of them.
LTB_API void ltb_torrent_set_firewall(ltb_session *s, ltb_torrent_id t, const int32_t *scopes, int count);

LTB_API int ltb_torrent_add_trackers(ltb_session *s, ltb_torrent_id t, const char *const *urls, int count, int tier);
/// Renames file `index` to `new_path` (relative to the save path, "/" separators).
LTB_API bool ltb_torrent_rename_file(ltb_session *s, ltb_torrent_id t, int index, const char *new_path);
/// Moves the torrent's files to `save_path`. Fails (STORAGE_MOVE_FAILED) rather than overwrite.
LTB_API bool ltb_torrent_move_storage(ltb_session *s, ltb_torrent_id t, const char *save_path);
LTB_API void ltb_torrent_force_recheck(ltb_session *s, ltb_torrent_id t);
/// Sets every file's priority (0 = skip, 1-7, 4 is the default), by file index. Needs the metadata.
LTB_API bool ltb_torrent_prioritize_files(ltb_session *s, ltb_torrent_id t, const uint8_t *priorities, int count);
/// The files' priorities. Writes min(count, capacity) values and returns the file count, or -1
/// if there is no metadata yet.
LTB_API int ltb_torrent_file_priorities(ltb_session *s, ltb_torrent_id t, uint8_t *out, int capacity);
/// How much of file `index` is there without a gap from `offset` on, verified and written (it can be read
/// from the disk); 0 while the piece at `offset` is missing, -1 without the metadata.
LTB_API int64_t ltb_torrent_file_ready(ltb_session *s, ltb_torrent_id t, int index, int64_t offset);
/// Bytes `from` ..< `to` of file `file`.
typedef struct {
    int32_t file;
    int64_t from;
    int64_t to;
} ltb_part;
/// Wants these parts before everything else, in this order: somebody plays them. It is the whole list: what an earlier
/// one had and this one has not goes back to its file's priority. Setting the files' priorities takes the hurry out of
/// the pieces: to be said again after LTB_ALERT_FILES_PRIORITIZED. Where the first part is a new one, or one is gone, what
/// else the peers were asked for is taken back.
LTB_API bool ltb_torrent_hurry(ltb_session *s, ltb_torrent_id t, const ltb_part *parts, int count);

// MARK: Torrent state

typedef enum {
    LTB_STATE_CHECKING_FILES = 1,
    LTB_STATE_DOWNLOADING_METADATA,
    LTB_STATE_DOWNLOADING,
    LTB_STATE_FINISHED,
    LTB_STATE_SEEDING,
    LTB_STATE_CHECKING_RESUME_DATA,
} ltb_state;

typedef struct {
    ltb_torrent_id torrent;
    ltb_state state;
    bool has_metadata;
    bool paused;          // the torrent's own pause flag (not the session's)
    bool auto_managed;
    bool finished;        // every wanted piece is downloaded
    bool seeding;         // every piece is downloaded
    bool need_save_resume;
    bool moving_storage;
    bool has_error;
    bool stopped_writing; // a write failed: libtorrent asks for nothing more, and does not call it an error (upload mode)
    float progress;       // 0...1
    int64_t total_wanted;
    int64_t total_wanted_done;
    int num_pieces;       // that came whole and right
    int64_t all_time_download;
    int64_t all_time_upload;
    int download_rate;    // payload bytes per second
    int upload_rate;
    int num_peers;
    int num_seeds;
    int connect_candidates;
    char error[256];
} ltb_status;

LTB_API bool ltb_torrent_status(ltb_session *s, ltb_torrent_id t, ltb_status *out);
typedef void (*ltb_status_fn)(const ltb_status *status, void *ctx);
/// Status of every known torrent in one round trip to libtorrent's thread.
LTB_API void ltb_session_statuses(ltb_session *s, ltb_status_fn fn, void *ctx);

/// Lists the torrent's files (paths relative to the save path, "/" separators, with renames
/// applied). Returns false while the metadata is unknown. Pad files have `pad` set.
typedef void (*ltb_file_fn)(int index, const char *path, int64_t size, bool pad, void *ctx);
LTB_API bool ltb_torrent_files(ltb_session *s, ltb_torrent_id t, ltb_file_fn fn, void *ctx);
/// Bytes downloaded per file (pad files included). Writes min(count, capacity) values and
/// returns the torrent's file count, or -1 if there is no metadata yet.
LTB_API int ltb_torrent_file_progress(ltb_session *s, ltb_torrent_id t, int64_t *out, int capacity);
/// The torrent's name (from the metadata, or the magnet's dn). NULL if unknown.
LTB_API char *ltb_torrent_name(ltb_session *s, ltb_torrent_id t);
/// A magnet link for the torrent (hash, name, trackers). NULL if unknown.
LTB_API char *ltb_torrent_magnet(ltb_session *s, ltb_torrent_id t);
/// Hex info hash: v1 (40 chars) when the torrent has one, else v2 (64 chars). NULL if unknown.
LTB_API char *ltb_torrent_info_hash(ltb_session *s, ltb_torrent_id t);
LTB_API char *ltb_torrent_save_path(ltb_session *s, ltb_torrent_id t);

// MARK: Utilities

/// Parses a magnet link. `info_hash` receives the hex hash (v1, else v2) and must hold 65
/// bytes; `*name` receives the dn (or NULL) to be freed with ltb_free.
LTB_API bool ltb_parse_magnet(const char *uri, char *info_hash, char **name, char *err, size_t err_len);

/// Builds a .torrent (bencoded, hybrid v1+v2 unless v1_only) for a file or a folder.
/// Hidden files (names starting with ".") are skipped. piece_size 0 picks one automatically.
/// `web_seeds` are BEP 19 URLs: the file's own URL for a single file, or the URL of the
/// directory that holds the folder (the folder name and file paths are appended).
/// Returns malloc'd bytes (free with ltb_free) and sets *out_len, or NULL with `err` set.
LTB_API uint8_t *ltb_create_torrent(const char *path, int piece_size, bool v1_only,
                                    const char *const *trackers, int num_trackers,
                                    const char *const *web_seeds, int num_web_seeds,
                                    const char *creator, size_t *out_len, char *err, size_t err_len);

LTB_API void ltb_free(void *p);
/// libtorrent's version, e.g. "2.0.16.0".
LTB_API const char *ltb_version(void);
/// The TLS library's version, e.g. "OpenSSL 3.5.10 1 Dec 2026".
LTB_API const char *ltb_tls_version(void);

#ifdef __cplusplus
}
#endif

#endif
