// What a packet says of its stream's pictures, before any decoder has seen it: a whole decoder of the system's has to be told
// when it is opened (videohardware.h). libavcodec's own parsers know how large pictures are, and its readers of headers
// (cbs.h, which is not for others: this file is only built with libavcodec's sources at hand) know the colors.
#include <libavcodec/cbs.h>
#include <libavcodec/cbs_h264.h>
#include <libavcodec/cbs_h265.h>
#include <libavcodec/cbs_vp9.h>
#include "videohardware.h"

// The colors of H.264 and HEVC are numbered as in libavutil.
#define TAKE_COLORS(vui, says) do {                                                                    \
    if ((vui).video_signal_type_present_flag) {                                                        \
        (says)->color_range = (vui).video_full_range_flag ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;       \
        if ((vui).colour_description_present_flag)                                                     \
            (says)->color_primaries = (enum AVColorPrimaries)(vui).colour_primaries,                   \
            (says)->color_trc = (enum AVColorTransferCharacteristic)(vui).transfer_characteristics,    \
            (says)->colorspace = (enum AVColorSpace)(vui).matrix_coefficients;                         \
    }                                                                                                  \
} while (0)

static void take_vp9(const VP9RawFrameHeader *h, AVFrame *says) {
    if (h->frame_type != VP9_KEY_FRAME || h->show_existing_frame) return;
    says->width = h->frame_width_minus_1 + 1, says->height = h->frame_height_minus_1 + 1;
    bool const halves = h->profile_low_bit == 0;  // the other profiles have more color than there is a layout for
    says->format = !h->profile_high_bit ? halves ? AV_PIX_FMT_YUV420P : AV_PIX_FMT_YUV444P : h->ten_or_twelve_bit ? AV_PIX_FMT_YUV420P12 : AV_PIX_FMT_YUV420P10;
    says->color_range = h->color_range ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
    switch (h->color_space) {
        case VP9_CS_BT_601: case VP9_CS_SMPTE_170: says->color_primaries = AVCOL_PRI_SMPTE170M, says->colorspace = AVCOL_SPC_SMPTE170M; break;
        case VP9_CS_BT_709: says->color_primaries = AVCOL_PRI_BT709, says->colorspace = AVCOL_SPC_BT709; break;
        case VP9_CS_BT_2020: says->color_primaries = AVCOL_PRI_BT2020, says->colorspace = AVCOL_SPC_BT2020_NCL; break;
        default: break;
    }
}

static void read_units(enum AVCodecID id, const uint8_t *data, int size, AVFrame *says) {
    static const CodedBitstreamUnitType h264[] = {H264_NAL_SPS}, hevc[] = {HEVC_NAL_VPS, HEVC_NAL_SPS};
    CodedBitstreamContext *context = NULL;
    CodedBitstreamFragment units = {0};
    if (ff_cbs_init(&context, id, NULL) != 0) return;
    if (id == AV_CODEC_ID_H264) context->decompose_unit_types = h264, context->nb_decompose_unit_types = 1;
    if (id == AV_CODEC_ID_HEVC) context->decompose_unit_types = hevc, context->nb_decompose_unit_types = 2;
    // What was read before something broken is as good.
    (void)ff_cbs_read(context, &units, NULL, data, (size_t)size);
    for (int i = 0; i < units.nb_units; i++) {
        const void *content = units.units[i].content;
        if (!content) continue;
        if (id == AV_CODEC_ID_VP9) {
            take_vp9(&((const VP9RawFrame *)content)->header, says);
        } else if (id == AV_CODEC_ID_H264 && units.units[i].type == H264_NAL_SPS) {
            const H264RawSPS *sps = content;
            if (sps->vui_parameters_present_flag) TAKE_COLORS(sps->vui, says);
            says->crop_left = sps->frame_cropping_flag ? sps->frame_crop_left_offset : 0, says->crop_top = sps->frame_cropping_flag ? sps->frame_crop_top_offset : 0;
        } else if (id == AV_CODEC_ID_HEVC && units.units[i].type == HEVC_NAL_SPS) {
            const H265RawSPS *sps = content;
            if (sps->vui_parameters_present_flag) TAKE_COLORS(sps->vui, says);
            says->crop_left = sps->conformance_window_flag ? sps->conf_win_left_offset : 0, says->crop_top = sps->conformance_window_flag ? sps->conf_win_top_offset : 0;
        }
    }
    ff_cbs_fragment_free(&units);
    ff_cbs_close(&context);
}

bool video_headers(enum AVCodecID id, const uint8_t *data, int size, AVFrame *says) {
    if (id == AV_CODEC_ID_VP9) {
        read_units(id, data, size, says);
        return says->width > 0;
    }
    AVCodecParserContext *parser = av_parser_init(id);
    AVCodecContext *av = avcodec_alloc_context3(NULL);
    if (parser && av) {
        av->codec_id = id, av->codec_type = AVMEDIA_TYPE_VIDEO;
        parser->flags |= PARSER_FLAG_COMPLETE_FRAMES;
        uint8_t *out;
        int out_size;
        av_parser_parse2(parser, av, &out, &out_size, data, size, 0, 0, 0);
        says->width = parser->width > 0 ? parser->width : av->width, says->height = parser->height > 0 ? parser->height : av->height;
        says->format = parser->format >= 0 ? parser->format : AV_PIX_FMT_YUV420P;
        says->color_range = av->color_range, says->color_primaries = av->color_primaries, says->color_trc = av->color_trc, says->colorspace = av->colorspace;
        if (id == AV_CODEC_ID_H264 || id == AV_CODEC_ID_HEVC) read_units(id, data, size, says);
    }
    if (parser) av_parser_close(parser);
    avcodec_free_context(&av);
    return says->width > 0;
}
