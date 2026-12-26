// ffmpeg or ffprobe as the app has them (libindiumffmpeg.so), as a program: fftool ffmpeg|ffprobe ARGUMENTS... It sees the folder it is
// started in. What ffprobe finds goes to "-o indium:NAME" there; here -o is left out and it goes to standard output's log.
#include "indiummedia.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void say(void *context, int level, const char *line) { (void) context; if (level <= 24) fprintf(stderr, "%s\n", line); }
static void put(void *context, const char *name, const void *data, int size) { (void) context, (void) name; fwrite(data, 1, (size_t) size, stdout); }
static int yes(void *context, int outbound, int protocol, const struct sockaddr *peer, int port) { (void) context, (void) outbound, (void) protocol, (void) peer, (void) port; return 1; }
static int name(void *context, const char *host) { (void) context, (void) host; return 1; }
static void found(void *context, const char *host, const struct sockaddr *address) { (void) context, (void) host, (void) address; }
static void *none(void *context, const char *url, const char *headers, int64_t from) { (void) context, (void) url, (void) headers, (void) from; return NULL; }

int main(int count, char **words) {
    if (count < 2)
        return 2;
    char folder[4096];
    indium_media_host host = {.folder = getcwd(folder, sizeof folder), .log = say, .output = put, .check = yes, .allows_name = name, .found = found, .http_open = none};
    host.context = &host;
    return indium_media_run(words[1], count - 2, (const char *const *) words + 2, &host);
}
