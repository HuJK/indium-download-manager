// System calls that Swift's own C library modules leave out.
#include "csystem.h"

#ifdef __linux__
#include <sys/vfs.h>

uint32_t indium_fs_number(const char *path) {
    struct statfs volume;
    return statfs(path, &volume) == 0 ? (uint32_t) volume.f_type : 0;
}
#else
uint32_t indium_fs_number(const char *path) {
    (void) path;
    return 0;
}
#endif
