// The hardware under the codecs of the video devices (videocodec.c): one table for each way to use it. They are asked in the
// order of `video_hardware`, for every stream and on the machine it runs on; what none of them does, or one stops doing in the
// middle of a stream, is done without. A platform's own goes into a file of its own, and into the list (videohardware.c).
#ifndef INDIUM_VIDEO_HARDWARE_H
#define INDIUM_VIDEO_HARDWARE_H

#include <libavcodec/avcodec.h>
#include "video.h"

struct video_hardware {
    const char *name;  // for the log, and for INDIUM_VIDEO_HARDWARE

    // Whether this machine's can decode that at all; NULL: none can. It is asked for every stream: what takes long to find out
    // is to be remembered. What only turns out with the stream (a size, a profile) is no matter: another way is taken then.
    bool (*decodes)(uint32_t coded);
    // There are two kinds. Either libavcodec's own decoder takes the stream apart, and a device does the rest (a "hwaccel"),
    // which gives pictures of its own format.
    enum AVHWDeviceType device;
    // Which one, the first being the one that can be opened; NULL behind the last. Without this: the system's choice.
    const char *(*device_name)(int index);
    enum AVPixelFormat pictures;
    // Or the system has a whole decoder: the name of libavcodec's that passes everything on to it. It is opened when a picture
    // that needs no other says how large the stream's are.
    const char *(*decoder)(uint32_t coded);
    // Reads that from the packet (`says`: width, height, format, color_*; crop_left and crop_top are only 0 or
    // not), which is in no decoder yet (videoheaders.c).
    bool (*headers)(enum AVCodecID id, const uint8_t *data, int size, AVFrame *says);

    // The name of libavcodec's encoder that uses it; NULL: it encodes nothing, or not this.
    const char *(*encoder)(uint32_t coded);
    // It takes pictures only in the memory of `device`, as `pictures`.
    bool uploads;
    // What it wants beyond what every encoder is told. `exact`: to hold the bit rate; it is tried without when that fails.
    void (*prepare)(AVCodecContext *av, const struct encoder_setup *setup, bool exact);

    // It does not count pictures: whenever one that needs no other is due (setup->gop), it is asked for one.
    bool loose_gop;
    // Its encoder for that passes over being asked for one: only its first picture needs no other. NULL: none does.
    bool (*only_begins)(uint32_t coded);

    // Its driver works inside of this process, and can end it or never come back: another process tries it first (videoguard.h).
    // Which one it is, and of which version; it is asked for that when it has worked. NULL: it is the kernel's, or a process of the
    // system's.
    const char *(*driver)(void);
    // With `driver`: whether there may be a card for it, found out without the driver. NULL: always.
    bool (*is_there)(void);

    // It works while nobody waits for it, and does not say when something is done: it has to be asked again.
    bool later;
};

// NULL behind the last.
extern const struct video_hardware *const video_hardware[];

#endif
