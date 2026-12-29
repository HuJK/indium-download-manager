// What a video device (the emulator's, by videotable.c) asks of a codec (videocodec.c). One thread at a time uses a codec.
#ifndef INDIUM_VIDEO_H
#define INDIUM_VIDEO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// V4L2's numbers: formats, and the flags of a buffer.
#define FOURCC(a, b, c, d) ((uint32_t)(a) | (uint32_t)(b) << 8 | (uint32_t)(c) << 16 | (uint32_t)(d) << 24)
#define BUF_KEYFRAME 0x8
#define BUF_PFRAME 0x10
#define BUF_BFRAME 0x20
#define PIX_H264 FOURCC('H', '2', '6', '4')
#define PIX_HEVC FOURCC('H', 'E', 'V', 'C')
#define PIX_VP8 FOURCC('V', 'P', '8', '0')
#define PIX_VP9 FOURCC('V', 'P', '9', '0')
#define PIX_AV1 FOURCC('A', 'V', '0', '1')
#define PIX_MPEG2 FOURCC('M', 'P', 'G', '2')
#define PIX_MPEG4 FOURCC('M', 'P', 'G', '4')
#define PIX_NV12 FOURCC('N', 'V', '1', '2')
#define PIX_YUV420 FOURCC('Y', 'U', '1', '2')
#define PIX_P010 FOURCC('P', '0', '1', '0')

// Nothing larger is decoded or encoded.
#define MAX_SIDE 8192

struct codec;

// How pictures are laid out in a buffer: the planes one after the other, `stride` bytes a line (half of it for each of the two
// small planes of YUV420), `lines` lines of luma.
struct layout {
    uint32_t pixels;
    int stride, lines;
};

// The pictures of a stream. The color* are V4L2's numbers, 0 where the stream does not say.
struct picture {
    int width, height, depth;
    uint8_t colorspace, ycbcr_enc, quantization, xfer_func;
};

struct encoder_setup {
    uint32_t coded;
    struct picture picture;
    int rate, rate_base;  // frames in a second: rate / rate_base
    int64_t bitrate, peak;
    bool constant;
    int gop, b_frames, profile, level;  // the last two are V4L2's menu numbers, -1 for any
};

// Which there are, in the order they are listed; 0 behind the last.
const uint32_t *codec_coded(bool encoder);

struct codec *codec_open_decoder(uint32_t coded);
struct codec *codec_open_encoder(const struct encoder_setup *setup);
void codec_close(struct codec *codec);
// Who does the work, by name.
const char *codec_by(struct codec *codec);
// For tests (videotest.c): whether those opened from now on may use hardware.
void codec_use_hardware(bool may);
// Of all ways there are only the one with this name, and what that does not do is not done without it; before any codec.
void codec_use_only(const char *name);
// Forgets all it was given: the stream goes on somewhere else.
void codec_flush(struct codec *codec);

// Numbers go up by one, and come back with what was made of what was given with them. False: that was broken.
bool codec_decode(struct codec *codec, const void *data, size_t size, uint64_t number);
bool codec_encode(struct codec *codec, const void *memory, struct layout layout, uint64_t number, bool key);
// No more comes: codec_next gives the rest.
void codec_finish(struct codec *codec);

enum codec_next { CODEC_WAITS, CODEC_HAS, CODEC_ENDED };
// The next picture or packet, which stays until the next call. `kind` is BUF_KEYFRAME, BUF_PFRAME or BUF_BFRAME.
enum codec_next codec_next(struct codec *codec, uint64_t *number, uint32_t *kind);

// It said that it waits, but works on what it has, and does not tell when that is done: it is to be asked again.
bool codec_is_busy(struct codec *codec);

// The stream's pictures as far as is known; false: nothing yet.
bool codec_stream(struct codec *codec, struct picture *picture);
// Of the one at hand.
struct picture codec_picture(struct codec *codec);
void codec_copy_picture(struct codec *codec, void *memory, struct layout layout);
const void *codec_packet(struct codec *codec, size_t *size);

#endif
