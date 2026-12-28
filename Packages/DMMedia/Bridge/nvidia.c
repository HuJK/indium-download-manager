// NVDEC and NVENC: Linux with a graphics card of NVIDIA's (videohardware.h), whose driver has no VA-API. libavcodec finds the
// driver's libraries when it needs them. (On Windows the same driver is behind Direct3D and Media Foundation.)
#include <libavutil/opt.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "videohardware.h"

static bool decodes(uint32_t coded) { return coded != PIX_MPEG4; }

static const char *encoder(uint32_t coded) { return coded == PIX_H264 ? "h264_nvenc" : coded == PIX_HEVC ? "hevc_nvenc" : NULL; }

static void prepare(AVCodecContext *av, const struct encoder_setup *setup, bool exact) {
    av->pix_fmt = AV_PIX_FMT_NV12;
    av_opt_set(av->priv_data, "rc", exact ? "cbr" : "vbr", 0);
    // Each packet is there before the next picture goes in, and a picture that is asked for begins the stream anew.
    av_opt_set_int(av->priv_data, "zerolatency", 1, 0);
    av_opt_set_int(av->priv_data, "delay", 0, 0);
    av_opt_set_int(av->priv_data, "forced-idr", 1, 0);
    static const char *const profiles[] = {"baseline", "baseline", "main", NULL, "high"};
    if (setup->coded == PIX_H264 && setup->profile >= 0) av_opt_set(av->priv_data, "profile", profiles[setup->profile], 0);
}

// (The last is Windows' Linux environment, whose cards are behind one device.)
static bool is_there(void) { return access("/proc/driver/nvidia/version", F_OK) == 0 || access("/dev/nvidiactl", F_OK) == 0 || access("/dev/dxg", F_OK) == 0; }

static const char *driver(void) {
    static char line[200];
    FILE *f = fopen("/proc/driver/nvidia/version", "r");
    if (!f) return "NVIDIA";
    if (!fgets(line, sizeof(line), f)) line[0] = 0;
    fclose(f);
    line[strcspn(line, "\n")] = 0;
    return line;
}

const struct video_hardware nvidia = {
    .name = "NVIDIA", .decodes = decodes, .device = AV_HWDEVICE_TYPE_CUDA, .pictures = AV_PIX_FMT_CUDA, .encoder = encoder, .prepare = prepare,
    .driver = driver, .is_there = is_there,
};
