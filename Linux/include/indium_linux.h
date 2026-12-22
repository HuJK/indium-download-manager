// SPDX-License-Identifier: MIT
//
// The Linux environment interface, v0 (plan section 13, 「Linux 環境的拆法」): what the app asks of
// a Linux backend. This one is the ish-arm64 fork, linked into the app's process; the bridge in
// ../bridge implements it on the fork's kernel. Every path named "guest" is inside the backend's
// own filesystem, which keeps owners, modes and links (the fork's fakefs).
//
// One backend per process, booted once. A container is a guest folder holding a root filesystem;
// its processes see that folder as /, carry the container's number, and are checked against its
// network flags before each connect, bind and send.
//
// Every function returns 0 or a value >= 0 on success and a negative Linux errno on failure.

#ifndef INDIUM_LINUX_H
#define INDIUM_LINUX_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ILX_INTERFACE_VERSION 0

/// The highest container number.
#define ILX_MAX_CONTAINERS 63

/// A container's network flags (the plugin's permissions, plan section 13 防火牆).
enum {
    /// TCP to addresses other than loopback.
    ILX_NET_TCP = 1 << 0,
    /// UDP to addresses other than loopback.
    ILX_NET_UDP = 1 << 1,
    /// Listening on addresses other than loopback (a bind to a fixed port).
    ILX_NET_LISTEN = 1 << 2,
    /// Any remote address. Without it only loopback is reachable.
    ILX_NET_ANY_HOST = 1 << 3,
};

/// A container's first process ended: `status` is wait(2)'s status. Called on the backend's
/// reaper thread.
typedef void (*ilx_exit_fn)(void *context, int container, int pid, int status);

/// Boots the backend on the filesystem in `fs_dir` (created when missing). `tmp_dir` holds the
/// host sockets behind the guests' unix sockets. Booting again does nothing.
int ilx_boot(const char *fs_dir, const char *tmp_dir, ilx_exit_fn on_exit, void *context);

/// The rules above every container's flags. `drop_mdns`: nothing is sent to port 5353, the App
/// Store build's fixed rule (plan section 13 防火牆).
void ilx_set_global_rules(int drop_mdns);

/// Unpacks an archive into `guest_dir`: tar (gzip or not), keeping modes, owners, links and
/// times; or zip (stored or deflated), keeping the Unix modes and links it records, owned by root.
/// Entries that would leave the folder, devices and fifos are skipped. `error` gets a message.
int ilx_import_archive(const char *archive, const char *guest_dir, char *error, size_t error_size);

/// Creates `guest_dir` and its parents.
int ilx_mkdirs(const char *guest_dir);
/// Removes `guest_dir` and everything in it. Not a mount point.
int ilx_remove_tree(const char *guest_dir);
/// Writes a whole file.
int ilx_write_file(const char *guest_path, const void *data, size_t size, unsigned mode);

/// Shows the host folder `host_dir` at `guest_dir` (created when missing), read and write.
int ilx_mount(const char *host_dir, const char *guest_dir);
int ilx_umount(const char *guest_dir);

/// Gives `root` (a container's root folder) what every root needs: /dev's nodes, /proc, /tmp and
/// an /etc/resolv.conf with the host's name servers.
int ilx_prepare_root(const char *root);

/// Starts a container's first process: `argv[0]` is a path inside `root`; `argv` and `envp` end
/// with NULL. Its stdin is empty; its stdout and stderr go to the host fds given (duplicated).
/// Returns the process's id.
int ilx_start(int container, unsigned net_flags, const char *root, const char *workdir,
              const char *const *argv, const char *const *envp, int stdout_fd, int stderr_fd);

/// Sends a signal (Linux numbering) to every process of the container. Returns how many got it.
int ilx_signal(int container, int signal);
/// How many processes the container has.
int ilx_count(int container);

#ifdef __cplusplus
}
#endif

#endif
