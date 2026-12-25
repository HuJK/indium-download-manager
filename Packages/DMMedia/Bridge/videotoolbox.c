// VideoToolbox: iPhones, iPads and Macs (videohardware.h).
#include <VideoToolbox/VideoToolbox.h>
#include <libavutil/opt.h>
#include "videohardware.h"

static bool decodes(uint32_t coded) {
    static dispatch_once_t once;
    static bool has_av1;
    dispatch_once(&once, ^{ has_av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1); });
    return coded == PIX_H264 || coded == PIX_HEVC || coded == PIX_VP9 || (coded == PIX_AV1 && has_av1);
}

static const char *encoder(uint32_t coded) { return coded == PIX_H264 ? "h264_videotoolbox" : coded == PIX_HEVC ? "hevc_videotoolbox" : NULL; }

static void prepare(AVCodecContext *av, const struct encoder_setup *setup, bool exact) {
    av->pix_fmt = AV_PIX_FMT_NV12;
    av->max_b_frames = setup->b_frames;
    av_opt_set_int(av->priv_data, "allow_sw", 1, 0);
    if (exact) av_opt_set_int(av->priv_data, "constant_bit_rate", 1, 0);
    static const int profiles[] = {AV_PROFILE_H264_BASELINE, AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_MAIN, 0, AV_PROFILE_H264_HIGH};
    static const int levels[] = {0, 0, 0, 0, 13, 0, 21, 0, 30, 31, 32, 40, 41, 42, 50, 51};
    if (setup->coded == PIX_H264 && setup->profile >= 0) av->profile = profiles[setup->profile];
    if (setup->coded == PIX_HEVC) av->profile = AV_PROFILE_HEVC_MAIN;
    if (setup->level >= 0 && levels[setup->level]) av_opt_set_int(av->priv_data, "level", levels[setup->level], 0);
}

const struct video_hardware videotoolbox = {
    .name = "VideoToolbox", .decodes = decodes, .device = AV_HWDEVICE_TYPE_VIDEOTOOLBOX, .pictures = AV_PIX_FMT_VIDEOTOOLBOX, .encoder = encoder, .prepare = prepare,
};
