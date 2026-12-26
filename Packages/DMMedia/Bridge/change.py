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

# The app's signals and its terminal are not the tool's. It is stopped from the outside instead.
REGISTER = """
extern void indium_media_register(const char *tool, int (*run)(int, char **), void (*stop)(void), void *inside);
%s
__attribute__((constructor)) static void indium_begin(void) { indium_media_register("%s", main, %s, &%s); }
"""
ffmpeg = (root / "fftools/ffmpeg.c").read_text(encoding="utf-8")
begin = ffmpeg.index("void term_init(void)\n{")
end = ffmpeg.index("\n}\n", begin)
handler = ffmpeg.index("static void\nsigterm_handler(int sig)")
handler_end = ffmpeg.index("\n}\n", handler)
ffmpeg = (ffmpeg[:handler] + ffmpeg[handler_end + 3:begin] + "void term_init(void)\n{\n    stdin_interaction = 0;" + ffmpeg[end:]
          + REGISTER % ("static void indium_stop(void)\n{\n    received_sigterm = 15;\n    received_nb_signals += 2; /* what blocks is to end, too */\n}", "ffmpeg", "indium_stop", "nb_input_files"))
changed["fftools/ffmpeg.c"] = ffmpeg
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
