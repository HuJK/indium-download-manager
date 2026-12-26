#pragma once
#include <stddef.h>

// Text is UTF-8 and ends with a 0; whoever gets a result frees it with `free`. NULL: there is none.

/// Asks the app's Kotlin side (`Core.call`), on any thread.
char *indium_call(const char *_Nonnull name, const char *_Nonnull json);

/// A line in the system's log.
void indium_log(int priority, const char *_Nonnull text);
