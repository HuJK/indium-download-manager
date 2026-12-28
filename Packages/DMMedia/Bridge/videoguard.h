// What the driver of a graphics card can do to the app (videocodec.c). On Windows and Linux it works inside of this process: its
// fault ends the app, and what it never comes back from hangs. So another process tries first, once in each run of the app and for
// each kind of work, a few pictures long; what does not come to its end there is not done by the hardware here. And what ended the
// app all the same is written down, and not used again by the same driver. (The kernel's drivers, Apple's and Android's work
// elsewhere: what happens to them is an error like others.)
#ifndef INDIUM_VIDEO_GUARD_H
#define INDIUM_VIDEO_GUARD_H

#include "videohardware.h"

struct guarded;

#if defined(_WIN32) || (defined(__linux__) && !defined(__ANDROID__))

// Before anything of the hardware's is called for a stream; `setup` is an encoder's. False: it is not to be used for that. It is
// at work until `guard_end`, which has nothing to do with whether it then can do it.
bool guard_begin(struct guarded **work, const struct video_hardware *hardware, uint32_t coded, const struct encoder_setup *setup);
void guard_end(struct guarded **work);
// For the tests: at this packet or picture the driver ends the app (INDIUM_VIDEO_FAULT).
void guard_test(const struct guarded *work, uint64_t number);

#else

static inline bool guard_begin(struct guarded **work, const struct video_hardware *hardware, uint32_t coded, const struct encoder_setup *setup) {
    (void)work, (void)hardware, (void)coded, (void)setup;
    return true;
}
static inline void guard_end(struct guarded **work) { (void)work; }
static inline void guard_test(const struct guarded *work, uint64_t number) { (void)work, (void)number; }

#endif
#endif
