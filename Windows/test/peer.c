// Another ed2k user for the tests of Packages/Ed2kKit (INDIUM_NJMULE), on the same library, in a process of its own: LinuxApp/test/peer.c
// for Windows. It goes to no network by itself, and the gate lets it reach this computer only. peer --config-dir FOLDER --share FOLDER [...]
#include "../../Packages/Ed2kKit/Bridge/ed2kbridge.h"

#include <stdio.h>
#include <string.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

static void heard(const char *json) { printf("%s\n", json); fflush(stdout); }
// (An engine that listens for both kinds of addresses sees 127.0.0.1 as ::ffff:127.0.0.1.)
static int check(int outbound, int protocol, const struct sockaddr *peer, int fd) {
    (void) outbound, (void) protocol, (void) fd;
    static const unsigned char mapped[13] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127};
    if (peer->sa_family == AF_INET) return ((const unsigned char *) &((const struct sockaddr_in *) peer)->sin_addr)[0] == 127;
    return peer->sa_family == AF_INET6 && memcmp(&((const struct sockaddr_in6 *) peer)->sin6_addr, mapped, sizeof mapped) == 0;
}
static int nobody(const char *host) { (void) host; return 0; }
static void found(const char *host, const struct sockaddr *address) { (void) host, (void) address; }

int main(int count, char **words) {
    const char *folder = NULL, *share = NULL;
    for (int i = 1; i + 1 < count; i++) {
        if (strcmp(words[i], "--config-dir") == 0) folder = words[i + 1];
        if (strcmp(words[i], "--share") == 0) share = words[i + 1];
    }
    if (folder == NULL || share == NULL) return 2;
    char path[1024], line[256], settings[256];
    int port = 0;
    snprintf(path, sizeof path, "%s/config/njmule.properties", folder);
    FILE *file = fopen(path, "r");
    while (file != NULL && fgets(line, sizeof line, file) != NULL) sscanf(line, "net.tcpPort=%d", &port);
    if (port == 0) return 2;
    fclose(file); // or the engine cannot write it anew
    // What it has got is what it gives.
    wchar_t from[1024], to[1024];
    swprintf(to, 1024, L"%hs\\incoming", folder);
    CreateDirectoryW(to, NULL);
    swprintf(from, 1024, L"%hs\\*", share);
    WIN32_FIND_DATAW entry;
    HANDLE list = FindFirstFileW(from, &entry);
    if (list == INVALID_HANDLE_VALUE) return 2;
    do {
        if (entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        swprintf(from, 1024, L"%hs\\%ls", share, entry.cFileName);
        swprintf(to, 1024, L"%hs\\incoming\\%ls", folder, entry.cFileName);
        if (!CopyFileW(from, to, FALSE)) return 2;
    } while (FindNextFileW(list, &entry));
    edk_gate_set((edk_gate_hooks) {check, nobody, found});
    edk_gate_allow_folder(folder);
    snprintf(settings, sizeof settings, "{\"nick\":\"peer\",\"port\":%d,\"kad\":false,\"downloadLimit\":0,\"uploadLimit\":0,\"maxConnections\":50,\"filterLAN\":false}", port);
    char *failure = edk_start(folder, settings, (edk_hooks) {.event = heard});
    if (failure != NULL) { printf("%s\n", failure); return 1; }
    Sleep(INFINITE);
    return 0;
}
