// What was going on when native code ended the app: a memory error, or a library that gave up (abort). It cannot be stopped,
// but it is written down, to be read at the next launch (DMCore, CrashReport.swift).
//
// A thread says whose work it does (a label). What happens in the end needs no memory and takes no lock: a few lines into a file that is
// open already. Then everything goes on as without this, so that the system's own report is the same.
//
// Apple platforms, Linux, Android and Windows.

#ifndef INDIUM_CCRASH_H
#define INDIUM_CCRASH_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define INDIUM_CRASH_LABEL 256

typedef struct { char text[INDIUM_CRASH_LABEL]; } indium_crash_label;

/// Once, before anything else runs: empties `path` and writes there when the time comes. `about` is the first line of it.
/// 0, or an errno.
int indium_crash_begin(const char *path, const char *about);

#if defined(_WIN32)
/// Another part of the program (Java) may have put itself in this one's place meanwhile: it comes first again, and tells the other.
void indium_crash_again(void);
/// Another part of the program found out by itself that something is wrong, and is about to end it all (Java, on its own threads).
void indium_crash_gives_up(void);
#endif

/// The calling thread does this work from now on; one line of text. `before` gets what it did until now, for `leave`; NULL: it does nothing else as
/// long as it lives.
void indium_crash_enter(const char *text, indium_crash_label *before);
void indium_crash_leave(const indium_crash_label *before);

/// Work whose threads are somebody else's, known by a number (0 to 255). NULL: it is over. `whose` is asked, when it ends, for the
/// number of the thread it ended on; less than 0: none.
void indium_crash_group(int number, const char *text);
void indium_crash_ask(int (*whose)(void));

/// Why it is about to end, from who knows (an exception's text).
void indium_crash_note(const char *text);

/// The labels of all work that is going on, each ended by a newline; how many bytes there are, as snprintf.
size_t indium_crash_running(char *out, size_t size);

#ifdef __cplusplus
}
#endif

#endif
