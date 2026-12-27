// MediaCodec: Android (videohardware.h). The system picks one of its decoders and encoders, the hardware's before its own
// software. A name for what comes in and out is all that libavcodec adds.
#include <libavutil/opt.h>
#include <media/NdkMediaCodec.h>
#include <pthread.h>
#include <string.h>
#include "videohardware.h"

bool video_headers(enum AVCodecID id, const uint8_t *data, int size, AVFrame *says);

// Without MPEG-2, which few have, and MPEG-4: Android's own decoder does not know pictures between two others, and gives wrong
// ones instead without a word.
static const struct { uint32_t coded; const char *type, *decoder, *encoder; } codecs[] = {
    {PIX_H264, "video/avc", "h264_mediacodec", "h264_mediacodec"},
    {PIX_HEVC, "video/hevc", "hevc_mediacodec", "hevc_mediacodec"},
    {PIX_VP8, "video/x-vnd.on2.vp8", "vp8_mediacodec", "vp8_mediacodec"},
    {PIX_VP9, "video/x-vnd.on2.vp9", "vp9_mediacodec", "vp9_mediacodec"},
    {PIX_AV1, "video/av01", "av1_mediacodec", NULL},
};
#define COUNT (int)(sizeof(codecs) / sizeof(codecs[0]))
static bool has_decoder[COUNT], has_encoder[COUNT], passes_over[COUNT];

static bool is_called(AMediaCodec *codec, const char *what) {
    char *name = NULL;
    bool const is = AMediaCodec_getName(codec, &name) == AMEDIA_OK && name && strcmp(name, what) == 0;
    if (name) AMediaCodec_releaseName(codec, name);
    return is;
}

static bool is_there(AMediaCodec *codec) {
    if (!codec) return false;
    // The emulator's HEVC decoder gives pictures between two others the time of another one, and nothing at all for a stream
    // with delimiters.
    bool const is_wrong = is_called(codec, "c2.goldfish.hevc.decoder");
    AMediaCodec_delete(codec);
    return !is_wrong;
}

static void look(void) {
    for (int i = 0; i < COUNT; i++) {
        has_decoder[i] = is_there(AMediaCodec_createDecoderByType(codecs[i].type));
        AMediaCodec *const encoder = codecs[i].encoder ? AMediaCodec_createEncoderByType(codecs[i].type) : NULL;
        // Android's own for HEVC does not hear it, in Android 10 at least.
        passes_over[i] = encoder && is_called(encoder, "c2.android.hevc.encoder");
        has_encoder[i] = is_there(encoder);
    }
}

static const char *find(uint32_t coded, bool encoder) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, look);
    for (int i = 0; i < COUNT; i++)
        if (codecs[i].coded == coded) return encoder ? has_encoder[i] ? codecs[i].encoder : NULL : has_decoder[i] ? codecs[i].decoder : NULL;
    return NULL;
}

static const char *decoder(uint32_t coded) { return find(coded, false); }
static bool decodes(uint32_t coded) { return decoder(coded) != NULL; }
static const char *encoder(uint32_t coded) { return find(coded, true); }

static bool only_begins(uint32_t coded) {
    for (int i = 0; i < COUNT; i++)
        if (codecs[i].coded == coded) return encoder(coded) && passes_over[i];
    return false;
}

static void prepare(AVCodecContext *av, const struct encoder_setup *setup, bool exact) {
    // The one layout that every encoder has to take.
    av->pix_fmt = AV_PIX_FMT_NV12;
    av_opt_set(av->priv_data, "bitrate_mode", exact ? "cbr" : "vbr", 0);
    // This is in whole seconds there: an hour, and what is due before is asked for.
    av->gop_size = setup->rate / (setup->rate_base > 0 ? setup->rate_base : 1) * 3600;
    // An app cannot count on more than these from a device.
    if (setup->coded == PIX_H264) av->profile = setup->profile == 0 || setup->profile == 1 ? AV_PROFILE_H264_CONSTRAINED_BASELINE : AV_PROFILE_UNKNOWN;
}

const struct video_hardware mediacodec = {
    .name = "MediaCodec", .decodes = decodes, .decoder = decoder, .headers = video_headers, .encoder = encoder, .prepare = prepare, .loose_gop = true, .only_begins = only_begins, .later = true,
};
