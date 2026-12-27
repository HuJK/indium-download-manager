#pragma once
#include <stddef.h>

// Text is UTF-8 and ends with a 0; whoever gets a result frees it with `free`. NULL: there is none.

/// Asks the app's Kotlin side (`Core.call`), on any thread.
char *indium_call(const char *_Nonnull name, const char *_Nonnull json);

/// A line in the system's log.
void indium_log(int priority, const char *_Nonnull text);

#ifdef INDIUM_TESTS
/// What each of the system's calls for files answers in a folder, a line for each step (files_test.c). Not to be freed.
const char *_Nonnull indium_files_test(const char *_Nonnull folder);
#endif
