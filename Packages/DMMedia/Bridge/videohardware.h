// The hardware under the codecs of the video devices (videocodec.c): one table for each way to use it. They are asked in the
// order of `video_hardware`, for every codec and on the machine it runs on; what none of them does, or one stops doing in the
// middle of a stream, is done without. A platform's own goes into a file of its own, and into the list (videohardware.c).
#ifndef INDIUM_VIDEO_HARDWARE_H
#define INDIUM_VIDEO_HARDWARE_H

#include <libavcodec/avcodec.h>
#include "video.h"

struct video_hardware {
    const char *name;  // for the log

    // Decoding: libavcodec's own decoder takes the stream apart, and has this do the rest (a "hwaccel").
    // Whether this machine's can. It is asked for every stream: what takes long to find out is to be remembered.
    bool (*decodes)(uint32_t coded);
    enum AVHWDeviceType device;
    enum AVPixelFormat pictures;

    // Encoding: the name of libavcodec's encoder that uses it; NULL: it does not.
    const char *(*encoder)(uint32_t coded);
    // What that wants beyond what every encoder is told. `exact`: to hold the bit rate; it is tried without when that fails.
    void (*prepare)(AVCodecContext *av, const struct encoder_setup *setup, bool exact);
};

// NULL behind the last.
extern const struct video_hardware *const video_hardware[];

#endif
