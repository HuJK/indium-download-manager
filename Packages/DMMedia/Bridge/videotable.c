// The codecs (video.h, videocodec.c) as the Linux environment wants them: a table of functions, behind which the emulator has
// /dev/video0 and /dev/video1 (fs/video.h there, `struct ilx_video` in Linux/include/indium_linux.h).
#include "indium_linux.h"
#include "indiummedia.h"
#include "video.h"

_Static_assert(sizeof(struct ilx_video_layout) == sizeof(struct layout) && sizeof(struct ilx_video_picture) == sizeof(struct picture)
               && sizeof(struct ilx_video_encoder) == sizeof(struct encoder_setup), "the same as in video.h");

static struct layout layout_of(struct ilx_video_layout l) { return (struct layout){.pixels = l.pixels, .stride = l.stride, .lines = l.lines}; }
static struct ilx_video_picture picture_of(struct picture p) {
    return (struct ilx_video_picture){p.width, p.height, p.depth, p.colorspace, p.ycbcr_enc, p.quantization, p.xfer_func};
}

static void *open_decoder(uint32_t coded) { return codec_open_decoder(coded); }
static void *open_encoder(const struct ilx_video_encoder *s) {
    struct ilx_video_picture const p = s->picture;
    struct encoder_setup const setup = {.coded = s->coded, .picture = {p.width, p.height, p.depth, p.colorspace, p.ycbcr_enc, p.quantization, p.xfer_func}, .rate = s->rate, .rate_base = s->rate_base,
                                        .bitrate = s->bitrate, .peak = s->peak, .constant = s->constant, .gop = s->gop, .b_frames = s->b_frames, .profile = s->profile, .level = s->level};
    return codec_open_encoder(&setup);
}
static void close_codec(void *codec) { codec_close(codec); }
static void flush(void *codec) { codec_flush(codec); }
static bool decode(void *codec, const void *data, size_t size, uint64_t number) { return codec_decode(codec, data, size, number); }
static bool encode(void *codec, const void *memory, struct ilx_video_layout l, uint64_t number, bool key) { return codec_encode(codec, memory, layout_of(l), number, key); }
static void finish(void *codec) { codec_finish(codec); }
static int next(void *codec, uint64_t *number, uint32_t *kind) { return codec_next(codec, number, kind); }
static bool is_busy(void *codec) { return codec_is_busy(codec); }
static bool stream(void *codec, struct ilx_video_picture *out) {
    struct picture found;
    bool const is_known = codec_stream(codec, &found);
    if (is_known) *out = picture_of(found);
    return is_known;
}
static struct ilx_video_picture picture(void *codec) { return picture_of(codec_picture(codec)); }
static void copy_picture(void *codec, void *memory, struct ilx_video_layout l) { codec_copy_picture(codec, memory, layout_of(l)); }
static const void *packet(void *codec, size_t *size) { return codec_packet(codec, size); }

const void *indium_media_video(void) {
    static const struct ilx_video table = {
        .coded = codec_coded, .open_decoder = open_decoder, .open_encoder = open_encoder, .close = close_codec, .flush = flush, .decode = decode, .encode = encode, .finish = finish,
        .next = next, .is_busy = is_busy, .stream = stream, .picture = picture, .copy_picture = copy_picture, .packet = packet,
    };
    return &table;
}
