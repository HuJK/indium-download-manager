// The codecs of the video devices (videodevice.c), by FFmpeg's libavcodec: it takes streams apart, puts pictures in order,
// and has the platform's hardware do the work where it can (videohardware.h). What that cannot, or where there is none, it
// does itself; also in the middle of a stream, when the system takes the hardware away (an app that goes to the background).
#include "video.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavutil/cpu.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include "indiumhost.h"
#include "videohardware.h"

#define MAX_KEPT (64u << 20)
#define MAX_HEADERS (64u << 10)
#define REMEMBERED 256

struct codec {
    bool encoder;
    const struct video_hardware *hardware;  // that does the work; NULL: none does
    uint32_t coded;
    AVCodecContext *av;
    AVFrame *frame;    // the picture at hand
    AVPacket *packet;  // the packet at hand
    struct SwsContext *scaler;
    uint64_t highest;

    // While the hardware decodes: what came since a picture that needs no other, to have it decoded again without. As long
    // as any before the last such picture is not out, from the one before.
    AVPacket **kept;
    int kept_count, kept_room;
    size_t kept_size;
    uint8_t *headers;  // the parameter sets there were
    size_t headers_size;
    uint64_t given[REMEMBERED], newest;  // number + 1 of what went out
    AVFrame *waiting[32];                // decoded again, and not out yet
    int waiting_count;
    bool is_finishing;                   // nothing more comes in

    // Encoding without hardware.
    struct encoder_setup setup;
    bool cannot_force;      // a picture that needs no other only begins a stream: for one that is asked for, another is begun
    AVBSFContext *cropper;  // says how much of the pictures is to be seen, where the encoder only takes some sizes
    AVPacket **rest;        // what the last stream still had
    int rest_count, rest_next;
    bool has_begun;

    // While the hardware encodes: the pictures whose packets are not out yet, to have them encoded again.
    AVFrame **held;
    int held_count, held_room;
    int tries;  // to begin again, since the last packet
};

static int thread_count(void) {
    int const count = av_cpu_count();
    return count < 1 ? 1 : count > 4 ? 4 : count;
}

static enum AVCodecID id_of(uint32_t coded) {
    switch (coded) {
        case PIX_H264: return AV_CODEC_ID_H264;
        case PIX_HEVC: return AV_CODEC_ID_HEVC;
        case PIX_VP8: return AV_CODEC_ID_VP8;
        case PIX_VP9: return AV_CODEC_ID_VP9;
        case PIX_AV1: return AV_CODEC_ID_AV1;
        case PIX_MPEG2: return AV_CODEC_ID_MPEG2VIDEO;
        default: return AV_CODEC_ID_MPEG4;
    }
}

// libavcodec's own, not the system's behind its name. For AV1 its own only gives the work to the hardware; without, dav1d does it.
static const AVCodec *find_decoder(uint32_t coded, bool with_hardware) {
    if (coded == PIX_AV1 && !with_hardware) return avcodec_find_decoder_by_name("libdav1d");
    const AVCodec *codec;
    void *place = NULL;
    while ((codec = av_codec_iterate(&place)))
        if (av_codec_is_decoder(codec) && codec->id == id_of(coded) && !codec->wrapper_name) return codec;
    return NULL;
}

static const AVCodec *find_encoder(uint32_t coded) {
    return avcodec_find_encoder_by_name(coded == PIX_H264 ? "libopenh264" : coded == PIX_HEVC ? "libkvazaar" : coded == PIX_VP8 ? "libvpx" : "libvpx-vp9");
}

static uint32_t encoders[5], decoders[8];

static void find_coded(void) {
    static const uint32_t encoded[] = {PIX_H264, PIX_HEVC, PIX_VP8, PIX_VP9}, decoded[] = {PIX_H264, PIX_HEVC, PIX_VP9, PIX_AV1, PIX_VP8, PIX_MPEG2, PIX_MPEG4};
    int count = 0;
    for (size_t i = 0; i < sizeof(encoded) / sizeof(encoded[0]); i++) {
        bool has = find_encoder(encoded[i]) != NULL;
        for (int h = 0; video_hardware[h] && !has; h++) {
            const char *name = video_hardware[h]->encoder(encoded[i]);
            has = name && avcodec_find_encoder_by_name(name);
        }
        if (has) encoders[count++] = encoded[i];
    }
    count = 0;
    for (size_t i = 0; i < sizeof(decoded) / sizeof(decoded[0]); i++) {
        bool has = find_decoder(decoded[i], false) != NULL;
        for (int h = 0; video_hardware[h] && !has; h++) has = video_hardware[h]->decodes(decoded[i]) && find_decoder(decoded[i], true);
        if (has) decoders[count++] = decoded[i];
    }
}

const uint32_t *codec_coded(bool encoder) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, find_coded);
    return encoder ? encoders : decoders;
}

// MARK: Streams

// The next NAL unit of H.264 or HEVC, from its first byte; NULL: none.
static const uint8_t *next_nal(const uint8_t **at, const uint8_t *end, size_t *size) {
    const uint8_t *p = *at;
    while (end - p > 3 && !(p[0] == 0 && p[1] == 0 && p[2] == 1)) p++;
    if (end - p <= 3) return NULL;
    const uint8_t *begin = p += 3;
    while (end - p >= 3 && !(p[0] == 0 && p[1] == 0 && p[2] <= 1)) p++;
    if (end - p < 3) p = end;
    *at = p, *size = (size_t)(p - begin);
    return begin;
}

enum { HOLDS_PICTURE = 1, HOLDS_KEY = 2, HOLDS_HEADERS = 4 };

static int look_nal(uint32_t coded, uint8_t first) {
    if (coded == PIX_H264) {
        int const type = first & 31;
        return type >= 1 && type <= 5 ? HOLDS_PICTURE | (type == 5 ? HOLDS_KEY : 0) : type == 7 || type == 8 ? HOLDS_HEADERS : 0;
    }
    int const type = first >> 1 & 63;
    return type < 32 ? HOLDS_PICTURE | (type >= 16 && type <= 21 ? HOLDS_KEY : 0) : type <= 34 ? HOLDS_HEADERS : 0;
}

// AV1: whether the stream's headers are there, which come with each picture where a stream can begin.
static bool has_sequence(const uint8_t *data, size_t size) {
    for (size_t at = 0; at < size;) {
        uint8_t const first = data[at];
        if ((first >> 3 & 15) == 1) return true;
        if (!(first & 2)) return false;
        at += first & 4 ? 2 : 1;
        uint64_t length = 0;
        for (int i = 0; i < 8 && at < size; i++) {
            length |= (uint64_t)(data[at] & 127) << (7 * i);
            if (!(data[at++] & 128)) break;
        }
        if (at >= size || length > size - at) return false;
        at += (size_t)length;
    }
    return false;
}

static int look(uint32_t coded, const uint8_t *data, size_t size) {
    if (coded == PIX_AV1) return HOLDS_PICTURE | (has_sequence(data, size) ? HOLDS_KEY : 0);
    if (coded == PIX_VP9) {
        // Two bits, the profile's two with the lower first and, for the highest, one more; then whether it only shows another.
        int const profile = (data[0] >> 5 & 1) | (data[0] >> 3 & 2), at = profile == 3 ? 2 : 3;
        return HOLDS_PICTURE | ((data[0] >> at & 1) == 0 && (data[0] >> (at - 1) & 1) == 0 ? HOLDS_KEY : 0);
    }
    if (coded != PIX_H264 && coded != PIX_HEVC) return HOLDS_PICTURE;
    int holds = 0;
    size_t length;
    for (const uint8_t *at = data, *nal; (nal = next_nal(&at, data + size, &length));) holds |= look_nal(coded, nal[0]);
    // An open group of pictures begins with its headers again.
    return holds & HOLDS_HEADERS && holds & HOLDS_PICTURE ? holds | HOLDS_KEY : holds;
}

// memmem(), which Windows does not have.
static bool has_bytes(const uint8_t *in, size_t size, const uint8_t *what, size_t length) {
    for (size_t at = 0; at + length <= size; at++)
        if (memcmp(in + at, what, length) == 0) return true;
    return false;
}

static void keep_headers(struct codec *c, const uint8_t *data, size_t size) {
    size_t length;
    for (const uint8_t *at = data, *nal; (nal = next_nal(&at, data + size, &length));) {
        if (!(look_nal(c->coded, nal[0]) & HOLDS_HEADERS) || length + 4 > MAX_HEADERS) continue;
        if (has_bytes(c->headers, c->headers_size, nal, length)) continue;
        if (!c->headers) c->headers = malloc(MAX_HEADERS);
        if (c->headers_size + length + 4 > MAX_HEADERS) c->headers_size = 0;
        memcpy(c->headers + c->headers_size, "\0\0\0\1", 4);
        memcpy(c->headers + c->headers_size + 4, nal, length);
        c->headers_size += length + 4;
    }
}

static void forget_kept(struct codec *c, int count) {
    for (int i = 0; i < count; i++) {
        c->kept_size -= (size_t)c->kept[i]->size;
        av_packet_free(&c->kept[i]);
    }
    c->kept_count -= count;
    if (c->kept_count) memmove(c->kept, c->kept + count, (size_t)c->kept_count * sizeof(AVPacket *));
}

static bool was_given(struct codec *c, uint64_t number) { return c->given[number % REMEMBERED] == number + 1 || number + REMEMBERED <= c->newest; }

static void keep(struct codec *c, const AVPacket *packet, int holds) {
    if (c->coded == PIX_H264 || c->coded == PIX_HEVC) keep_headers(c, packet->data, (size_t)packet->size);
    if (c->kept_size > MAX_KEPT) forget_kept(c, c->kept_count);
    // No decoder holds back more than 16 pictures: what is missing further behind never was one.
    int done = 0;
    for (int i = 0; holds & HOLDS_KEY && i < c->kept_count; i++) {
        uint64_t const number = (uint64_t)c->kept[i]->pts;
        if (c->kept[i]->flags & AV_PKT_FLAG_KEY) done = i;
        if (!was_given(c, number) && number + 32 > c->newest) break;
        if (i == c->kept_count - 1) done = c->kept_count;
    }
    forget_kept(c, done);
    if (c->kept_count == c->kept_room) {
        c->kept_room = c->kept_room ? c->kept_room * 2 : 64;
        c->kept = realloc(c->kept, (size_t)c->kept_room * sizeof(AVPacket *));
    }
    AVPacket *const own = c->kept[c->kept_count++] = av_packet_clone(packet);
    own->flags = holds & HOLDS_KEY ? AV_PKT_FLAG_KEY : 0;
    c->kept_size += (size_t)packet->size;
}

// MARK: Decoding

static enum AVPixelFormat choose(AVCodecContext *av, const enum AVPixelFormat *formats) {
    const struct codec *c = av->opaque;
    const enum AVPixelFormat *own = formats;
    for (; *own != AV_PIX_FMT_NONE; own++) {
        if (c->hardware && *own == c->hardware->pictures && av->hw_device_ctx) return *own;
        if (!(av_pix_fmt_desc_get(*own)->flags & AV_PIX_FMT_FLAG_HWACCEL)) return *own;
    }
    return AV_PIX_FMT_NONE;
}

static bool try_decoder(struct codec *c, const struct video_hardware *hardware) {
    const AVCodec *codec = find_decoder(c->coded, hardware != NULL);
    if (!codec) return false;
    c->av = avcodec_alloc_context3(codec);
    c->av->opaque = c;
    c->hardware = hardware;
    if (hardware && av_hwdevice_ctx_create(&c->av->hw_device_ctx, hardware->device, NULL, NULL, 0) != 0) goto no;
    c->av->get_format = choose;
    // By slices only: threads that each take a picture hold pictures back.
    c->av->thread_type = FF_THREAD_SLICE;
    c->av->thread_count = thread_count();
    if (codec->wrapper_name) c->av->flags |= AV_CODEC_FLAG_LOW_DELAY;
    // The same pictures on every processor, also where a format leaves some freedom (MPEG-2 and -4).
    c->av->flags |= AV_CODEC_FLAG_BITEXACT;
    // All that a stream cuts off is, on the left as well, not only as much as keeps the memory aligned.
    c->av->flags |= AV_CODEC_FLAG_UNALIGNED;
    // Pictures are held back as long as the stream's level allows, so that none comes out of order at its beginning.
    c->av->strict_std_compliance = FF_COMPLIANCE_STRICT;
    c->av->time_base = c->av->pkt_timebase = (AVRational){1, 1000};
    c->av->max_pixels = (int64_t)MAX_SIDE * MAX_SIDE;
    if (avcodec_open2(c->av, codec, NULL) == 0) return true;
no:
    avcodec_free_context(&c->av);
    c->hardware = NULL;
    return false;
}

static bool begin_decoder(struct codec *c, bool with_hardware) {
    for (int h = 0; with_hardware && video_hardware[h]; h++)
        if (video_hardware[h]->decodes(c->coded) && try_decoder(c, video_hardware[h])) return true;
    return try_decoder(c, NULL);
}

#if defined(__aarch64__) && defined(__linux__)
// The Android emulator on a Mac says that the processor has SVE2, but it has not: nor does it say that it has SVE, without which
// there is no SVE2. (libvpx sees to that itself.)
#include <sys/auxv.h>
void dav1d_set_cpu_flags_mask(unsigned mask);
static void check_processor(void) {
    if (getauxval(AT_HWCAP) & 1u << 22) return;
    dav1d_set_cpu_flags_mask(~(1u << 3 | 1u << 4));
    av_force_cpu_flags(av_get_cpu_flags() & ~(AV_CPU_FLAG_SVE | AV_CPU_FLAG_SVE2));
}
#else
static void check_processor(void) {}
#endif

static void begin_codecs(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    indium_media_begin_log();
    pthread_once(&once, check_processor);
}

struct codec *codec_open_decoder(uint32_t coded) {
    begin_codecs();
    struct codec *c = calloc(1, sizeof(*c));
    c->coded = coded;
    c->frame = av_frame_alloc(), c->packet = av_packet_alloc();
    if (begin_decoder(c, true)) return c;
    codec_close(c);
    return NULL;
}

// The hardware failed: from the last picture that needs no other everything is decoded again without it. False: that is broken, too.
static bool fall_back(struct codec *c, uint64_t number) {
    avcodec_free_context(&c->av);
    if (!begin_decoder(c, false)) return false;
    bool fine = true;
    AVPacket *headers = av_packet_alloc();
    if (c->headers_size && av_new_packet(headers, (int)c->headers_size) == 0) {
        memcpy(headers->data, c->headers, c->headers_size);
        avcodec_send_packet(c->av, headers);
    }
    av_packet_free(&headers);
    for (int i = 0; i < c->kept_count; i++) {
        int const error = avcodec_send_packet(c->av, c->kept[i]);
        if (error && (uint64_t)c->kept[i]->pts == number) fine = false;
        AVFrame *frame = av_frame_alloc();
        while (avcodec_receive_frame(c->av, frame) == 0) {
            if (was_given(c, (uint64_t)frame->pts) || c->waiting_count == 32) {
                av_frame_unref(frame);
                continue;
            }
            c->waiting[c->waiting_count++] = frame;
            frame = av_frame_alloc();
        }
        av_frame_free(&frame);
    }
    forget_kept(c, c->kept_count);
    if (c->is_finishing) avcodec_send_packet(c->av, NULL);
    return fine;
}

// What libavcodec answers when the hardware does not do its work.
static bool is_hardware_error(struct codec *c, int error) { return c->hardware && (error == AVERROR_UNKNOWN || error == AVERROR_EXTERNAL); }

// Brings a picture from the hardware's memory.
static bool fetch(AVFrame *frame) {
    if (!frame->hw_frames_ctx) return true;
    AVFrame *made = av_frame_alloc();
    made->format = ((AVHWFramesContext *)frame->hw_frames_ctx->data)->sw_format;
    if (av_hwframe_map(made, frame, AV_HWFRAME_MAP_READ) != 0) {
        av_frame_free(&made);
        return false;
    }
    av_frame_copy_props(made, frame);
    av_frame_unref(frame);
    av_frame_move_ref(frame, made);
    av_frame_free(&made);
    return true;
}

#if defined(__APPLE__) && TARGET_OS_OSX
// For the tests: the hardware is gone from this packet or picture on (UINT64_MAX: from the end).
static bool is_taken_away(uint64_t number) {
    const char *at = getenv("INDIUM_VIDEO_LOSES_HARDWARE");
    return at && number == strtoull(at, NULL, 10);
}
#else
static bool is_taken_away(uint64_t number) { (void)number; return false; }
#endif

bool codec_decode(struct codec *c, const void *data, size_t size, uint64_t number) {
    if (!c->av || size > INT32_MAX / 2) return false;
    AVPacket *packet = av_packet_alloc();
    // A copy: the guest may write to its buffer meanwhile.
    if (av_new_packet(packet, (int)size) != 0) {
        av_packet_free(&packet);
        return false;
    }
    memcpy(packet->data, data, size);
    packet->pts = packet->dts = (int64_t)number;
    int const holds = look(c->coded, packet->data, size);
    if (c->hardware) keep(c, packet, holds);
    int error = c->hardware && is_taken_away(number) ? AVERROR_UNKNOWN : avcodec_send_packet(c->av, packet);
    av_packet_free(&packet);
    if (is_hardware_error(c, error)) return fall_back(c, number);
    return error == 0 || !(holds & HOLDS_PICTURE);
}

bool codec_stream(struct codec *c, struct picture *picture) {
    if (!c->av || c->av->width <= 0) return false;
    enum AVPixelFormat const format = c->av->sw_pix_fmt != AV_PIX_FMT_NONE ? c->av->sw_pix_fmt : c->av->pix_fmt;
    const AVPixFmtDescriptor *about = av_pix_fmt_desc_get(format);
    if (!about) return false;
    AVFrame like = {.width = c->av->width, .height = c->av->height, .color_range = c->av->color_range, .color_primaries = c->av->color_primaries,
                    .color_trc = c->av->color_trc, .colorspace = c->av->colorspace, .format = format};
    AVFrame *const had = c->frame;
    c->frame = &like;
    *picture = codec_picture(c);
    c->frame = had;
    return true;
}

struct picture codec_picture(struct codec *c) {
    const AVFrame *f = c->frame;
    const AVPixFmtDescriptor *about = av_pix_fmt_desc_get(f->format);
    struct picture p = {.width = f->width, .height = f->height, .depth = about ? about->comp[0].depth : 8};
    // V4L2_COLORSPACE_*, V4L2_YCBCR_ENC_*, V4L2_QUANTIZATION_*, V4L2_XFER_FUNC_*
    switch (f->color_primaries) {
        case AVCOL_PRI_BT709: p.colorspace = 3; break;
        case AVCOL_PRI_BT470BG: p.colorspace = 6; break;
        case AVCOL_PRI_SMPTE170M: case AVCOL_PRI_SMPTE240M: p.colorspace = 1; break;
        case AVCOL_PRI_BT2020: p.colorspace = 10; break;
        case AVCOL_PRI_SMPTE432: p.colorspace = 12; break;
        default: p.colorspace = f->height >= 720 ? 3 : 1;
    }
    p.ycbcr_enc = f->colorspace == AVCOL_SPC_BT709 ? 2 : f->colorspace == AVCOL_SPC_SMPTE170M || f->colorspace == AVCOL_SPC_BT470BG ? 1 : f->colorspace == AVCOL_SPC_BT2020_NCL ? 6 : 0;
    p.quantization = f->color_range == AVCOL_RANGE_JPEG ? 1 : f->color_range == AVCOL_RANGE_MPEG ? 2 : 0;
    p.xfer_func = f->color_trc == AVCOL_TRC_BT709 || f->color_trc == AVCOL_TRC_SMPTE170M || f->color_trc == AVCOL_TRC_BT2020_10 ? 1 : f->color_trc == AVCOL_TRC_IEC61966_2_1 ? 2
        : f->color_trc == AVCOL_TRC_SMPTE2084 ? 7 : 0;
    return p;
}

static enum AVPixelFormat format_of(uint32_t pixels) { return pixels == PIX_NV12 ? AV_PIX_FMT_NV12 : pixels == PIX_P010 ? AV_PIX_FMT_P010LE : AV_PIX_FMT_YUV420P; }

static void planes_of(uint8_t *memory, struct layout l, uint8_t *planes[4], int lines[4]) {
    bool const three = l.pixels == PIX_YUV420;
    planes[0] = memory, planes[1] = memory + (size_t)l.stride * (size_t)l.lines;
    planes[2] = three ? planes[1] + (size_t)(l.stride / 2) * (size_t)(l.lines / 2) : NULL, planes[3] = NULL;
    lines[0] = l.stride, lines[1] = three ? l.stride / 2 : l.stride, lines[2] = three ? l.stride / 2 : 0, lines[3] = 0;
}

// The same picture in another layout.
static void convert(struct codec *c, const AVFrame *from, enum AVPixelFormat format, uint8_t *const planes[4], const int lines[4]) {
    if (from->format == format) {
        av_image_copy(planes, lines, (const uint8_t **)from->data, from->linesize, format, from->width, from->height);
        return;
    }
    c->scaler = sws_getCachedContext(c->scaler, from->width, from->height, from->format, from->width, from->height, format, SWS_BILINEAR | SWS_ACCURATE_RND, NULL, NULL, NULL);
    if (!c->scaler) return;
    const int *colors = sws_getCoefficients(SWS_CS_DEFAULT);
    int const full = from->color_range == AVCOL_RANGE_JPEG;
    sws_setColorspaceDetails(c->scaler, colors, full, colors, full, 0, 1 << 16, 1 << 16);
    sws_scale(c->scaler, (const uint8_t *const *)from->data, from->linesize, 0, from->height, planes, lines);
}

void codec_copy_picture(struct codec *c, void *memory, struct layout layout) {
    uint8_t *planes[4];
    int lines[4];
    planes_of(memory, layout, planes, lines);
    convert(c, c->frame, format_of(layout.pixels), planes, lines);
}

// MARK: Encoding

// What each of the encoders wants that do without hardware.
static void prepare(struct codec *c, AVCodecContext *av, const struct encoder_setup *setup) {
    av->pix_fmt = AV_PIX_FMT_YUV420P;
    av->thread_count = thread_count();
    if (setup->coded == PIX_H264) {
        static const int profiles[] = {AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_MAIN, 0, AV_PROFILE_H264_HIGH};
        av->profile = setup->profile >= 0 ? profiles[setup->profile] : AV_PROFILE_H264_HIGH;
        av_opt_set(av->priv_data, "rc_mode", "bitrate", 0);
        // Its threads each take a part of the picture.
        av->slices = av->thread_count;
        if (setup->gop <= 0) av->gop_size = 0;  // means none but the first
    } else if (setup->coded == PIX_HEVC) {
        // It only takes sizes that are multiples of eight: what is too much is cut off again by whoever decodes it.
        av->width = (av->width + 7) & ~7, av->height = (av->height + 7) & ~7;
        c->cannot_force = true;
        char words[160];
        snprintf(words, sizeof(words), "enable-logging=0,preset=ultrafast,gop=0,owf=0,threads=%d,period=%d", av->thread_count, setup->gop > 0 ? setup->gop : 0);
        av_opt_set(av->priv_data, "kvazaar-params", words, 0);
    } else {
        av_opt_set(av->priv_data, "deadline", "realtime", 0);
        av_opt_set_int(av->priv_data, "cpu-used", 6, 0);
        av_opt_set_int(av->priv_data, "lag-in-frames", 0, 0);
        if (setup->constant) av->rc_min_rate = av->rc_max_rate = setup->bitrate, av->rc_buffer_size = (int)setup->bitrate;
    }
}

static bool begin_cropper(struct codec *c) {
    int const right = c->av->width - c->setup.picture.width, bottom = c->av->height - c->setup.picture.height;
    if (c->cropper || (right == 0 && bottom == 0)) return true;
    const AVBitStreamFilter *filter = av_bsf_get_by_name("hevc_metadata");
    if (!filter || av_bsf_alloc(filter, &c->cropper) != 0) return false;
    c->cropper->par_in->codec_type = AVMEDIA_TYPE_VIDEO;
    c->cropper->par_in->codec_id = AV_CODEC_ID_HEVC;
    av_opt_set_int(c->cropper->priv_data, "crop_right", right, 0);
    av_opt_set_int(c->cropper->priv_data, "crop_bottom", bottom, 0);
    return av_bsf_init(c->cropper) == 0;
}

static bool try_encoder(struct codec *c, const AVCodec *codec, const struct video_hardware *hardware) {
    const struct encoder_setup *setup = &c->setup;
    // Not every encoder can hold a bit rate exactly; then it comes near.
    for (int exact = setup->constant; codec && exact >= 0; exact--) {
        AVCodecContext *av = c->av = avcodec_alloc_context3(codec);
        av->width = setup->picture.width, av->height = setup->picture.height;
        av->framerate = (AVRational){setup->rate, setup->rate_base};
        av->time_base = av_inv_q(av->framerate);
        av->bit_rate = setup->bitrate;
        if (!setup->constant && setup->peak > setup->bitrate) av->rc_max_rate = setup->peak, av->rc_buffer_size = (int)(setup->peak > INT32_MAX ? INT32_MAX : setup->peak);
        av->gop_size = setup->gop > 0 ? setup->gop : INT32_MAX / 2;
        av->max_b_frames = 0;
        const uint8_t colorspace = setup->picture.colorspace;
        av->color_primaries = colorspace == 3 ? AVCOL_PRI_BT709 : colorspace == 1 ? AVCOL_PRI_SMPTE170M : colorspace == 10 ? AVCOL_PRI_BT2020 : AVCOL_PRI_UNSPECIFIED;
        av->colorspace = colorspace == 3 ? AVCOL_SPC_BT709 : colorspace == 1 ? AVCOL_SPC_SMPTE170M : colorspace == 10 ? AVCOL_SPC_BT2020_NCL : AVCOL_SPC_UNSPECIFIED;
        av->color_trc = colorspace == 3 ? AVCOL_TRC_BT709 : colorspace == 1 ? AVCOL_TRC_SMPTE170M : AVCOL_TRC_UNSPECIFIED;
        av->color_range = setup->picture.quantization == 1 ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
        if (hardware) hardware->prepare(av, setup, exact);
        else prepare(c, av, setup);
        if (avcodec_open2(av, codec, NULL) == 0) {
            c->hardware = hardware;
            return hardware || begin_cropper(c);
        }
        avcodec_free_context(&c->av);
        if (!hardware) break;
    }
    return false;
}

static void forget_held(struct codec *c, int index) {
    av_frame_free(&c->held[index]);
    memmove(c->held + index, c->held + index + 1, sizeof(AVFrame *) * (size_t)(--c->held_count - index));
}

static int receive_packet(struct codec *c) {
    int const error = avcodec_receive_packet(c->av, c->packet);
    if (error) return error;
    c->tries = 0;
    for (int i = 0; i < c->held_count; i++)
        if (c->held[i]->pts == c->packet->pts) {
            forget_held(c, i);
            break;
        }
    return 0;
}

// All packets that are done, for codec_next.
static void collect_packets(struct codec *c) {
    while (receive_packet(c) == 0) {
        c->rest = realloc(c->rest, (size_t)(c->rest_count + 1) * sizeof(AVPacket *));
        c->rest[c->rest_count++] = av_packet_clone(c->packet);
        av_packet_unref(c->packet);
    }
}

// Another picture, or NULL: there are no more.
static bool send_picture(struct codec *c, const AVFrame *picture) {
    int error;
    for (int had = -1; (error = avcodec_send_frame(c->av, picture)) == AVERROR(EAGAIN) && had != c->rest_count;) {
        // It takes no more until what is done is out.
        had = c->rest_count;
        collect_packets(c);
    }
    return error == 0;
}

// Another stream, behind what the last one still has.
static bool begin_again(struct codec *c) {
    send_picture(c, NULL);
    collect_packets(c);
    avcodec_free_context(&c->av);
    return try_encoder(c, find_encoder(c->coded), NULL);
}

// What is beyond the picture is as its last column and line: that costs the least.
static void stretch_edges(AVFrame *f, int width, int height) {
    for (int p = 0; p < 3; p++) {
        int const small = p > 0, w = (width + small) >> small, h = (height + small) >> small, full = f->width >> small, lines = f->height >> small, line = f->linesize[p];
        for (int y = 0; y < h; y++) memset(f->data[p] + y * line + w, f->data[p][y * line + w - 1], (size_t)(full - w));
        for (int y = h; y < lines; y++) memcpy(f->data[p] + y * line, f->data[p] + (h - 1) * line, (size_t)full);
    }
}

// Gives the encoder a picture in the way it wants it.
static bool encode(struct codec *c, AVFrame *picture) {
    AVFrame *made = NULL;
    if (picture->format != c->av->pix_fmt || picture->width != c->av->width || picture->height != c->av->height) {
        made = av_frame_alloc();
        made->format = c->av->pix_fmt, made->width = c->av->width, made->height = c->av->height;
        if (av_frame_get_buffer(made, 0) != 0 || av_frame_copy_props(made, picture) != 0) {
            av_frame_free(&made);
            return false;
        }
        convert(c, picture, made->format, made->data, made->linesize);
        if (made->width != picture->width || made->height != picture->height) stretch_edges(made, picture->width, picture->height);
    }
    // libavcodec makes its own copy of a picture whose memory nobody counts.
    bool const fine = send_picture(c, made ? made : picture);
    av_frame_free(&made);
    return fine;
}

// Begins an encoder, with the pictures that are not out yet: the first is one that needs no other.
static bool begin_encoder(struct codec *c) {
    for (int h = 0; video_hardware[h]; h++) {
        const char *name = video_hardware[h]->encoder(c->coded);
        if (name && try_encoder(c, avcodec_find_encoder_by_name(name), video_hardware[h])) break;
    }
    if (!c->av && !try_encoder(c, find_encoder(c->coded), NULL)) return false;
    bool fine = true;
    // One after the other by their numbers: what comes out meanwhile leaves the list.
    for (int64_t last = -1; fine;) {
        int next = 0;
        while (next < c->held_count && c->held[next]->pts <= last) next++;
        if (next == c->held_count) break;
        last = c->held[next]->pts;
        fine = encode(c, c->held[next]);
    }
    while (!c->hardware && c->held_count) forget_held(c, 0);
    return fine && (!c->is_finishing || send_picture(c, NULL));
}

// The hardware failed. Often there is no other: a system takes it away from one app for another, for a moment.
static bool encode_again(struct codec *c) {
    if (c->av) collect_packets(c);
    do {
        avcodec_free_context(&c->av);
        c->hardware = NULL;
        if (c->tries++ >= 3) {
            c->tries = 0;
            return false;
        }
    } while (!begin_encoder(c));
    return true;
}

struct codec *codec_open_encoder(const struct encoder_setup *setup) {
    begin_codecs();
    struct codec *c = calloc(1, sizeof(*c));
    c->encoder = true, c->coded = setup->coded, c->setup = *setup;
    c->frame = av_frame_alloc(), c->packet = av_packet_alloc();
    if (begin_encoder(c)) return c;
    codec_close(c);
    return NULL;
}

bool codec_encode(struct codec *c, const void *memory, struct layout layout, uint64_t number, bool key) {
    // Everything failed: maybe not any more.
    if (!c->av && !encode_again(c)) return false;
    if (key && c->cannot_force && c->has_begun && !begin_again(c)) return false;
    c->has_begun = true;
    AVFrame *frame = av_frame_alloc();
    frame->format = format_of(layout.pixels), frame->width = c->setup.picture.width, frame->height = c->setup.picture.height;
    planes_of((uint8_t *)(uintptr_t)memory, layout, frame->data, frame->linesize);
    frame->pts = (int64_t)number;
    frame->pict_type = key ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    frame->color_range = c->av->color_range, frame->color_primaries = c->av->color_primaries, frame->color_trc = c->av->color_trc, frame->colorspace = c->av->colorspace;
    bool fine = true;
    if (c->hardware) {
        // The guest has its buffer back before the packet is there: this makes a copy, as nobody counts that memory.
        AVFrame *own = av_frame_alloc();
        fine = av_frame_ref(own, frame) == 0;
        av_frame_free(&frame);
        frame = own;
        if (c->held_count == c->held_room) c->held = realloc(c->held, (size_t)(c->held_room += 32) * sizeof(AVFrame *));
        if (fine) c->held[c->held_count++] = av_frame_clone(frame);
    }
    if (fine && ((c->hardware && is_taken_away(number)) || !encode(c, frame))) fine = c->hardware && encode_again(c);
    av_frame_free(&frame);
    return fine;
}

const void *codec_packet(struct codec *c, size_t *size) {
    *size = (size_t)c->packet->size;
    return c->packet->data;
}

// MARK: Both

void codec_finish(struct codec *c) {
    c->is_finishing = true;
    if (!c->av) return;
    bool const is_gone = c->hardware && is_taken_away(UINT64_MAX);
    if (c->encoder) {
        if ((is_gone || !send_picture(c, NULL)) && c->hardware) encode_again(c);
    } else if (is_hardware_error(c, is_gone ? AVERROR_UNKNOWN : avcodec_send_packet(c->av, NULL))) fall_back(c, UINT64_MAX);
}

enum codec_next codec_next(struct codec *c, uint64_t *number, uint32_t *kind) {
    if (c->encoder) {
        av_packet_unref(c->packet);
        if (c->rest_next < c->rest_count) {
            av_packet_move_ref(c->packet, c->rest[c->rest_next]);
            av_packet_free(&c->rest[c->rest_next++]);
            if (c->rest_next == c->rest_count) c->rest_next = c->rest_count = 0;
        } else {
            if (!c->av) return c->is_finishing ? CODEC_ENDED : CODEC_WAITS;
            int const error = receive_packet(c);
            if (error == AVERROR(EAGAIN)) return CODEC_WAITS;
            if (error == AVERROR_EOF || (error && !c->hardware)) return CODEC_ENDED;
            if (error) {
                encode_again(c);
                return codec_next(c, number, kind);
            }
        }
        if (c->cropper && (av_bsf_send_packet(c->cropper, c->packet) != 0 || av_bsf_receive_packet(c->cropper, c->packet) != 0)) return CODEC_ENDED;
        *number = (uint64_t)c->packet->pts;
        *kind = c->packet->flags & AV_PKT_FLAG_KEY ? BUF_KEYFRAME : *number < c->highest ? BUF_BFRAME : BUF_PFRAME;
        if (*number > c->highest) c->highest = *number;
        return CODEC_HAS;
    }
    av_frame_unref(c->frame);
    if (c->waiting_count > 0) {
        av_frame_move_ref(c->frame, c->waiting[0]);
        av_frame_free(&c->waiting[0]);
        memmove(c->waiting, c->waiting + 1, sizeof(AVFrame *) * (size_t)--c->waiting_count);
    } else {
        if (!c->av) return CODEC_ENDED;
        int error;
        while ((error = avcodec_receive_frame(c->av, c->frame)) != 0 || !fetch(c->frame)) {
            if (error == AVERROR(EAGAIN)) return CODEC_WAITS;
            if (error == AVERROR_EOF) return CODEC_ENDED;
            // One that cannot be decoded; there may be others behind it.
            if (!error || is_hardware_error(c, error)) {
                av_frame_unref(c->frame);
                fall_back(c, UINT64_MAX);
                return codec_next(c, number, kind);
            }
        }
    }
    *number = (uint64_t)c->frame->pts;
    *kind = c->frame->flags & AV_FRAME_FLAG_KEY ? BUF_KEYFRAME : c->frame->pict_type == AV_PICTURE_TYPE_B ? BUF_BFRAME : BUF_PFRAME;
    c->given[*number % REMEMBERED] = *number + 1;
    if (*number > c->newest) c->newest = *number;
    return CODEC_HAS;
}

static void drop_waiting(struct codec *c) {
    for (int i = 0; i < c->waiting_count; i++) av_frame_free(&c->waiting[i]);
    c->waiting_count = 0;
}

void codec_flush(struct codec *c) {
    c->is_finishing = false;
    while (c->held_count) forget_held(c, 0);
    forget_kept(c, c->kept_count);
    drop_waiting(c);
    av_frame_unref(c->frame);
    if (c->av) avcodec_flush_buffers(c->av);
}

void codec_close(struct codec *c) {
    while (c->held_count) forget_held(c, 0);
    free(c->held);
    forget_kept(c, c->kept_count);
    drop_waiting(c);
    while (c->rest_next < c->rest_count) av_packet_free(&c->rest[c->rest_next++]);
    free(c->rest);
    av_bsf_free(&c->cropper);
    free(c->kept);
    free(c->headers);
    av_frame_free(&c->frame);
    av_packet_free(&c->packet);
    avcodec_free_context(&c->av);
    sws_freeContext(c->scaler);
    free(c);
}
