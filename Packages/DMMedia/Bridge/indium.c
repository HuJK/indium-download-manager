/*
 * The protocol `indium:<name>`: what is written to it is given to the host. For ffmpeg's -progress and ffprobe's -o.
 *
 * Built as a part of libavformat (scripts/build-ffmpeg.sh). Like FFmpeg itself this file may be used under the GNU
 * Lesser General Public License, version 2.1 or later.
 */
#include "indiumhost.h"

#include "libavutil/error.h"
#include "libavutil/mem.h"
#include "libavutil/avstring.h"
#include "url.h"

typedef struct IndiumContext {
    char *name;
} IndiumContext;

static int indium_open_output(URLContext *h, const char *url, int flags)
{
    IndiumContext *c = h->priv_data;
    if (!(flags & AVIO_FLAG_WRITE) || !indium_media_current())
        return AVERROR(EPERM);
    av_strstart(url, "indium:", &url);
    h->is_streamed = 1;
    c->name = av_strdup(url);
    return c->name ? 0 : AVERROR(ENOMEM);
}

static int indium_write(URLContext *h, const unsigned char *buf, int size)
{
    IndiumContext *c = h->priv_data;
    const indium_media_host *host = indium_media_current();
    if (host)
        host->output(host->context, c->name, buf, size);
    return size;
}

static int indium_close(URLContext *h)
{
    IndiumContext *c = h->priv_data;
    av_freep(&c->name);
    return 0;
}

const URLProtocol ff_indium_protocol = {
    .name           = "indium",
    .url_open       = indium_open_output,
    .url_write      = indium_write,
    .url_close      = indium_close,
    .priv_data_size = sizeof(IndiumContext),
};
