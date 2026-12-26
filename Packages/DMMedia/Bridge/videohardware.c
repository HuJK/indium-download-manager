// Which hardware there is on which platform, in the order it is asked (videohardware.h). An empty list is a platform where
// libavcodec does everything.
#include "videohardware.h"

extern const struct video_hardware videotoolbox, mediacodec, d3d11, vaapi, nvidia, v4l2host;

const struct video_hardware *const video_hardware[] = {
#if defined(INDIUM_NO_HARDWARE)
#elif defined(__APPLE__)
    &videotoolbox,
#elif defined(__ANDROID__)
    &mediacodec,
#elif defined(_WIN32)
    &d3d11,
#elif defined(__linux__)
    &vaapi, &nvidia, &v4l2host,
#endif
    NULL,
};
