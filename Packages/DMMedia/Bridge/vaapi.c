// VA-API: Linux with a graphics card of Intel's or AMD's (videohardware.h). valibrary.c finds the system's libva.
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vaapi.h>
#include <libavutil/opt.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "videohardware.h"

static bool decodes(uint32_t coded) { return coded != PIX_MPEG4; }

// The first may be of a card without VA-API (NVIDIA's): each is tried. INDIUM_VAAPI_DEVICE: only that one.
static const char *device_name(int index) {
    const char *own = getenv("INDIUM_VAAPI_DEVICE");
    if (own) return index == 0 ? own : NULL;
    static const char *const names[] = {"/dev/dri/renderD128", "/dev/dri/renderD129", "/dev/dri/renderD130", "/dev/dri/renderD131", NULL};
    return names[index];
}

static const char *encoder(uint32_t coded) {
    return coded == PIX_H264 ? "h264_vaapi" : coded == PIX_HEVC ? "hevc_vaapi" : coded == PIX_VP8 ? "vp8_vaapi" : coded == PIX_VP9 ? "vp9_vaapi" : NULL;
}

static void prepare(AVCodecContext *av, const struct encoder_setup *setup, bool exact) {
    av->pix_fmt = AV_PIX_FMT_NV12;
    av_opt_set(av->priv_data, "rc_mode", exact ? "CBR" : "VBR", 0);
    if (!exact && av->rc_max_rate <= setup->bitrate) av->rc_max_rate = setup->bitrate * 2, av->rc_buffer_size = (int)(setup->bitrate > INT32_MAX / 2 ? INT32_MAX : setup->bitrate * 2);
    // Each packet is there before the next picture goes in.
    av_opt_set_int(av->priv_data, "async_depth", 1, 0);
    static const int profiles[] = {AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_MAIN, 0, AV_PROFILE_H264_HIGH};
    if (setup->coded == PIX_H264 && setup->profile >= 0) av->profile = profiles[setup->profile];
    if (setup->coded == PIX_HEVC) av->profile = AV_PROFILE_HEVC_MAIN;
}

static bool is_there(void) {
    for (int i = 0; device_name(i); i++)
        if (access(device_name(i), F_OK) == 0) return true;
    return false;
}

static const char *driver(void) {
    static char name[200];
    AVBufferRef *device = NULL;
    for (int i = 0; device_name(i) && !device; i++) av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VAAPI, device_name(i), NULL, 0);
    if (!device) return "VA-API";
    const char *says = vaQueryVendorString(((AVVAAPIDeviceContext *)((AVHWDeviceContext *)device->data)->hwctx)->display);
    snprintf(name, sizeof(name), "%s", says ? says : "VA-API");
    av_buffer_unref(&device);
    return name;
}

const struct video_hardware vaapi = {
    .name = "VA-API", .decodes = decodes, .device = AV_HWDEVICE_TYPE_VAAPI, .device_name = device_name, .pictures = AV_PIX_FMT_VAAPI,
    .encoder = encoder, .uploads = true, .prepare = prepare, .driver = driver, .is_there = is_there,
};
