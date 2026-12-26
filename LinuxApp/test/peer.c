// Another ed2k user for the tests of Packages/Ed2kKit (INDIUM_NJMULE), on the same library, in a process of its own: it takes the
// words that njMule's own program is given there. peer --config-dir FOLDER --share FOLDER [...]
#include "../../Packages/Ed2kKit/Bridge/ed2kbridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void edk_gate_allow_folder(const char *path);

static void heard(const char *json) { printf("%s\n", json); fflush(stdout); }

int main(int count, char **words) {
    const char *folder = NULL, *share = NULL;
    for (int i = 1; i + 1 < count; i++) {
        if (strcmp(words[i], "--config-dir") == 0) folder = words[i + 1];
        if (strcmp(words[i], "--share") == 0) share = words[i + 1];
    }
    if (folder == NULL || share == NULL) return 2;
    char path[4096], line[256], settings[256];
    int port = 0;
    snprintf(path, sizeof path, "%s/config/njmule.properties", folder);
    FILE *file = fopen(path, "r");
    while (file != NULL && fgets(line, sizeof line, file) != NULL) sscanf(line, "net.tcpPort=%d", &port);
    // What it has got is what it gives.
    snprintf(path, sizeof path, "mkdir -p '%s/incoming' && cp '%s'/* '%s/incoming/'", folder, share, folder);
    if (port == 0 || system(path) != 0) return 2;
    edk_gate_allow_folder(folder);
    snprintf(settings, sizeof settings, "{\"nick\":\"peer\",\"port\":%d,\"kad\":false,\"downloadLimit\":0,\"uploadLimit\":0,\"maxConnections\":50,\"filterLAN\":false}", port);
    char *failure = edk_start(folder, settings, (edk_hooks) {.event = heard});
    if (failure != NULL) { printf("%s\n", failure); return 1; }
    pause();
    return 0;
}
