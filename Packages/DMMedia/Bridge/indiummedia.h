// What the app asks of Vendor/IndiumMedia.xcframework: FFmpeg's own ffmpeg and ffprobe, run inside the app, with the
// arguments anybody would write (docs/architecture-next.md, media core). A run sees one folder, where relative names begin;
// whatever it opens outside of it is refused, and what it connects to is asked about first (Packages/NativeGate).
// http and https are not FFmpeg's: the host opens them, with its own certificates, proxies and logins.
#ifndef INDIUM_MEDIA_H
#define INDIUM_MEDIA_H

#include <stdint.h>
#if defined(_WIN32)
#include <winsock2.h>
#else
#include <sys/socket.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#if defined(INDIUM_MEDIA_BUILD) && defined(_WIN32)
#define INDIUM_MEDIA_API __declspec(dllexport)
#elif defined(INDIUM_MEDIA_BUILD)
#define INDIUM_MEDIA_API __attribute__((visibility("default")))
#else
#define INDIUM_MEDIA_API
#endif

// On the platforms where there is only the part for the Linux environment so far (build-platform.sh), only
// `indium_media_video` and `indium_media_version` are there.

// What a server answered.
typedef struct {
    int status;          // an HTTP status; -1: there is no answer, and `message` says why
    int64_t size;        // of the whole file; -1: not known
    int ranges;          // the server can begin in the middle
    const char *url;     // after redirects
    const char *type;    // Content-Type, or NULL
    const char *message;
} indium_media_answer;

// One run's host. `context` is given back to each function, which any thread may call until the run is over.
typedef struct {
    void *context;
    // The folder it works in: an absolute path.
    const char *folder;
    // A line of its log; the levels are FFmpeg's (16 error, 24 warning, 32 info).
    void (*log)(void *context, int level, const char *line);
    // What it wrote to `indium:<name>`: ffmpeg's -progress, ffprobe's result.
    void (*output)(void *context, const char *name, const void *data, int size);

    // Before connecting or sending (`port` is the other's), and about what came in (`port` is ours). `protocol` is 6
    // (TCP) or 17 (UDP). 0 refuses.
    int (*check)(void *context, int outbound, int protocol, const struct sockaddr *peer, int port);
    int (*allows_name)(void *context, const char *host);
    void (*found)(void *context, const char *host, const struct sockaddr *address);

    // A GET, beginning at byte `from`, with "Name: value\r\n" lines. Returns at once.
    void *(*http_open)(void *context, const char *url, const char *headers, int64_t from);
    // Waits up to `milliseconds`; NULL: not there yet. The answer is good until `http_close`.
    const indium_media_answer *(*http_answer)(void *request, int milliseconds);
    // Bytes of the body; 0: the end, -1: the connection broke, -2: nothing yet.
    int (*http_read)(void *request, void *buffer, int size, int milliseconds);
    void (*http_close)(void *request);
} indium_media_host;

// `tool` is "ffmpeg" or "ffprobe". Blocks until it is over, first waiting for its turn when too many run already.
// Returns its exit status: 0 is well, 255 stopped.
int indium_media_run(const char *tool, int argc, const char *const *argv, const indium_media_host *host);
// Ends the run of this host's context, waiting or running. `indium_media_run` still has to return.
void indium_media_stop(void *context);
// The app was suspended: FFmpeg's listening and UDP sockets are put back the next time it waits for them.
void indium_media_resume(void);
// What decodes and encodes video for the Linux environment's devices, by the same libraries: a `struct ilx_video`
// (Linux/include/indium_linux.h).
INDIUM_MEDIA_API const void *indium_media_video(void);
// On Windows and Linux only, where the drivers of graphics cards work inside of the app: before `indium_media_video`, once.
//   file      where is kept which of them ended the app; its folder is there. NULL: that is not remembered
//   about     the app's version: another one begins anew
//   argument  the hardware is tried in another process first, which is the app's program with this argument and one more. It is to
//             give that one to `indium_media_video_trial` before it does anything else. NULL: nothing is tried
//   crashed   native code ended the app the last time, and it may have been a driver's
INDIUM_MEDIA_API void indium_media_video_guard(const char *file, const char *about, const char *argument, int crashed);
// Ends the process.
INDIUM_MEDIA_API void indium_media_video_trial(const char *work);
// FFmpeg's version.
INDIUM_MEDIA_API const char *indium_media_version(void);

#ifdef __cplusplus
}
#endif

#endif
