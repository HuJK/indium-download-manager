// SPDX-License-Identifier: MIT
//
// The Linux environment interface, v0 (plan section 13, "how the Linux environment is split"): what the app asks of
// a Linux backend. This one is the ish-arm64 fork, linked into the app's process; the bridge in
// ../bridge implements it on the fork's kernel.
//
// One backend per process, booted once. A root is a file system of its own at a place in the backend ("/c/<name>"): what
// containers wrote in it, over read-only images (the fork's fs/overlay.h). A container's processes see a root as /, carry the
// container's number, and are checked against its network flags before each connect, bind and send. A `path` is one a
// container's process would name: its links are followed inside the root.
//
// Every function returns 0 or a value >= 0 on success and a negative Linux errno on failure.
//
// Host paths are UTF-8, on Windows too, with either slash. A host descriptor is, on Windows, one of the C
// runtime's (`_pipe`, `_open_osfhandle`).

#ifndef INDIUM_LINUX_H
#define INDIUM_LINUX_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct sockaddr;

#ifdef __cplusplus
extern "C" {
#endif

// The library shows nothing else where it is a shared one (../build-platform.sh).
#if defined(_WIN32) && defined(INDIUM_LINUX_BUILD)
#define ILX_API __declspec(dllexport)
#elif defined(_WIN32) && defined(INDIUM_LINUX_DLL)
#define ILX_API __declspec(dllimport)
#elif defined(INDIUM_LINUX_BUILD)
#define ILX_API __attribute__((visibility("default")))
#else
#define ILX_API
#endif

#define ILX_INTERFACE_VERSION 0

/// The highest container number.
#define ILX_MAX_CONTAINERS 63

/// A container's network flags (the plugin's permissions, plan section 13 firewall).
enum {
    /// TCP to addresses other than loopback.
    ILX_NET_TCP = 1 << 0,
    /// UDP to addresses other than loopback.
    ILX_NET_UDP = 1 << 1,
    /// Listening on addresses other than loopback (a bind to a fixed port).
    ILX_NET_LISTEN = 1 << 2,
    /// Any remote address. Without it only loopback is reachable.
    ILX_NET_ANY_HOST = 1 << 3,
    /// /dev/video0 and /dev/video1, if there is something behind them (ilx_set_video).
    ILX_VIDEO = 1 << 8,
};

/// A container's first process ended: `status` is wait(2)'s status. Called on the backend's
/// reaper thread.
typedef void (*ilx_exit_fn)(void *context, int container, int pid, int status);

/// Boots the backend. `tmp_dir` holds the host sockets behind the guests' unix sockets. Booting again does nothing.
ILX_API int ilx_boot(const char *tmp_dir, ilx_exit_fn on_exit, void *context);

/// The app's firewall, above every container's flags: asked before a connect or a send (`outbound` 1,
/// `peer` is where to), and about a connection or datagram that came in (`outbound` 0, `peer` is
/// where from, `fd` the listening socket on the host). `container` made the socket, and `mark` is what it
/// set with SO_MARK, 0 without. `protocol` is 6 (TCP) or 17 (UDP). 0 refuses. Loopback is the
/// container's own (`container` is negated then: only the app's rules matter). Questions to a name
/// server are not asked about while `ilx_set_name_server` is on.
typedef int (*ilx_firewall_fn)(int container, uint32_t mark, int outbound, int protocol, const struct sockaddr *peer, int fd);
ILX_API void ilx_set_firewall(ilx_firewall_fn check);

/// The container the calling thread works for; -1: none. Also where a signal has it stop: it only looks.
ILX_API int ilx_current(void);
/// Is told why, when the kernel gives up and is about to end the app.
ILX_API void ilx_on_failure(void (*tell)(const char *why));

/// Which container a question to the app's name server came from: `port` is the asking socket's, in host
/// order, over TCP or UDP. `mark` gets its SO_MARK. 0 when unknown.
ILX_API int ilx_name_client(int tcp, uint16_t port, uint32_t *mark);

/// The app's name server on loopback: what containers send to port 53 of any address but loopback
/// goes there. Ports in host order, over IPv4 and IPv6; all 0 turns it off.
ILX_API void ilx_set_name_server(uint16_t udp4, uint16_t udp6, uint16_t tcp4, uint16_t tcp6);

/// Makes an image out of an archive: tar (gzip or not), or zip (stored or deflated; owned by root), with modes, links and
/// times. An image is an EROFS file system, not compressed. Entries that would leave the root, devices and pipes are left out.
/// `error` gets a message. Works before `ilx_boot`, on any thread.
ILX_API int ilx_make_image(const char *archive, const char *image, char *error, size_t error_size);
/// Whether a folder of `upper` would hide a link of `lower` (/bin over a /bin -> usr/bin), and all that is there with it:
/// EEXIST then, and `error` says which.
ILX_API int ilx_check_layers(const char *upper, const char *lower, char *error, size_t error_size);

/// Puts a root at `root`: `store`, a folder of the host's that holds what containers write (empty for a new one), over
/// `images`, uppermost first, ending with NULL. It gets what every root needs: /proc, /sys, the devices, /tmp and an
/// /etc/resolv.conf with the host's name servers (any address, when the host has none but on its loopback and the app's name
/// server is on: it answers for all of them).
ILX_API int ilx_root_open(const char *root, const char *store, const char *const *images);
/// Saves it and takes it away, with everything mounted in it. EBUSY while a process has something open there.
ILX_API int ilx_root_close(const char *root);
/// Files are written to their stores when they are closed, and every few seconds: now.
ILX_API void ilx_sync(void);

/// A volume: `path` is another store's from here on. It outlives the root.
ILX_API int ilx_volume_open(const char *root, const char *path, const char *store);
/// Copies what the root has at `path` into a new store.
ILX_API int ilx_volume_fill(const char *root, const char *path, const char *store);
/// The files a store that is not in use has of its own, until `each` says false; `is_root`: a root's, not a volume's.
ILX_API int ilx_store_list(const char *store, bool is_root, bool (*each)(void *context, const char *path), void *context);

/// What the file system of a host folder can do. A container reads it in /sys/fs/indium/<major>:<minor>/, the device `stat`
/// gives for a path there, a file for each, together with "mode": "direct" for the app's folders, where a name is the same on
/// both sides or refused; "escape" for the root, which takes every name Linux does.
struct ilx_folder {
    /// "apfs", "exfat"...
    const char *type;
    int case_sensitive;
    /// Two ways to write an accent are one name.
    int normalized;
    /// Names may be any bytes. Otherwise they are UTF-8.
    int any_bytes;
    /// Characters no name may have, besides "/"; ASCII.
    const char *forbidden;
    /// No name may end with a dot or a space, or be one of DOS's devices.
    int reserved;
    /// In UTF-16 units; for any bytes, in bytes.
    int max_name;
    /// 0: larger than any disk.
    uint64_t max_file;
    /// Holes take no room.
    int sparse;
    int permissions;
    /// Nothing in it can be changed: EROFS.
    int read_only;
};

/// Shows the host folder `host_dir` at `path` (created when missing), read and write. A new name the folder would not take
/// or would change is refused with EINVAL, EILSEQ or ENAMETOOLONG; links, pipes and devices with EPERM.
ILX_API int ilx_mount(const char *root, const char *path, const char *host_dir, const struct ilx_folder *folder);
/// What the app has for a container by the name `id`, that it mounts itself: `mount -t indium <id> <folder>`. Called on the
/// container's threads, every time. When there is something the app calls `tell`, once, with its folder, which has to be there
/// until that is back. Returns 0, or -ENOENT when it has nothing of that name, -ENXIO when that is not connected.
typedef int (*ilx_handle_fn)(int container, const char *id, void *answer,
                             void (*tell)(void *answer, const char *host_dir, const struct ilx_folder *folder));
/// Before anything runs.
ILX_API void ilx_set_handles(ilx_handle_fn find);
/// It is not the container's any more: nothing can be reached where it mounted it. (A file it has open stays open.)
ILX_API void ilx_unmount_handle(int container, const char *id);

/// The host folder shown at `path` was moved to `host_dir`; what is open in it stays open.
ILX_API int ilx_mount_moved(const char *root, const char *path, const char *host_dir);
ILX_API int ilx_umount(const char *root, const char *path);

/// A file of /indium/settings, which every root has and only the app writes: `value` as it is, or NULL for none of that name.
/// A program that reads the old one meanwhile gets all of it. -EINVAL: that cannot be a file's name.
ILX_API int ilx_setting(const char *root, const char *name, const void *value, size_t size);

/// Starts a container's first process (EBUSY while another one runs in this root): `argv[0]` is a path in `root`; `argv` and `envp` end
/// with NULL. Its stdin is empty; its stdout and stderr go to the host fds given (duplicated).
/// Returns the process's id.
ILX_API int ilx_start(int container, unsigned flags, const char *root, const char *workdir,
              const char *const *argv, const char *const *envp, int stdout_fd, int stderr_fd);

/// The codecs behind /dev/video0 (decodes) and /dev/video1 (encodes), which are Linux's V4L2 devices for that. The media library
/// has them (indium_media_video). These are the functions of `struct video_codecs` in the fork's fs/video.h, which describes them.
struct ilx_video_layout {
    uint32_t pixels;
    int stride, lines;
};
struct ilx_video_picture {
    int width, height, depth;
    uint8_t colorspace, ycbcr_enc, quantization, xfer_func;
};
struct ilx_video_encoder {
    uint32_t coded;
    struct ilx_video_picture picture;
    int rate, rate_base;
    int64_t bitrate, peak;
    bool constant;
    int gop, b_frames, profile, level;
};
struct ilx_video {
    const uint32_t *(*coded)(bool encoder);
    void *(*open_decoder)(uint32_t coded);
    void *(*open_encoder)(const struct ilx_video_encoder *setup);
    void (*close)(void *codec);
    void (*flush)(void *codec);
    bool (*decode)(void *codec, const void *data, size_t size, uint64_t number);
    bool (*encode)(void *codec, const void *memory, struct ilx_video_layout layout, uint64_t number, bool key);
    void (*finish)(void *codec);
    int (*next)(void *codec, uint64_t *number, uint32_t *kind);
    bool (*is_busy)(void *codec);
    bool (*stream)(void *codec, struct ilx_video_picture *picture);
    struct ilx_video_picture (*picture)(void *codec);
    void (*copy_picture)(void *codec, void *memory, struct ilx_video_layout layout);
    const void *(*packet)(void *codec, size_t *size);
};
/// Once, before a container starts. The table stays. Without it there are no such devices.
ILX_API void ilx_set_video(const struct ilx_video *video);

/// Opens a stream to `port` of the container: a program there listens on it with AF_VSOCK. Nobody but the app can. Returns a
/// socket of the host's, the caller's to close; ECONNREFUSED while nothing listens. Any thread.
ILX_API int ilx_connect(int container, uint32_t port);

/// Sends a signal (Linux numbering) to every process of the container. Returns how many got it.
ILX_API int ilx_signal(int container, int signal);
/// How many processes the container has.
ILX_API int ilx_count(int container);

/// The app was suspended, and iOS may have taken the guests' sockets back (TN2277). The sockets that listen, and the
/// datagram sockets bound to a port and not connected, are replaced under the same numbers by new ones set up the same
/// way; the guests' waits on them begin again. Connections are left alone. Returns how many were replaced; `failed`,
/// if not NULL, gets how many could not be. Any thread.
ILX_API int ilx_sockets_resume(int *failed);

#ifdef __cplusplus
}
#endif

#endif
