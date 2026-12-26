#pragma once
#include <stdbool.h>
#include <stddef.h>

/// Reads XML and says what is in it, in its order. Names are as they are written, with their prefix.
/// - Parameter attributes: a name, its value, the next name, ..., NULL.
/// - Returns: whether it is well formed. If not, what is before the mistake has been said.
bool indium_xml_read(const char *data, size_t length, void *to,
                     void (*began)(void *to, const char *name, const char *const *attributes),
                     void (*text)(void *to, const char *text, size_t length),
                     void (*ended)(void *to, const char *name));
