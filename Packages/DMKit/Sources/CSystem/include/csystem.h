#ifndef INDIUM_CSYSTEM_H
#define INDIUM_CSYSTEM_H

#include <stdint.h>

/// The number of the file system a path is on (`linux/magic.h`); 0 when nobody knows, and on systems that have no such numbers.
uint32_t indium_fs_number(const char *path);

#endif
