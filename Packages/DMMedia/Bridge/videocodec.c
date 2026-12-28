// The codecs of the video devices (videodevice.c), by FFmpeg's libavcodec: it takes streams apart, puts pictures in order,
// and has the platform's hardware do the work where it can (videohardware.h). What that cannot, or where there is none, it
// does itself; also in the middle of a stream, when the system takes the hardware away (an app that goes to the background).
#include "video.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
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
#include <libavutil/time.h>
#include <libswscale/swscale.h>
#include "indiumhost.h"
#include "videoguard.h"

#define MAX_KEPT (64u << 20)
#define MAX_HEADERS (64u << 10)
#define REMEMBERED 256

struct codec {
    bool encoder;
    const struct video_hardware *hardware;  // that does the work; NULL: none does
    uint32_t coded;
    const char *by;      // the name of who does
    AVCodecContext *av;  // NULL: it failed, or it is a whole decoder of the system's and waits for a picture that needs no other
    AVFrame *frame;      // the picture at hand
    AVPacket *packet;    // the packet at hand
    struct SwsContext *scaler;
    uint64_t highest;
    int inside;          // pictures that went in and are not out
    bool has_come;       // something came out of this decoder
    bool is_finishing;   // no more goes in
    int64_t alive;       // when it was told so, or something came out since
    int unanswered;      // pictures that went in since something came out
    int64_t asked;       // when the first of them did
    bool was_taken_away; // for the tests (INDIUM_VIDEO_LOSES_HARDWARE)
    struct guarded *work; // the hardware may be at work for this

    // While the hardware decodes: what came since a picture that needs no other, to have it decoded again without. As long
    // as any before the last such picture is not out, from the one before.
    AVPacket **kept;
    int kept_count, kept_room;
    size_t kept_size;
    uint8_t *headers;  // the parameter sets there were
    size_t headers_size;
    uint64_t given[REMEMBERED], newest;  // number + 1 of what went out
    uint64_t keys[REMEMBERED];           // number + 1 of what needs no other
    AVFrame **waiting;                   // decoded already, and not out yet
    int waiting_count, waiting_room;
    int tries;                           // it was begun again, and nothing came out since
    // Of a whole decoder of the system's: what the stream's headers say.
    struct picture stream;
    uint64_t replayed;  // number + 1 of the last packet that went in again

    struct encoder_setup setup;
    enum AVPixelFormat takes;  // what the pictures have to be
    bool cannot_force;         // a picture that needs no other only begins a stream: for one that is asked for, another is begun
    AVBSFContext *cropper;     // says how much of the pictures is to be seen, where the encoder only takes some sizes
    AVPacket **rest;           // what the last stream still had
    int rest_count, rest_next;
    AVFrame **held;            // what is inside the hardware, to have it encoded again without
    int held_count, held_room;
    int since_key;             // pictures since the last that needs no other
    bool has_begun;
};

#define COUNT(list) (int)(sizeof(list) / sizeof((list)[0]))

static int thread_count(void) {
    int const count = av_cpu_count();
    return count < 1 ? 1 : count > 4 ? 4 : count;
}

static const struct video_hardware *chosen_hardware[8];
static const char *only_hardware;

static void choose_hardware(void) {
    const char *names = only_hardware ? only_hardware : getenv("INDIUM_VIDEO_HARDWARE");
    int count = 0;
    for (int h = 0; video_hardware[h] && count < COUNT(chosen_hardware) - 1; h++)
        if (!names || strstr(names, video_hardware[h]->name)) chosen_hardware[count++] = video_hardware[h];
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

static const char *said(uint32_t coded) { return avcodec_get_name(id_of(coded)); }

// A whole decoder of the system's.
static const AVCodec *find_whole(uint32_t coded, const struct video_hardware *hardware) {
    const char *name = hardware->decoder ? hardware->decoder(coded) : NULL;
    return name ? avcodec_find_decoder_by_name(name) : NULL;
}

// The list for this run: INDIUM_VIDEO_HARDWARE names the only ones that are used ("none": none), to find out where a fault is.
static bool is_without;

static const struct video_hardware *hardware_at(int index) {
    if (is_without) return NULL;
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, choose_hardware);
    return chosen_hardware[index];
}

// The hardware is only tried here (videoguard.c): what it does not do is left.
static bool is_trial(void) { return only_hardware && !is_without; }

static int place_of(const struct video_hardware *hardware) {
    int h = 0;
    while (hardware_at(h) != hardware) h++;
    return h;
}

// A whole decoder that was opened, took pictures and never gave one: there are such, and each stream would wait for it again.
static _Atomic(uint32_t) dead[8][4];

static bool is_dead(uint32_t coded, const struct video_hardware *hardware) {
    for (int i = 0; i < COUNT(dead[0]); i++)
        if (dead[place_of(hardware)][i] == coded) return true;
    return false;
}

static void note_dead(uint32_t coded, const struct video_hardware *hardware) {
    for (int i = 0; i < COUNT(dead[0]); i++) {
        uint32_t none = 0;
        if (atomic_compare_exchange_strong(&dead[place_of(hardware)][i], &none, coded) || none == coded) return;
    }
}

static bool can_decode(uint32_t coded, const struct video_hardware *hardware) {
    return hardware->decodes && hardware->decodes(coded) && !is_dead(coded, hardware) && (hardware->decoder ? find_whole(coded, hardware) : find_decoder(coded, true)) != NULL;
}

static const AVCodec *find_encoder(uint32_t coded) {
    return avcodec_find_encoder_by_name(coded == PIX_H264 ? "libopenh264" : coded == PIX_HEVC ? "libkvazaar" : coded == PIX_VP8 ? "libvpx" : "libvpx-vp9");
}

static const AVCodec *find_hardware_encoder(uint32_t coded, const struct video_hardware *hardware) {
    const char *name = hardware->encoder ? hardware->encoder(coded) : NULL;
    return name ? avcodec_find_encoder_by_name(name) : NULL;
}

static uint32_t encoders[5], decoders[8];

static void find_coded(void) {
    static const uint32_t encoded[] = {PIX_H264, PIX_HEVC, PIX_VP8, PIX_VP9}, decoded[] = {PIX_H264, PIX_HEVC, PIX_VP9, PIX_AV1, PIX_VP8, PIX_MPEG2, PIX_MPEG4};
    int count = 0;
    for (int i = 0; i < COUNT(encoded); i++) {
        bool has = find_encoder(encoded[i]) != NULL;
        for (int h = 0; hardware_at(h) && !has; h++) has = find_hardware_encoder(encoded[i], hardware_at(h)) != NULL;
        if (has) encoders[count++] = encoded[i];
    }
    count = 0;
    for (int i = 0; i < COUNT(decoded); i++) {
        bool has = find_decoder(decoded[i], false) != NULL;
        for (int h = 0; hardware_at(h) && !has; h++) has = can_decode(decoded[i], hardware_at(h));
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
    if (coded == PIX_VP8) return HOLDS_PICTURE | (data[0] & 1 ? 0 : HOLDS_KEY);
    if (coded == PIX_AV1) return HOLDS_PICTURE | (has_sequence(data, size) ? HOLDS_KEY : 0);
    if (coded == PIX_MPEG2) {
        // A sequence's header.
        size_t length;
        for (const uint8_t *at = data, *part; (part = next_nal(&at, data + size, &length));)
            if (part[0] == 0xb3) return HOLDS_PICTURE | HOLDS_KEY;
        return HOLDS_PICTURE;
    }
    if (coded == PIX_VP9) {
        // Two bits, the profile's two with the lower first and, for the highest, one more; then whether it only shows another.
        int const profile = (data[0] >> 5 & 1) | (data[0] >> 3 & 2), at = profile == 3 ? 2 : 3;
        return HOLDS_PICTURE | ((data[0] >> at & 1) == 0 && (data[0] >> (at - 1) & 1) == 0 ? HOLDS_KEY : 0);
    }
    if (coded == PIX_MPEG4) return HOLDS_PICTURE;  // no hardware does that one
    int holds = 0;
    size_t length;
    for (const uint8_t *at = data, *nal; (nal = next_nal(&at, data + size, &length));) holds |= look_nal(coded, nal[0]);
    // An open group of pictures begins with its headers again.
    return holds & HOLDS_HEADERS && holds & HOLDS_PICTURE ? holds | HOLDS_KEY : holds;
}

// Takes a NAL unit out of the headers that are kept, if it is there.
static void drop_header(struct codec *c, const uint8_t *nal, size_t length) {
    const uint8_t *const end = c->headers + c->headers_size;
    size_t size;
    for (const uint8_t *at = c->headers, *had; at && (had = next_nal(&at, end, &size));) {
        if (size != length || memcmp(had, nal, length) != 0) continue;
        memmove(c->headers + (had - c->headers) - 4, had + size, (size_t)(end - (had + size)));
        c->headers_size -= length + 4;
        return;
    }
}

static void keep_headers(struct codec *c, const uint8_t *data, size_t size) {
    size_t length;
    for (const uint8_t *at = data, *nal; (nal = next_nal(&at, data + size, &length));) {
        if (!(look_nal(c->coded, nal[0]) & HOLDS_HEADERS) || length + 4 > MAX_HEADERS) continue;
        // Of those with the same number the last counts: one that was there before goes behind the others.
        drop_header(c, nal, length);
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

// MARK: Devices

// One for each table, for all codecs that use it: to open one takes long.
static pthread_mutex_t devices_lock = PTHREAD_MUTEX_INITIALIZER;
static AVBufferRef *devices[8];
static bool has_none[8];

// NULL: this machine has none.
static AVBufferRef *open_device(const struct video_hardware *hardware) {
    int const h = place_of(hardware);
    pthread_mutex_lock(&devices_lock);
    const char *name = hardware->device_name ? hardware->device_name(0) : NULL;
    for (int i = 0; !devices[h] && !has_none[h]; i++) {
        if (av_hwdevice_ctx_create(&devices[h], hardware->device, name, NULL, 0) == 0) break;
        name = hardware->device_name ? hardware->device_name(i + 1) : NULL;
        has_none[h] = !name;
    }
    AVBufferRef *const device = devices[h] ? av_buffer_ref(devices[h]) : NULL;
    pthread_mutex_unlock(&devices_lock);
    return device;
}

// Something failed: it may be gone (a driver that was begun again), and is opened anew for whoever comes next.
static void forget_device(const struct video_hardware *hardware) {
    pthread_mutex_lock(&devices_lock);
    av_buffer_unref(&devices[place_of(hardware)]);
    pthread_mutex_unlock(&devices_lock);
}

// Where the list goes on behind what failed; NULL: at its beginning.
static int place_behind(const struct video_hardware *failed) { return failed ? place_of(failed) + 1 : 0; }

// MARK: Decoding

static bool is_whole(const struct codec *c) { return c->hardware && c->hardware->decoder; }

static enum AVPixelFormat choose(AVCodecContext *av, const enum AVPixelFormat *formats) {
    struct codec *c = av->opaque;
    const enum AVPixelFormat *own = formats;
    for (; *own != AV_PIX_FMT_NONE; own++) {
        bool const is_hardware = c->hardware && *own == c->hardware->pictures && av->hw_device_ctx;
        if (!is_hardware && av_pix_fmt_desc_get(*own)->flags & AV_PIX_FMT_FLAG_HWACCEL) continue;
        c->by = is_hardware ? c->hardware->name : "libavcodec";
        av_log(NULL, AV_LOG_INFO, "video device: %s is decoded by %s\n", said(c->coded), c->by);
        return *own;
    }
    return AV_PIX_FMT_NONE;
}

static bool try_decoder(struct codec *c, const struct video_hardware *hardware) {
    if (hardware && hardware->decoder) {
        c->hardware = hardware;
        return true;
    }
    const AVCodec *codec = find_decoder(c->coded, hardware != NULL);
    if (!codec) return false;
    c->av = avcodec_alloc_context3(codec);
    c->av->opaque = c;
    c->hardware = hardware;
    if (hardware && !(c->av->hw_device_ctx = open_device(hardware))) goto no;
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
    c->by = codec->name;
    if (avcodec_open2(c->av, codec, NULL) == 0) return true;
no:
    avcodec_free_context(&c->av);
    c->hardware = NULL;
    return false;
}

// The first way that is there, behind the one that failed; the last is without hardware.
static bool begin_hardware_decoder(struct codec *c, const struct video_hardware *hardware) {
    if (!can_decode(c->coded, hardware) || !guard_begin(&c->work, hardware, c->coded, NULL)) return false;
    if (try_decoder(c, hardware)) return true;
    guard_end(&c->work);
    return false;
}

static bool begin_decoder(struct codec *c, const struct video_hardware *failed) {
    for (int h = place_behind(failed); hardware_at(h); h++)
        if (begin_hardware_decoder(c, hardware_at(h))) return true;
    return !is_trial() && try_decoder(c, NULL);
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
    if (begin_decoder(c, NULL)) return c;
    codec_close(c);
    return NULL;
}

// What libavcodec answers when the hardware does not do its work, and not when a stream is broken.
static bool is_hardware_error(struct codec *c, int error) {
    return c->hardware && error && error != AVERROR(EAGAIN) && error != AVERROR_EOF && error != AVERROR_INVALIDDATA && error != AVERROR_PATCHWELCOME && error != AVERROR(EINVAL);
}

static int depth_of(int format) {
    const AVPixFmtDescriptor *about = av_pix_fmt_desc_get(format);
    return about ? about->comp[0].depth : 8;
}

// Brings a picture from the hardware's memory.
static bool fetch(AVFrame *frame) {
    if (!frame->hw_frames_ctx) return true;
    AVFrame *made = av_frame_alloc();
    made->format = ((AVHWFramesContext *)frame->hw_frames_ctx->data)->sw_format;
    if (av_hwframe_map(made, frame, AV_HWFRAME_MAP_READ) != 0) {
        av_frame_unref(made);
        made->format = AV_PIX_FMT_NONE;
        if (av_hwframe_transfer_data(made, frame, 0) != 0) {
            av_frame_free(&made);
            return false;
        }
    }
    av_frame_copy_props(made, frame);
    // On the left and above libavcodec could not do it.
    av_frame_apply_cropping(made, AV_FRAME_CROP_UNALIGNED);
    av_frame_unref(frame);
    av_frame_move_ref(frame, made);
    av_frame_free(&made);
    return true;
}

// For the tests: the hardware is gone at this packet or picture; UINT64_MAX: when it is to give the rest. Once: whoever begins it
// again has it.
static bool is_taken_away(struct codec *c, uint64_t number) {
    const char *at = c->hardware && !c->was_taken_away ? getenv("INDIUM_VIDEO_LOSES_HARDWARE") : NULL;
    return at && number == strtoull(at, NULL, 10) && (c->was_taken_away = true);
}

// Hardware that is to give the rest, and gives nothing for a while, never does. Nor does a decoder of the system's that takes one
// picture after the other: none holds back more than 16, which may come in halves.
static int check_alive(struct codec *c, int error) {
    int64_t const now = av_gettime_relative();
    if (error == 0) c->alive = now, c->unanswered = 0;
    if (error != AVERROR(EAGAIN) || !c->hardware) return error;
    return (c->is_finishing && now - c->alive > 5000000) || (is_whole(c) && c->unanswered > 32 && now - c->asked > 2000000) ? AVERROR_EXTERNAL : error;
}

static int receive(struct codec *c, AVFrame *frame) {
    if (c->is_finishing && is_taken_away(c, UINT64_MAX)) return AVERROR_EXTERNAL;
    int const error = check_alive(c, avcodec_receive_frame(c->av, frame));
    if (error) return error;
    c->has_come = true;
    bool fine = fetch(frame);
    // Ten bits were asked for: who has them otherwise does not take less.
    if (is_whole(c) && c->stream.depth > 8 && depth_of(frame->format) == 8 && find_decoder(c->coded, false)) fine = false;
    if (fine) return 0;
    av_frame_unref(frame);
    return AVERROR_EXTERNAL;
}

static void note_given(struct codec *c, uint64_t number) {
    c->given[number % REMEMBERED] = number + 1;
    if (number > c->newest) c->newest = number;
    if (c->inside > 0) c->inside--;
}

// All pictures that are done, for codec_next.
static int collect(struct codec *c) {
    for (;;) {
        AVFrame *frame = av_frame_alloc();
        int const error = receive(c, frame);
        if (error || was_given(c, (uint64_t)frame->pts)) {
            av_frame_free(&frame);
            if (error) return error;
            continue;
        }
        if (c->waiting_count == c->waiting_room) c->waiting = realloc(c->waiting, (size_t)(c->waiting_room += 32) * sizeof(AVFrame *));
        c->waiting[c->waiting_count++] = frame;
        note_given(c, (uint64_t)frame->pts);
    }
}

static int send_packet(struct codec *c, const AVPacket *packet) {
    int error;
    for (int waited = 0; (error = avcodec_send_packet(c->av, packet)) == AVERROR(EAGAIN); waited++) {
        // It takes no more until some of it is out.
        int const before = c->waiting_count, said = collect(c);
        if (said != AVERROR(EAGAIN)) return said;
        if (c->waiting_count == before) usleep(1000);
        if (waited == 2000) return AVERROR_EXTERNAL;
    }
    return error;
}

// Opens the system's decoder for the pictures that the headers speak of.
static bool open_whole(struct codec *c) {
    const AVCodec *codec = find_whole(c->coded, c->hardware);
    AVCodecContext *const av = c->av = avcodec_alloc_context3(codec);
    av->opaque = c;
    av->width = av->coded_width = c->stream.width, av->height = av->coded_height = c->stream.height;
    av->pix_fmt = av->sw_pix_fmt = c->stream.depth > 8 ? AV_PIX_FMT_P010 : AV_PIX_FMT_NV12;
    av->time_base = av->pkt_timebase = (AVRational){1, 1000};
    av->max_pixels = (int64_t)MAX_SIDE * MAX_SIDE;
    if (c->headers_size && (av->extradata = av_mallocz(c->headers_size + AV_INPUT_BUFFER_PADDING_SIZE))) {
        memcpy(av->extradata, c->headers, c->headers_size);
        av->extradata_size = (int)c->headers_size;
    }
    c->has_come = false;
    c->unanswered = 0;
    if (avcodec_open2(av, codec, NULL) == 0) {
        c->by = c->hardware->name;
        av_log(NULL, AV_LOG_INFO, "video device: %s is decoded by %s\n", said(c->coded), c->by);
        return true;
    }
    avcodec_free_context(&c->av);
    return false;
}

static struct picture picture_of(const AVFrame *f);

// What the stream's headers say of its pictures, from a packet with one that needs no other.
static bool read_headers(struct codec *c, const AVPacket *packet, struct picture *picture, bool *is_shifted) {
    bool const adds = (c->coded == PIX_H264 || c->coded == PIX_HEVC) && !(look(c->coded, packet->data, (size_t)packet->size) & HOLDS_HEADERS);
    size_t const before = adds ? c->headers_size : 0;
    uint8_t *all = av_mallocz(before + (size_t)packet->size + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!all) return false;
    if (before) memcpy(all, c->headers, before);
    memcpy(all + before, packet->data, (size_t)packet->size);
    AVFrame *like = av_frame_alloc();
    bool const has = c->hardware->headers(id_of(c->coded), all, (int)before + packet->size, like) && like->width > 0 && like->height > 0;
    if (has) *picture = picture_of(like), *is_shifted = like->crop_left > 0 || like->crop_top > 0;
    av_frame_free(&like);
    av_free(all);
    return has;
}

static int give_whole(struct codec *c, const AVPacket *packet, int holds) {
    struct picture found;
    bool is_shifted;
    if (holds & HOLDS_KEY && read_headers(c, packet, &found, &is_shifted) && (!c->av || found.width != c->stream.width || found.height != c->stream.height || found.depth != c->stream.depth)) {
        if (c->av) {
            // Not every one can go on with pictures of another size.
            avcodec_send_packet(c->av, NULL);
            for (int i = 0; i < 3 && collect(c) == AVERROR(EAGAIN); i++) {}
            avcodec_free_context(&c->av);
        }
        c->stream = found;
        // Not every one says where a picture begins that has something cut off on the left or above.
        if (is_shifted && find_decoder(c->coded, false)) return AVERROR_EXTERNAL;
        if (!open_whole(c)) return AVERROR_EXTERNAL;
    }
    return c->av ? send_packet(c, packet) : AVERROR_INVALIDDATA;
}

static int give(struct codec *c, const AVPacket *packet, int holds) {
    int const error = is_whole(c) ? give_whole(c, packet, holds) : send_packet(c, packet);
    if (error == 0 && holds & HOLDS_PICTURE) {
        c->inside++;
        if (c->unanswered++ == 0) c->asked = av_gettime_relative();
    }
    return error;
}

// All since the last picture that needs no other goes in again, and comes out if it did not before. The answer is the one for
// packet `number`, unless the hardware fails again.
static int replay(struct codec *c, uint64_t number) {
    int answer = 0;
    c->inside = 0;
    if (!is_whole(c) && c->headers_size) {
        AVPacket *headers = av_packet_alloc();
        if (av_new_packet(headers, (int)c->headers_size) == 0) {
            memcpy(headers->data, c->headers, c->headers_size);
            avcodec_send_packet(c->av, headers);
        }
        av_packet_free(&headers);
    }
    for (int i = 0; i < c->kept_count; i++) {
        const AVPacket *packet = c->kept[i];
        int const holds = look(c->coded, packet->data, (size_t)packet->size), error = give(c, packet, holds);
        if (is_hardware_error(c, error)) return error;
        if (error && holds & HOLDS_PICTURE && (uint64_t)packet->pts == number) answer = error;
        int const said = c->av ? collect(c) : 0;
        if (is_hardware_error(c, said)) return said;
        c->replayed = (uint64_t)packet->pts + 1;
    }
    if (!c->hardware) forget_kept(c, c->kept_count);
    if (c->is_finishing && c->av) send_packet(c, NULL), c->alive = av_gettime_relative();
    return answer;
}

// The hardware failed: another way goes on where it was. False: packet `number` is broken, or nothing is left that decodes.
static bool fall_back(struct codec *c, uint64_t number) {
    for (;;) {
        const struct video_hardware *const failed = c->hardware;
        av_log(NULL, AV_LOG_WARNING, "video device: %s does not decode %s\n", failed->name, said(c->coded));
        if (is_whole(c) && c->av && c->inside > 0 && !c->has_come) note_dead(c->coded, failed);
        avcodec_free_context(&c->av);
        c->hardware = NULL;
        forget_device(failed);
        guard_end(&c->work);
        // Where there is nothing else it is begun again: a system takes a codec away from one app for another.
        if (!begin_decoder(c, failed) && (c->tries++ == 3 || !begin_hardware_decoder(c, failed))) return false;
        int const error = replay(c, number);
        if (!is_hardware_error(c, error)) return error == 0;
    }
}

bool codec_decode(struct codec *c, const void *data, size_t size, uint64_t number) {
    if (size > INT32_MAX / 2) return false;
    AVPacket *packet = av_packet_alloc();
    // A copy: the guest may write to its buffer meanwhile.
    if (av_new_packet(packet, (int)size) != 0) {
        av_packet_free(&packet);
        return false;
    }
    guard_test(c->work, number);
    memcpy(packet->data, data, size);
    packet->pts = packet->dts = (int64_t)number;
    int const holds = look(c->coded, packet->data, size);
    if (holds & HOLDS_KEY) c->keys[number % REMEMBERED] = number + 1;
    // Everything failed: maybe not any more, and here the stream can be taken up again.
    if (!c->av && !is_whole(c) && (!(holds & HOLDS_KEY) || !begin_decoder(c, NULL))) {
        av_packet_free(&packet);
        return false;
    }
    if (c->hardware) keep(c, packet, holds);
    int const error = is_taken_away(c, number) ? AVERROR_EXTERNAL : give(c, packet, holds);
    av_packet_free(&packet);
    if (is_hardware_error(c, error)) return fall_back(c, number);
    return error == 0 || !(holds & HOLDS_PICTURE);
}

bool codec_stream(struct codec *c, struct picture *picture) {
    if (is_whole(c)) {
        *picture = c->stream;
        return c->stream.width > 0;
    }
    if (!c->av || c->av->width <= 0) return false;
    enum AVPixelFormat const format = c->av->sw_pix_fmt != AV_PIX_FMT_NONE ? c->av->sw_pix_fmt : c->av->pix_fmt;
    if (!av_pix_fmt_desc_get(format)) return false;
    AVFrame const like = {.width = c->av->width, .height = c->av->height, .color_range = c->av->color_range, .color_primaries = c->av->color_primaries,
                          .color_trc = c->av->color_trc, .colorspace = c->av->colorspace, .format = format};
    *picture = picture_of(&like);
    return true;
}

static struct picture picture_of(const AVFrame *f) {
    struct picture p = {.width = f->width, .height = f->height, .depth = depth_of(f->format)};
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

struct picture codec_picture(struct codec *c) { return picture_of(c->frame); }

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

// The memory of the device that the pictures go to first.
static bool begin_uploads(AVCodecContext *av, const struct video_hardware *hardware) {
    AVBufferRef *device = open_device(hardware);
    if (!device) return false;
    av->hw_frames_ctx = av_hwframe_ctx_alloc(device);
    av_buffer_unref(&device);
    if (!av->hw_frames_ctx) return false;
    AVHWFramesContext *const frames = (AVHWFramesContext *)av->hw_frames_ctx->data;
    frames->format = hardware->pictures, frames->sw_format = av->sw_pix_fmt = av->pix_fmt;
    frames->width = av->width, frames->height = av->height;
    frames->initial_pool_size = 32;
    av->pix_fmt = hardware->pictures;
    return av_hwframe_ctx_init(av->hw_frames_ctx) == 0;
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
        c->cannot_force = false;
        c->headers_size = 0;
        if (hardware) hardware->prepare(av, setup, exact), c->cannot_force = hardware->only_begins && hardware->only_begins(setup->coded);
        else prepare(c, av, setup);
        c->takes = av->pix_fmt;
        if ((!hardware || !hardware->uploads || begin_uploads(av, hardware)) && avcodec_open2(av, codec, NULL) == 0) {
            c->hardware = hardware;
            c->by = hardware ? hardware->name : codec->name;
            av_log(NULL, AV_LOG_INFO, "video device: %s is encoded by %s\n", said(c->coded), c->by);
            return hardware || begin_cropper(c);
        }
        avcodec_free_context(&c->av);
        if (!hardware) break;
    }
    return false;
}

// As with decoders.
static bool begin_hardware_encoder(struct codec *c, const struct video_hardware *hardware) {
    const AVCodec *const codec = find_hardware_encoder(c->coded, hardware);
    if (!codec || !guard_begin(&c->work, hardware, c->coded, &c->setup)) return false;
    if (try_encoder(c, codec, hardware)) return true;
    guard_end(&c->work);
    return false;
}

static bool begin_encoder(struct codec *c, const struct video_hardware *failed) {
    for (int h = place_behind(failed); hardware_at(h); h++)
        if (begin_hardware_encoder(c, hardware_at(h))) return true;
    return !is_trial() && try_encoder(c, find_encoder(c->coded), NULL);
}

struct codec *codec_open_encoder(const struct encoder_setup *setup) {
    begin_codecs();
    struct codec *c = calloc(1, sizeof(*c));
    c->encoder = true, c->coded = setup->coded, c->setup = *setup;
    c->frame = av_frame_alloc(), c->packet = av_packet_alloc();
    if (begin_encoder(c, NULL)) return c;
    codec_close(c);
    return NULL;
}

static void forget_held(struct codec *c, int index) {
    av_frame_free(&c->held[index]);
    memmove(c->held + index, c->held + index + 1, sizeof(AVFrame *) * (size_t)(--c->held_count - index));
}

// The encoder's next packet, as it goes out.
static int receive_packet(struct codec *c, AVPacket *packet) {
    if (c->is_finishing && is_taken_away(c, UINT64_MAX)) return AVERROR_EXTERNAL;
    int const error = check_alive(c, avcodec_receive_packet(c->av, packet));
    if (error) return error;
    bool const has_nals = c->coded == PIX_H264 || c->coded == PIX_HEVC;
    if (c->hardware && has_nals && !(look(c->coded, packet->data, (size_t)packet->size) & HOLDS_PICTURE)) {
        // The headers alone, before the first picture: they go with it.
        keep_headers(c, packet->data, (size_t)packet->size);
        av_packet_unref(packet);
        return receive_packet(c, packet);
    }
    if (c->inside > 0) c->inside--;
    c->tries = 0;
    for (int i = 0; i < c->held_count; i++)
        if (c->held[i]->pts == packet->pts) {
            forget_held(c, i);
            break;
        }
    if (!c->hardware && c->cropper) return av_bsf_send_packet(c->cropper, packet) || av_bsf_receive_packet(c->cropper, packet) ? AVERROR_EXTERNAL : 0;
    // A stream has its headers wherever it can begin; not every hardware puts them there.
    if (!c->hardware || !has_nals || !(packet->flags & AV_PKT_FLAG_KEY) || look(c->coded, packet->data, (size_t)packet->size) & HOLDS_HEADERS) return 0;
    const uint8_t *headers = c->headers_size ? c->headers : c->av->extradata;
    int const size = packet->size, more = c->headers_size ? (int)c->headers_size : c->av->extradata_size;
    if (more > 0 && look(c->coded, headers, (size_t)more) & HOLDS_HEADERS && av_packet_make_writable(packet) == 0 && av_grow_packet(packet, more) == 0) {
        memmove(packet->data + more, packet->data, (size_t)size);
        memcpy(packet->data, headers, (size_t)more);
    }
    return 0;
}

// All packets that are done, for codec_next.
static int collect_packets(struct codec *c) {
    int error;
    while ((error = receive_packet(c, c->packet)) == 0) {
        c->rest = realloc(c->rest, (size_t)(c->rest_count + 1) * sizeof(AVPacket *));
        c->rest[c->rest_count++] = av_packet_clone(c->packet);
        av_packet_unref(c->packet);
    }
    return error;
}

// Another stream, behind what the last one still has.
static bool begin_again(struct codec *c) {
    avcodec_send_frame(c->av, NULL);
    for (int i = 0; i < 2000 && collect_packets(c) == AVERROR(EAGAIN); i++) usleep(1000);
    avcodec_free_context(&c->av);
    return c->hardware ? try_encoder(c, find_hardware_encoder(c->coded, c->hardware), c->hardware) : try_encoder(c, find_encoder(c->coded), NULL);
}

// What is beyond the picture is as its last column and line: that costs the least.
static void stretch_edges(AVFrame *f, int width, int height) {
    for (int p = 0; p < 3; p++) {
        int const small = p > 0, w = (width + small) >> small, h = (height + small) >> small, full = f->width >> small, lines = f->height >> small, line = f->linesize[p];
        for (int y = 0; y < h; y++) memset(f->data[p] + y * line + w, f->data[p][y * line + w - 1], (size_t)(full - w));
        for (int y = h; y < lines; y++) memcpy(f->data[p] + y * line, f->data[p] + (h - 1) * line, (size_t)full);
    }
}

static int send_frame(struct codec *c, const AVFrame *frame) {
    AVFrame *there = NULL;
    int error = 0;
    if (c->hardware && c->hardware->uploads) {
        there = av_frame_alloc();
        error = av_hwframe_get_buffer(c->av->hw_frames_ctx, there, 0);
        if (!error) error = av_hwframe_transfer_data(there, frame, 0);
        if (!error) error = av_frame_copy_props(there, frame);
        frame = there;
    }
    for (int waited = 0; !error && (error = avcodec_send_frame(c->av, frame)) == AVERROR(EAGAIN); waited++) {
        // It takes no more until some of it is out.
        int const before = c->rest_count, said = collect_packets(c);
        error = said != AVERROR(EAGAIN) ? said : waited == 2000 ? AVERROR_EXTERNAL : 0;
        if (c->rest_count == before) usleep(1000);
    }
    av_frame_free(&there);
    return error;
}

// Gives the encoder a picture in the way it wants it.
static int encode(struct codec *c, AVFrame *picture) {
    AVFrame *made = NULL;
    if (picture->format != c->takes || picture->width != c->av->width || picture->height != c->av->height) {
        made = av_frame_alloc();
        made->format = c->takes, made->width = c->av->width, made->height = c->av->height;
        if (av_frame_get_buffer(made, 0) != 0 || av_frame_copy_props(made, picture) != 0) {
            av_frame_free(&made);
            return AVERROR(ENOMEM);
        }
        convert(c, picture, made->format, made->data, made->linesize);
        if (made->width != picture->width || made->height != picture->height) stretch_edges(made, picture->width, picture->height);
    }
    // libavcodec makes its own copy of a picture whose memory nobody counts.
    int const error = send_frame(c, made ? made : picture);
    av_frame_free(&made);
    if (!error) c->inside++;
    return error;
}

// What was inside the encoder before this one, and the end if that was said.
static int encode_held(struct codec *c) {
    c->inside = 0;
    int error = 0;
    // Each may take others out of the list.
    for (int64_t last = -1; !error;) {
        int i = 0;
        while (i < c->held_count && c->held[i]->pts <= last) i++;
        if (i == c->held_count) break;
        AVFrame *picture = av_frame_clone(c->held[i]);
        bool const again = last >= 0 && picture->pict_type == AV_PICTURE_TYPE_I && c->cannot_force;
        last = picture->pts;
        error = again && !begin_again(c) ? AVERROR_EXTERNAL : encode(c, picture);
        av_frame_free(&picture);
    }
    while (!c->hardware && c->held_count) forget_held(c, 0);
    if (!error && c->is_finishing) {
        for (int i = 0; i < 2000 && avcodec_send_frame(c->av, NULL) == AVERROR(EAGAIN); i++) collect_packets(c);
        c->alive = av_gettime_relative();
    }
    return error;
}

// The hardware failed: another way begins a stream behind what is there, with the pictures that were still inside.
static bool encode_again(struct codec *c) {
    for (;;) {
        const struct video_hardware *const failed = c->hardware;
        av_log(NULL, AV_LOG_WARNING, "video device: %s does not encode %s\n", failed->name, said(c->coded));
        if (c->av) collect_packets(c);
        avcodec_free_context(&c->av);
        c->hardware = NULL;
        forget_device(failed);
        guard_end(&c->work);
        // As with decoders: the only one there is may have been taken away for a moment.
        if (!begin_encoder(c, failed) && (c->tries++ == 3 || !begin_hardware_encoder(c, failed))) return false;
        int const error = encode_held(c);
        if (!error || !c->hardware) return !error;
    }
}

bool codec_encode(struct codec *c, const void *memory, struct layout layout, uint64_t number, bool key) {
    guard_test(c->work, number);
    // Everything failed: maybe not any more.
    if (!c->av && (!begin_encoder(c, NULL) || encode_held(c) != 0)) return false;
    if (c->hardware && c->hardware->loose_gop && c->setup.gop > 0 && c->since_key >= c->setup.gop) key = true;
    if (key && c->cannot_force && c->has_begun && !begin_again(c)) return false;
    c->since_key = key || !c->has_begun ? 1 : c->since_key + 1;
    c->has_begun = true;
    AVFrame *frame = av_frame_alloc();
    frame->format = format_of(layout.pixels), frame->width = c->setup.picture.width, frame->height = c->setup.picture.height;
    planes_of((uint8_t *)(uintptr_t)memory, layout, frame->data, frame->linesize);
    frame->pts = (int64_t)number;
    frame->pict_type = key ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    frame->color_range = c->av->color_range, frame->color_primaries = c->av->color_primaries, frame->color_trc = c->av->color_trc, frame->colorspace = c->av->colorspace;
    bool fine = true;
    if (c->hardware) {
        // The buffer goes back to the guest before the packet is there: this makes a copy, as nobody counts its memory.
        AVFrame *own = av_frame_alloc();
        fine = av_frame_ref(own, frame) == 0;
        av_frame_free(&frame);
        frame = own;
        if (c->held_count == c->held_room) c->held = realloc(c->held, (size_t)(c->held_room += 32) * sizeof(AVFrame *));
        if (fine) c->held[c->held_count++] = av_frame_clone(frame);
    }
    if (fine && (is_taken_away(c, number) || encode(c, frame) != 0)) fine = c->hardware && encode_again(c);
    av_frame_free(&frame);
    return fine;
}

const void *codec_packet(struct codec *c, size_t *size) {
    *size = (size_t)c->packet->size;
    return c->packet->data;
}

// MARK: Both

void codec_finish(struct codec *c) {
    c->is_finishing = true, c->alive = av_gettime_relative();
    if (!c->av) return;
    if (c->encoder) avcodec_send_frame(c->av, NULL);
    else avcodec_send_packet(c->av, NULL);
}

const char *codec_by(struct codec *c) { return c->by ? c->by : "nobody"; }

void codec_use_hardware(bool may) { is_without = !may; }

void codec_use_only(const char *name) { only_hardware = name; }

bool codec_is_busy(struct codec *c) { return c->hardware && c->hardware->later && c->av && (c->inside > 0 || c->is_finishing); }

static enum codec_next next_packet(struct codec *c, uint64_t *number, uint32_t *kind) {
    av_packet_unref(c->packet);
    while (c->rest_next == c->rest_count) {
        c->rest_next = c->rest_count = 0;
        if (!c->av) return c->is_finishing ? CODEC_ENDED : CODEC_WAITS;
        int const error = receive_packet(c, c->packet);
        if (error == 0) break;
        if (error == AVERROR(EAGAIN)) return CODEC_WAITS;
        if (error == AVERROR_EOF || !c->hardware) return CODEC_ENDED;
        encode_again(c);
    }
    if (c->rest_next < c->rest_count) {
        av_packet_move_ref(c->packet, c->rest[c->rest_next]);
        av_packet_free(&c->rest[c->rest_next++]);
    }
    *number = (uint64_t)c->packet->pts;
    *kind = c->packet->flags & AV_PKT_FLAG_KEY ? BUF_KEYFRAME : *number < c->highest ? BUF_BFRAME : BUF_PFRAME;
    if (*number > c->highest) c->highest = *number;
    return CODEC_HAS;
}

enum codec_next codec_next(struct codec *c, uint64_t *number, uint32_t *kind) {
    if (c->encoder) return next_packet(c, number, kind);
    av_frame_unref(c->frame);
    while (c->waiting_count == 0) {
        if (!c->av) return c->is_finishing ? CODEC_ENDED : CODEC_WAITS;
        int const error = receive(c, c->frame);
        if (error == AVERROR(EAGAIN)) return CODEC_WAITS;
        if (error == AVERROR_EOF) return CODEC_ENDED;
        uint64_t const pts = (uint64_t)c->frame->pts;
        if (!error && (pts >= c->replayed || !was_given(c, pts))) {
            note_given(c, pts);
            break;
        }
        // One that cannot be decoded, or was out before the hardware failed; there may be others behind it.
        av_frame_unref(c->frame);
        if (is_hardware_error(c, error)) fall_back(c, UINT64_MAX);
    }
    if (c->waiting_count > 0) {
        av_frame_move_ref(c->frame, c->waiting[0]);
        av_frame_free(&c->waiting[0]);
        memmove(c->waiting, c->waiting + 1, sizeof(AVFrame *) * (size_t)--c->waiting_count);
    }
    c->tries = 0;
    *number = (uint64_t)c->frame->pts;
    bool const is_key = c->frame->flags & AV_FRAME_FLAG_KEY || (is_whole(c) && c->keys[*number % REMEMBERED] == *number + 1);
    *kind = is_key ? BUF_KEYFRAME : c->frame->pict_type == AV_PICTURE_TYPE_B ? BUF_BFRAME : BUF_PFRAME;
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
    c->inside = 0;
    c->is_finishing = false;
    if (is_whole(c)) avcodec_free_context(&c->av);  // the next picture that needs no other opens it
    else if (c->av) avcodec_flush_buffers(c->av);
}

void codec_close(struct codec *c) {
    forget_kept(c, c->kept_count);
    drop_waiting(c);
    free(c->waiting);
    while (c->rest_next < c->rest_count) av_packet_free(&c->rest[c->rest_next++]);
    free(c->rest);
    while (c->held_count) forget_held(c, 0);
    free(c->held);
    av_bsf_free(&c->cropper);
    free(c->kept);
    free(c->headers);
    av_frame_free(&c->frame);
    av_packet_free(&c->packet);
    avcodec_free_context(&c->av);
    guard_end(&c->work);
    sws_freeContext(c->scaler);
    free(c);
}
