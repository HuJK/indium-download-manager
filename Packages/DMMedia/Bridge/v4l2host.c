// The system's own /dev/video*: Linux on chips that have a codec beside the processor, as single-board computers and some
// laptops with ARM do (videohardware.h). They are what this library offers its guests: "stateful" devices, which take whole
// pictures and need nobody to take a stream apart. ("Stateless" ones, which do, are not used.)
#include <errno.h>
#include <fcntl.h>
#include <linux/videodev2.h>
#include <pthread.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include "videohardware.h"

bool video_headers(enum AVCodecID id, const uint8_t *data, int size, AVFrame *says);

static struct { uint32_t coded, pixels; const char *name; bool decodes, encodes; } codecs[] = {
    {PIX_H264, V4L2_PIX_FMT_H264, "h264_v4l2m2m", false, false},
    {PIX_HEVC, V4L2_PIX_FMT_HEVC, "hevc_v4l2m2m", false, false},
    {PIX_VP8, V4L2_PIX_FMT_VP8, "vp8_v4l2m2m", false, false},
    {PIX_VP9, V4L2_PIX_FMT_VP9, "vp9_v4l2m2m", false, false},
};
#define COUNT (int)(sizeof(codecs) / sizeof(codecs[0]))

static void look_at(int device) {
    struct v4l2_capability about = {0};
    if (ioctl(device, VIDIOC_QUERYCAP, &about) != 0) return;
    uint32_t const can = about.capabilities & V4L2_CAP_DEVICE_CAPS ? about.device_caps : about.capabilities;
    if (!(can & (V4L2_CAP_VIDEO_M2M | V4L2_CAP_VIDEO_M2M_MPLANE))) return;
    bool const planes = can & V4L2_CAP_VIDEO_M2M_MPLANE;
    uint32_t const takes = planes ? V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE : V4L2_BUF_TYPE_VIDEO_OUTPUT;
    uint32_t const gives = planes ? V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE : V4L2_BUF_TYPE_VIDEO_CAPTURE;
    for (int side = 0; side < 2; side++)
        for (uint32_t i = 0; i < 64; i++) {
            struct v4l2_fmtdesc format = {.index = i, .type = side ? gives : takes};
            if (ioctl(device, VIDIOC_ENUM_FMT, &format) != 0) break;
            for (int c = 0; c < COUNT; c++)
                if (codecs[c].pixels == format.pixelformat) *(side ? &codecs[c].encodes : &codecs[c].decodes) = true;
        }
}

static void look(void) {
    for (int i = 0; i < 64; i++) {
        char path[32];
        snprintf(path, sizeof(path), "/dev/video%d", i);
        int const device = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (device < 0) continue;
        look_at(device);
        close(device);
    }
}

static const char *find(uint32_t coded, bool encoder) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, look);
    for (int i = 0; i < COUNT; i++)
        if (codecs[i].coded == coded) return (encoder ? codecs[i].encodes && coded != PIX_VP9 : codecs[i].decodes) ? codecs[i].name : NULL;
    return NULL;
}

static const char *decoder(uint32_t coded) { return find(coded, false); }
static bool decodes(uint32_t coded) { return decoder(coded) != NULL; }
static const char *encoder(uint32_t coded) { return find(coded, true); }

static void prepare(AVCodecContext *av, const struct encoder_setup *setup, bool exact) {
    (void)exact;
    av->pix_fmt = AV_PIX_FMT_NV12;
    static const int profiles[] = {AV_PROFILE_H264_BASELINE, AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_MAIN, 0, AV_PROFILE_H264_HIGH};
    if (setup->coded == PIX_H264 && setup->profile >= 0) av->profile = profiles[setup->profile];
}

const struct video_hardware v4l2host = {
    .name = "V4L2", .decodes = decodes, .decoder = decoder, .headers = video_headers, .encoder = encoder, .prepare = prepare, .later = true,
};
