// The codecs of the video devices (videodevice.c), by FFmpeg's libavcodec: it takes streams apart, puts pictures in order,
// and has VideoToolbox do the work where it can. What VideoToolbox cannot, it does itself; also in the middle of a stream,
// when the system takes the hardware away (an app that goes to the background).
#include "video.h"
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include <VideoToolbox/VideoToolbox.h>
#include "indiumhost.h"

#define MAX_KEPT (64u << 20)
#define MAX_HEADERS (64u << 10)
#define REMEMBERED 256

struct codec {
    bool encoder, hardware;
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
};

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

static const uint32_t encoders[] = {PIX_H264, PIX_HEVC, PIX_VP8, PIX_VP9, 0};
static const uint32_t decoders[] = {PIX_H264, PIX_HEVC, PIX_VP9, PIX_VP8, PIX_MPEG2, PIX_MPEG4, 0};
// There is no other way for AV1 here than the hardware's.
static const uint32_t decoders_av1[] = {PIX_H264, PIX_HEVC, PIX_VP9, PIX_AV1, PIX_VP8, PIX_MPEG2, PIX_MPEG4, 0};

const uint32_t *codec_coded(bool encoder) {
    if (encoder) return encoders;
    static dispatch_once_t once;
    static bool has_av1;
    dispatch_once(&once, ^{ has_av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1); });
    return has_av1 ? decoders_av1 : decoders;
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

static int look(uint32_t coded, const uint8_t *data, size_t size) {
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

static void keep_headers(struct codec *c, const uint8_t *data, size_t size) {
    size_t length;
    for (const uint8_t *at = data, *nal; (nal = next_nal(&at, data + size, &length));) {
        if (!(look_nal(c->coded, nal[0]) & HOLDS_HEADERS) || length + 4 > MAX_HEADERS) continue;
        if (c->headers_size && memmem(c->headers, c->headers_size, nal, length)) continue;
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
    const enum AVPixelFormat *own = formats;
    for (; *own != AV_PIX_FMT_NONE; own++) {
        if (*own == AV_PIX_FMT_VIDEOTOOLBOX && av->hw_device_ctx) return *own;
        if (!(av_pix_fmt_desc_get(*own)->flags & AV_PIX_FMT_FLAG_HWACCEL)) return *own;
    }
    return AV_PIX_FMT_NONE;
}

static bool begin_decoder(struct codec *c, bool hardware) {
    const AVCodec *codec = NULL;
    void *place = NULL;
    // FFmpeg's own, not the system's behind its name.
    while ((codec = av_codec_iterate(&place)))
        if (av_codec_is_decoder(codec) && codec->id == id_of(c->coded) && !codec->wrapper_name) break;
    if (!codec) return false;
    c->av = avcodec_alloc_context3(codec);
    c->hardware = hardware && av_hwdevice_ctx_create(&c->av->hw_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) == 0;
    c->av->get_format = choose;
    // By slices only: threads that each take a picture hold pictures back.
    c->av->thread_type = FF_THREAD_SLICE;
    c->av->thread_count = 4;
    // Pictures are held back as long as the stream's level allows, so that none comes out of order at its beginning.
    c->av->strict_std_compliance = FF_COMPLIANCE_STRICT;
    c->av->time_base = c->av->pkt_timebase = (AVRational){1, 1000};
    c->av->max_pixels = (int64_t)MAX_SIDE * MAX_SIDE;
    if (avcodec_open2(c->av, codec, NULL) == 0) return true;
    avcodec_free_context(&c->av);
    return false;
}

struct codec *codec_open_decoder(uint32_t coded) {
    indium_media_begin_log();
    struct codec *c = calloc(1, sizeof(*c));
    c->coded = coded;
    c->frame = av_frame_alloc(), c->packet = av_packet_alloc();
    if (begin_decoder(c, coded == PIX_H264 || coded == PIX_HEVC || coded == PIX_VP9 || coded == PIX_AV1)) return c;
    codec_close(c);
    return NULL;
}

// The hardware failed: from the last picture that needs no other everything is decoded again without it. False: that is broken, too.
static bool fall_back(struct codec *c, uint64_t number) {
    avcodec_free_context(&c->av);
    if (c->coded == PIX_AV1 || !begin_decoder(c, false)) return false;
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
    return fine;
}

// What VideoToolbox answers when it does not do its work.
static bool is_hardware_error(struct codec *c, int error) { return c->hardware && (error == AVERROR_UNKNOWN || error == AVERROR_EXTERNAL); }

#if TARGET_OS_OSX
// For the tests: the hardware is gone from this packet on.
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
    enum AVPixelFormat const format = f->hw_frames_ctx ? ((AVHWFramesContext *)f->hw_frames_ctx->data)->sw_format : f->format;
    const AVPixFmtDescriptor *about = av_pix_fmt_desc_get(format);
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
    AVFrame *mapped = NULL;
    const AVFrame *from = c->frame;
    if (from->hw_frames_ctx) {
        mapped = av_frame_alloc();
        if (av_hwframe_map(mapped, from, AV_HWFRAME_MAP_READ) != 0) {
            av_frame_free(&mapped);
            return;
        }
        mapped->color_range = from->color_range;
        from = mapped;
    }
    convert(c, from, format_of(layout.pixels), planes, lines);
    av_frame_free(&mapped);
}

// MARK: Encoding

struct codec *codec_open_encoder(const struct encoder_setup *setup) {
    indium_media_begin_log();
    const char *const name = setup->coded == PIX_H264 ? "h264_videotoolbox" : setup->coded == PIX_HEVC ? "hevc_videotoolbox" : setup->coded == PIX_VP8 ? "libvpx" : "libvpx-vp9";
    const AVCodec *codec = avcodec_find_encoder_by_name(name);
    if (!codec) return NULL;
    bool const is_apple = codec->wrapper_name && strcmp(codec->wrapper_name, "videotoolbox") == 0;
    struct codec *c = calloc(1, sizeof(*c));
    c->encoder = true, c->coded = setup->coded;
    c->frame = av_frame_alloc(), c->packet = av_packet_alloc();
    // Not every encoder can hold a bit rate exactly; then it comes near.
    for (int exact = setup->constant; exact >= 0; exact--) {
        AVCodecContext *av = c->av = avcodec_alloc_context3(codec);
        av->width = setup->picture.width, av->height = setup->picture.height;
        av->pix_fmt = is_apple ? AV_PIX_FMT_NV12 : AV_PIX_FMT_YUV420P;
        av->framerate = (AVRational){setup->rate, setup->rate_base};
        av->time_base = av_inv_q(av->framerate);
        av->bit_rate = setup->bitrate;
        if (!setup->constant && setup->peak > setup->bitrate) av->rc_max_rate = setup->peak, av->rc_buffer_size = (int)(setup->peak > INT32_MAX ? INT32_MAX : setup->peak);
        av->gop_size = setup->gop > 0 ? setup->gop : INT32_MAX / 2;
        av->max_b_frames = is_apple ? setup->b_frames : 0;
        const uint8_t colorspace = setup->picture.colorspace;
        av->color_primaries = colorspace == 3 ? AVCOL_PRI_BT709 : colorspace == 1 ? AVCOL_PRI_SMPTE170M : colorspace == 10 ? AVCOL_PRI_BT2020 : AVCOL_PRI_UNSPECIFIED;
        av->colorspace = colorspace == 3 ? AVCOL_SPC_BT709 : colorspace == 1 ? AVCOL_SPC_SMPTE170M : colorspace == 10 ? AVCOL_SPC_BT2020_NCL : AVCOL_SPC_UNSPECIFIED;
        av->color_trc = colorspace == 3 ? AVCOL_TRC_BT709 : colorspace == 1 ? AVCOL_TRC_SMPTE170M : AVCOL_TRC_UNSPECIFIED;
        av->color_range = setup->picture.quantization == 1 ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
        if (is_apple) {
            av_opt_set_int(av->priv_data, "allow_sw", 1, 0);
            if (exact) av_opt_set_int(av->priv_data, "constant_bit_rate", 1, 0);
            static const int profiles[] = {AV_PROFILE_H264_BASELINE, AV_PROFILE_H264_CONSTRAINED_BASELINE, AV_PROFILE_H264_MAIN, 0, AV_PROFILE_H264_HIGH};
            static const int levels[] = {0, 0, 0, 0, 13, 0, 21, 0, 30, 31, 32, 40, 41, 42, 50, 51};
            if (setup->coded == PIX_H264 && setup->profile >= 0) av->profile = profiles[setup->profile];
            if (setup->coded == PIX_HEVC) av->profile = AV_PROFILE_HEVC_MAIN;
            if (setup->level >= 0 && levels[setup->level]) av_opt_set_int(av->priv_data, "level", levels[setup->level], 0);
        } else {
            av->thread_count = 4;
            av_opt_set(av->priv_data, "deadline", "realtime", 0);
            av_opt_set_int(av->priv_data, "cpu-used", 6, 0);
            av_opt_set_int(av->priv_data, "lag-in-frames", 0, 0);
            if (setup->constant) av->rc_min_rate = av->rc_max_rate = setup->bitrate, av->rc_buffer_size = (int)setup->bitrate;
        }
        if (avcodec_open2(av, codec, NULL) == 0) return c;
        avcodec_free_context(&c->av);
    }
    codec_close(c);
    return NULL;
}

bool codec_encode(struct codec *c, const void *memory, struct layout layout, uint64_t number, bool key) {
    AVFrame *frame = av_frame_alloc(), *made = NULL;
    frame->format = format_of(layout.pixels), frame->width = c->av->width, frame->height = c->av->height;
    planes_of((uint8_t *)(uintptr_t)memory, layout, frame->data, frame->linesize);
    frame->color_range = c->av->color_range;
    if (frame->format != c->av->pix_fmt) {
        made = av_frame_alloc();
        made->format = c->av->pix_fmt, made->width = frame->width, made->height = frame->height, made->color_range = frame->color_range;
        if (av_frame_get_buffer(made, 0) != 0) {
            av_frame_free(&made);
            av_frame_free(&frame);
            return false;
        }
        convert(c, frame, made->format, made->data, made->linesize);
    }
    AVFrame *const use = made ? made : frame;
    use->pts = (int64_t)number;
    use->pict_type = key ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    use->color_primaries = c->av->color_primaries, use->color_trc = c->av->color_trc, use->colorspace = c->av->colorspace;
    // libavcodec makes its own copy of a picture whose memory nobody counts.
    int const error = avcodec_send_frame(c->av, use);
    av_frame_free(&made);
    av_frame_free(&frame);
    return error == 0;
}

const void *codec_packet(struct codec *c, size_t *size) {
    *size = (size_t)c->packet->size;
    return c->packet->data;
}

// MARK: Both

void codec_finish(struct codec *c) {
    if (!c->av) return;
    if (c->encoder) avcodec_send_frame(c->av, NULL);
    else avcodec_send_packet(c->av, NULL);
}

enum codec_next codec_next(struct codec *c, uint64_t *number, uint32_t *kind) {
    if (!c->av) return CODEC_ENDED;
    if (c->encoder) {
        av_packet_unref(c->packet);
        int const error = avcodec_receive_packet(c->av, c->packet);
        if (error) return error == AVERROR(EAGAIN) ? CODEC_WAITS : CODEC_ENDED;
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
        int error;
        while ((error = avcodec_receive_frame(c->av, c->frame)) != 0) {
            if (error == AVERROR(EAGAIN)) return CODEC_WAITS;
            if (error == AVERROR_EOF) return CODEC_ENDED;
            // One that cannot be decoded; there may be others behind it.
            if (is_hardware_error(c, error)) {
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
    forget_kept(c, c->kept_count);
    drop_waiting(c);
    av_frame_unref(c->frame);
    if (c->av) avcodec_flush_buffers(c->av);
}

void codec_close(struct codec *c) {
    forget_kept(c, c->kept_count);
    drop_waiting(c);
    free(c->kept);
    free(c->headers);
    av_frame_free(&c->frame);
    av_packet_free(&c->packet);
    avcodec_free_context(&c->av);
    sws_freeContext(c->scaler);
    free(c);
}
