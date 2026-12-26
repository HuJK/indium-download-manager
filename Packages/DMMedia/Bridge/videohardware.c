// Which hardware there is on which platform (videohardware.h). An empty list is a platform where libavcodec does everything.
#include "videohardware.h"

#if defined(__APPLE__) && !defined(INDIUM_NO_HARDWARE)
extern const struct video_hardware videotoolbox;
#endif

const struct video_hardware *const video_hardware[] = {
#if defined(__APPLE__) && !defined(INDIUM_NO_HARDWARE)
    &videotoolbox,
#endif
    NULL,
};
