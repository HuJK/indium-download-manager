// In the place of runs.cpp where only the video devices are built (build-platform.sh): FFmpeg's log goes nowhere, for no run
// is there to have it. INDIUM_VIDEO_LOG: what is said of the codecs goes to stderr.
#include <libavutil/avutil.h>
#include <libavutil/log.h>
#include <pthread.h>
#include <stdlib.h>
#include "indiumhost.h"

static void nowhere(void *context, int level, const char *format, va_list words) { (void)context, (void)level, (void)format, (void)words; }

static void begin(void) {
    if (!getenv("INDIUM_VIDEO_LOG")) av_log_set_callback(nowhere);
}

void indium_media_begin_log(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, begin);
}

const char *indium_media_version(void) { return av_version_info(); }
