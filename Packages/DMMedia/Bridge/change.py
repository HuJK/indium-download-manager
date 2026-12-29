#!/usr/bin/env python3
"""change.py <FFmpeg's folder>: the few places of FFmpeg that are changed for running inside the app. Each has to be found
exactly as often as it is known to be there; otherwise nothing is written and the build stops."""
import pathlib, sys
root = pathlib.Path(sys.argv[1])
changed = {}

def change(file, *edits):
    text = (root / file).read_text(encoding="utf-8")
    for old, new, count in edits:
        if text.count(old) != count:
            sys.exit(f"{file}: found {text.count(old)} times instead of {count}: {old!r}")
        text = text.replace(old, new)
    changed[file] = text

# https is the app's: it needs no TLS library here.
change("configure", ('https_protocol_select="tls_protocol"', 'https_protocol_select="tcp_protocol"', 1))
# What is written to `indium:` goes to the host (indium.c).
change("libavformat/protocols.c", ("extern const URLProtocol ff_http_protocol;\n", "extern const URLProtocol ff_http_protocol;\nextern const URLProtocol ff_indium_protocol;\n", 1))
change("libavformat/Makefile", ("OBJS-$(CONFIG_HTTP_PROTOCOL) ", "OBJS-$(CONFIG_INDIUM_PROTOCOL) += indium.o\nOBJS-$(CONFIG_HTTP_PROTOCOL) ", 1))

# For the head of a file, Android's encoder is given a picture that nobody sees, and its end. The system's own encoders do not
# forget that end, neither emptied nor stopped, and end the film with it: the film gets an encoder of its own.
change("libavcodec/mediacodecenc.c",
       # Not every phone's takes the other layout; what comes in it is turned into this one.
       ("    AV_PIX_FMT_YUV420P,\n    AV_PIX_FMT_NV12,\n", "    AV_PIX_FMT_NV12,\n", 1),
       ("    int eof_sent;\n", "    int eof_sent;\n    int again;\n", 1),
       ("        s->eof_sent = 0;\n        ff_AMediaCodec_flush(s->codec);", "        s->eof_sent = 0;\n        s->again = 1;", 1),
       ("    ret = mediacodec_generate_extradata(avctx);\n", """    ret = mediacodec_generate_extradata(avctx);
    if (ret >= 0 && s->again) {
        s->extradata_size = 0;
        ff_AMediaCodec_stop(s->codec);
        ff_AMediaCodec_delete(s->codec);
        s->codec = s->name ? ff_AMediaCodec_createCodecByName(s->name, s->use_ndk_codec) : ff_AMediaCodec_createEncoderByType(codec_mime, s->use_ndk_codec);
        if (!s->codec) {
            ret = AVERROR_EXTERNAL;
            goto bailout;
        }
        ret = ff_AMediaCodec_configure(s->codec, format, s->window, NULL, ff_AMediaCodec_getConfigureFlagEncode(s->codec));
        if (!ret)
            ret = ff_AMediaCodec_start(s->codec);
    }
""", 1))

# Of a short film Android's decoder says only after the end what the pictures are like. The tool does not expect to hear at the end
# that there is nothing yet, and would end the whole app: the decoder is asked again until it is at its end, or silent for long.
change("libavcodec/mediacodecdec_common.c",
       ("    int64_t output_dequeue_timeout_us = OUTPUT_DEQUEUE_TIMEOUT_US;\n", "    int64_t output_dequeue_timeout_us = OUTPUT_DEQUEUE_TIMEOUT_US;\n    int silent = 0;\n", 1),
       ("    index = ff_AMediaCodec_dequeueOutputBuffer(codec, &info, output_dequeue_timeout_us);\n", "again:\n    index = ff_AMediaCodec_dequeueOutputBuffer(codec, &info, output_dequeue_timeout_us);\n", 1),
       ("    if (s->draining && s->eos)\n        return AVERROR_EOF;\n    return AVERROR(EAGAIN);\n", """    if (s->draining && !s->eos) {
        if (!ff_AMediaCodec_infoTryAgainLater(codec, index) || ++silent < 10)
            goto again;
        s->eos = 1;
    }
    if (s->draining && s->eos)
        return AVERROR_EOF;
    return AVERROR(EAGAIN);
""", 1))

# Apple's decoder is asked for pictures of the size that is to be seen, and gives them from the first column and line: what a
# stream cuts off on the left or above would be seen, and as much be missing on the other side. Such a stream is decoded without it.
change("libavcodec/videotoolbox.c",
       ("    vtctx->logctx = avctx;\n", """    vtctx->logctx = avctx;

#if CONFIG_H264_VIDEOTOOLBOX_HWACCEL
    if (avctx->codec_id == AV_CODEC_ID_H264) {
        const H264Context *h = avctx->priv_data;
        if (h->crop_left || h->crop_top)
            return AVERROR(ENOSYS);
    }
#endif
#if CONFIG_HEVC_VIDEOTOOLBOX_HWACCEL
    if (avctx->codec_id == AV_CODEC_ID_HEVC) {
        const HEVCSPS *sps = ((const HEVCContext *)avctx->priv_data)->layers[0].sps;
        if (sps && (sps->output_window.left_offset || sps->output_window.top_offset))
            return AVERROR(ENOSYS);
    }
#endif
""", 1))

# Kvazaar codes blocks of eight and says itself how much of the last ones is to be seen; it only has to be given whole ones.
change("libavcodec/libkvazaar.c",
       ("    /* Kvazaar requires width and height to be multiples of eight. */\n    if (avctx->width % 8 || avctx->height % 8) {", "    if (avctx->width % 2 || avctx->height % 2) {", 1),
       ("dimensions are not a multiple of 8 ", "dimensions are not a multiple of 2 ", 1),
       ("ctx->api->picture_alloc(frame->width, frame->height);", "ctx->api->picture_alloc(FFALIGN(frame->width, 8), FFALIGN(frame->height, 8));", 1),
       ("              frame->width,\n              frame->width / 2,\n              frame->width / 2,\n", "              input_pic->stride,\n              input_pic->stride / 2,\n              input_pic->stride / 2,\n", 1),
       ("                           frame->format, frame->width, frame->height);\n", """                           frame->format, frame->width, frame->height);
            for (int i = 0; i < 3; i++) {
                int width = frame->width >> !!i, height = frame->height >> !!i, stride = dst_linesizes[i];
                for (int y = 0; y < height; y++)
                    memset(dst[i] + y * stride + width, dst[i][y * stride + width - 1], stride - width);
                for (int y = height; y < input_pic->height >> !!i; y++)
                    memcpy(dst[i] + y * stride, dst[i] + (height - 1) * stride, stride);
            }
""", 1))

# The app's signals and its terminal are not the tool's. It is stopped from the outside instead.
REGISTER = """
extern void indium_media_register(const char *tool, int (*run)(int, char **), void (*stop)(void), void *inside);
%s
__attribute__((constructor)) static void indium_begin(void) { indium_media_register("%s", main, %s, &%s); }
"""
ffmpeg = (root / "fftools/ffmpeg.c").read_text(encoding="utf-8")
# An app has these threads already, and is ended when somebody sets them up again.
BINDER = "    android_binder_threadpool_init_if_required();\n"
if ffmpeg.count(BINDER) != 1:
    sys.exit("fftools/ffmpeg.c: the threads for Android's binder are set up elsewhere")
ffmpeg = ffmpeg.replace(BINDER, "")
begin = ffmpeg.index("void term_init(void)\n{")
end = ffmpeg.index("\n}\n", begin)
handler = ffmpeg.index("static void\nsigterm_handler(int sig)")
handler_end = ffmpeg.index("\n}\n", handler)
ffmpeg = (ffmpeg[:handler] + ffmpeg[handler_end + 3:begin] + "void term_init(void)\n{\n    stdin_interaction = 0;" + ffmpeg[end:]
          + REGISTER % ("static void indium_stop(void)\n{\n    received_sigterm = 15;\n    received_nb_signals += 2; /* what blocks is to end, too */\n}", "ffmpeg", "indium_stop", "nb_input_files"))
changed["fftools/ffmpeg.c"] = ffmpeg
# A run that was stopped does not encode what still waits, nor the pictures that the encoder keeps back: nobody wants the file,
# and with a large picture that is many seconds in which no other run gets this copy.
STOPPED = "if (indium_media_stopped())\n"
change("fftools/ffmpeg_enc.c",
       ('#include "ffmpeg.h"\n', '#include "ffmpeg.h"\n#include "indiumhost.h"\n', 1),
       ("    ret = avcodec_send_frame(enc, frame);\n", f"    {STOPPED}        return AVERROR_EOF;\n    ret = avcodec_send_frame(enc, frame);\n", 1),
       ("        ret = avcodec_receive_packet(enc, pkt);\n", f"        {STOPPED}            return AVERROR_EOF;\n        ret = avcodec_receive_packet(enc, pkt);\n", 1))
# Nobody is at a keyboard to be asked.
change("fftools/ffmpeg_opt.c", ("int stdin_interaction = 1;", "int stdin_interaction = 0;", 1), ("                signal(SIGINT, SIG_DFL);\n", "", 1))
# exit() would end the app.
change("fftools/ffprobe.c", ("exit(1);", "indium_media_exit(1);", 5))
changed["fftools/ffprobe.c"] = ('#include "indiumhost.h"\n' + changed["fftools/ffprobe.c"]) + REGISTER % ("", "ffprobe", "NULL", "output_filename")

# How much is logged is each run's own, not the library's; and what a tool may set for the whole library when it is alone
# in a process, it does not set here.
WHOLE = ["av_log_set_callback(", "av_log_set_flags(", "av_max_alloc(", "av_force_cpu_flags(", "av_cpu_force_count(", "setvbuf("]
found = 0
for path in sorted((root / "fftools").glob("*.c")):
    file = f"fftools/{path.name}"
    text = changed.get(file, path.read_text(encoding="utf-8"))
    new = text.replace("av_log_set_level(", "indium_media_set_level(").replace("av_log_get_level(", "indium_media_level(")
    for name in WHOLE:
        new = new.replace(name, "INDIUM_NOTHING(")
    if new != text:
        changed[file] = '#include "indiumhost.h"\n' + new
        found += 1
if found != 5:
    sys.exit(f"fftools: the log level is used in {found} files instead of 5")

for file, text in changed.items():
    (root / file).write_text(text, encoding="utf-8")
