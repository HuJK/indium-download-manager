// Direct3D 11 and Media Foundation: Windows (videohardware.h). Every driver of a graphics card, whoever made it, decodes behind
// the one and encodes behind the other.
#include <libavutil/opt.h>
#include <stdlib.h>
#include "videohardware.h"

static bool decodes(uint32_t coded) { return coded == PIX_H264 || coded == PIX_HEVC || coded == PIX_VP9 || coded == PIX_AV1 || coded == PIX_MPEG2; }

// The system's choice, which is the first card. INDIUM_D3D11_ADAPTER: the one with that number (videotest.c says which there are).
static const char *device_name(int index) { return index == 0 ? getenv("INDIUM_D3D11_ADAPTER") : NULL; }

static const char *encoder(uint32_t coded) { return coded == PIX_H264 ? "h264_mf" : coded == PIX_HEVC ? "hevc_mf" : NULL; }

static void prepare(AVCodecContext *av, const struct encoder_setup *setup, bool exact) {
    av->pix_fmt = AV_PIX_FMT_NV12;
    // Windows' own encoder in software is no better than what is done without hardware. INDIUM_MF_SOFTWARE: for tests where
    // there is no graphics card.
    av_opt_set_int(av->priv_data, "hw_encoding", getenv("INDIUM_MF_SOFTWARE") == NULL, 0);
    av_opt_set(av->priv_data, "rate_control", exact ? "cbr" : setup->peak > setup->bitrate ? "pc_vbr" : "u_vbr", 0);
    // Each picture comes out before the next goes in, and none is left out.
    av->flags |= AV_CODEC_FLAG_LOW_DELAY;
    static const int profiles[] = {AV_PROFILE_H264_BASELINE, AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_MAIN, 0, AV_PROFILE_H264_HIGH};
    if (setup->coded == PIX_H264) av->profile = setup->profile >= 0 ? profiles[setup->profile] : AV_PROFILE_H264_HIGH;
}

const struct video_hardware d3d11 = {
    .name = "Direct3D 11 and Media Foundation", .decodes = decodes, .device = AV_HWDEVICE_TYPE_D3D11VA, .device_name = device_name, .pictures = AV_PIX_FMT_D3D11,
    .encoder = encoder, .prepare = prepare,
};
