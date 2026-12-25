// Between the parts of IndiumMedia.framework; FFmpeg's changed files include it too.
#ifndef INDIUM_MEDIA_INTERNAL_H
#define INDIUM_MEDIA_INTERNAL_H

#include "indiummedia.h"

#define INDIUM_NOTHING(...) ((void)0)

#ifdef __cplusplus
extern "C" {
#endif

// The host of the run this thread works for; NULL outside of one.
const indium_media_host *indium_media_current(void);
// Whether the run is to end.
int indium_media_stopped(void);
// FFmpeg's log goes to the run that wrote it, and nowhere outside of one. Before its libraries are used.
void indium_media_begin_log(void);
// How much this run logs (av_log_set_level, av_log_get_level).
void indium_media_set_level(int level);
int indium_media_level(void);
// In the place of exit(): ends the run, not the app.
__attribute__((noreturn)) void indium_media_exit(int status);
// A tool introduces itself as the library is loaded. `inside` is one of its variables: all of them are put back to what
// they were before each run, because the tools were made to run once.
void indium_media_register(const char *tool, int (*run)(int, char **), void (*stop)(void), void *inside);

#ifdef __cplusplus
}
#endif

#endif
