/*
 * http and https, opened by the app: in the place of FFmpeg's own client (libavformat/http.c), whose options and
 * functions the demuxers use are here under the same names.
 *
 * Built as a part of libavformat (scripts/build-ffmpeg.sh). Like FFmpeg itself this file may be used under the GNU
 * Lesser General Public License, version 2.1 or later.
 */
#include <inttypes.h>

#include "indiumhost.h"

#include "libavutil/avstring.h"
#include "libavutil/bprint.h"
#include "libavutil/mem.h"
#include "libavutil/opt.h"
#include "http.h"
#include "internal.h"
#include "url.h"

/* As long as url_read may take before it looks around (URLProtocol). */
#define WAIT_MS 100

typedef struct HTTPContext {
    const AVClass *class;
    void *request;
    const indium_media_host *host;
    int64_t off, end_off, filesize;
    int seekable, ranges, code;
    char *location, *new_location, *headers, *user_agent, *referer, *cookies;
    uint8_t *mime_type;
    /* Taken and of no use here: the app keeps connections, and has proxies of its own. */
    char *http_proxy, *method;
    int multiple_requests, icy;
} HTTPContext;

#define OFFSET(x) offsetof(HTTPContext, x)
#define D AV_OPT_FLAG_DECODING_PARAM
#define E AV_OPT_FLAG_ENCODING_PARAM
static const AVOption options[] = {
    { "seekable", "control seekability of connection", OFFSET(seekable), AV_OPT_TYPE_BOOL, { .i64 = -1 }, -1, 1, D },
    { "headers", "set custom HTTP headers", OFFSET(headers), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, D | E },
    { "user_agent", "override User-Agent header", OFFSET(user_agent), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, D },
    { "referer", "override referer header", OFFSET(referer), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, D },
    { "cookies", "set cookies to be sent in applicable future requests, use newline delimited Set-Cookie HTTP field value syntax", OFFSET(cookies), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, D },
    { "offset", "initial byte offset", OFFSET(off), AV_OPT_TYPE_INT64, { .i64 = 0 }, 0, INT64_MAX, D },
    { "end_offset", "try to limit the request to bytes preceding this offset", OFFSET(end_off), AV_OPT_TYPE_INT64, { .i64 = 0 }, 0, INT64_MAX, D },
    { "location", "The actual location of the data received", OFFSET(location), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, D | E },
    { "mime_type", "export the MIME type", OFFSET(mime_type), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, AV_OPT_FLAG_EXPORT | AV_OPT_FLAG_READONLY },
    { "http_proxy", "not used", OFFSET(http_proxy), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, D | E },
    { "method", "not used", OFFSET(method), AV_OPT_TYPE_STRING, { .str = NULL }, 0, 0, D | E },
    { "multiple_requests", "not used", OFFSET(multiple_requests), AV_OPT_TYPE_BOOL, { .i64 = 0 }, 0, 1, D | E },
    { "icy", "not used", OFFSET(icy), AV_OPT_TYPE_BOOL, { .i64 = 1 }, 0, 1, D },
    { NULL }
};

/* The cookies that belong to this host, as a header. */
static void add_cookies(AVBPrint *out, const char *cookies, const char *host)
{
    char *all = av_strdup(cookies), *next = all, *line, *save = NULL;
    int any = 0;
    if (!all)
        return;
    while ((line = av_strtok(next, "\n", &save))) {
        AVDictionary *cookie = NULL, *attributes = NULL;
        const AVDictionaryEntry *pair;
        const char *domain;
        next = NULL;
        if (ff_http_parse_set_cookie(line, &cookie, &attributes) >= 0 && (pair = av_dict_iterate(cookie, NULL))) {
            domain = ff_http_cookie_domain(attributes);
            if (domain && *domain == '.')
                domain++;
            if (!domain || (strlen(host) >= strlen(domain) && !av_strcasecmp(host + strlen(host) - strlen(domain), domain)
                            && (strlen(host) == strlen(domain) || host[strlen(host) - strlen(domain) - 1] == '.')))
                av_bprintf(out, "%s%s=%s", any++ ? "; " : "Cookie: ", pair->key, pair->value);
        }
        av_dict_free(&cookie);
        av_dict_free(&attributes);
    }
    if (any)
        av_bprintf(out, "\r\n");
    av_free(all);
}

static void end_request(HTTPContext *s)
{
    if (s->request)
        s->host->http_close(s->request);
    s->request = NULL;
}

/* Asks for the file from s->off on, and waits for the answer. */
static int request(URLContext *h)
{
    HTTPContext *s = h->priv_data;
    const indium_media_answer *answer = NULL;
    AVBPrint headers;
    char host[1024];
    int ret = 0;

    end_request(s);
    s->host = indium_media_current();
    if (!s->host)
        return AVERROR(EPERM);
    av_bprint_init(&headers, 0, AV_BPRINT_SIZE_UNLIMITED);
    if (s->user_agent)
        av_bprintf(&headers, "User-Agent: %s\r\n", s->user_agent);
    if (s->referer)
        av_bprintf(&headers, "Referer: %s\r\n", s->referer);
    if (s->off > 0 || s->end_off || s->seekable) {
        av_bprintf(&headers, "Range: bytes=%" PRId64 "-", s->off);
        if (s->end_off)
            av_bprintf(&headers, "%" PRId64, s->end_off - 1);
        av_bprintf(&headers, "\r\n");
    }
    if (s->cookies) {
        av_url_split(NULL, 0, NULL, 0, host, sizeof(host), NULL, NULL, 0, s->location);
        add_cookies(&headers, s->cookies, host);
    }
    if (s->headers)
        av_bprintf(&headers, "%s%s", s->headers, av_strnlen(s->headers, 1) && s->headers[strlen(s->headers) - 1] != '\n' ? "\r\n" : "");
    if (av_bprint_is_complete(&headers))
        s->request = s->host->http_open(s->host->context, s->location, headers.str, s->off);
    av_bprint_finalize(&headers, NULL);
    if (!s->request)
        return AVERROR(ENOMEM);
    while (!(answer = s->host->http_answer(s->request, WAIT_MS)))
        if (indium_media_stopped() || ff_check_interrupt(&h->interrupt_callback)) {
            ret = AVERROR_EXIT;
            goto failed;
        }
    s->code = answer->status;
    if (answer->status < 0) {
        av_log(h, AV_LOG_ERROR, "%s\n", answer->message ? answer->message : "the request failed");
        ret = AVERROR(EIO);
        goto failed;
    }
    if (answer->status < 200 || answer->status >= 300) {
        av_log(h, AV_LOG_ERROR, "HTTP %d\n", answer->status);
        ret = ff_http_averror(answer->status, AVERROR(EIO));
        goto failed;
    }
    /* From the beginning although it was asked for the middle. */
    if (s->off > 0 && answer->status != 206) {
        ret = AVERROR(ESPIPE);
        goto failed;
    }
    s->filesize = answer->size;
    s->ranges   = s->seekable && answer->ranges;
    h->is_streamed = !s->ranges;
    av_freep(&s->mime_type);
    if (answer->type)
        s->mime_type = av_strdup(answer->type);
    if (answer->url && strcmp(answer->url, s->location)) {
        av_freep(&s->new_location);
        s->new_location = av_strdup(answer->url);
        av_freep(&s->location);
        s->location = av_strdup(answer->url);
        if (!s->location)
            ret = AVERROR(ENOMEM);
    }
    if (ret >= 0)
        return 0;
failed:
    end_request(s);
    return ret;
}

static int http_open(URLContext *h, const char *uri, int flags, AVDictionary **options)
{
    HTTPContext *s = h->priv_data;
    if (flags & AVIO_FLAG_WRITE) {
        av_log(h, AV_LOG_ERROR, "Writing to a web address is not supported.\n");
        return AVERROR(ENOSYS);
    }
    av_freep(&s->location);
    s->location = av_strdup(uri);
    s->filesize = -1;
    return s->location ? request(h) : AVERROR(ENOMEM);
}

static int http_read(URLContext *h, uint8_t *buf, int size)
{
    HTTPContext *s = h->priv_data;
    int got;
    if (indium_media_stopped())
        return AVERROR_EXIT;
    if (!s->request)
        return AVERROR_EOF;
    got = s->host->http_read(s->request, buf, size, WAIT_MS);
    if (got == -2)
        return AVERROR(EAGAIN);
    if (got > 0) {
        s->off += got;
        return got;
    }
    end_request(s);
    if (got == 0 && (s->filesize < 0 || s->end_off || s->off >= s->filesize))
        return AVERROR_EOF;
    /* It broke off: go on from there, when the server can. */
    if (s->ranges && s->filesize > 0 && s->off < s->filesize) {
        int ret = request(h);
        return ret < 0 ? ret : AVERROR(EAGAIN);
    }
    return got ? AVERROR(EIO) : AVERROR_EOF;
}

static int64_t http_seek(URLContext *h, int64_t off, int whence)
{
    HTTPContext *s = h->priv_data;
    int64_t before = s->off;
    int ret;
    if (whence == AVSEEK_SIZE)
        return s->filesize >= 0 ? s->filesize : AVERROR(ENOSYS);
    if (whence == SEEK_CUR)
        off += s->off;
    else if (whence == SEEK_END && s->filesize >= 0)
        off += s->filesize;
    else if (whence != SEEK_SET)
        return AVERROR(EINVAL);
    if (off < 0)
        return AVERROR(EINVAL);
    if (off == s->off && s->request)
        return off;
    if (h->is_streamed)
        return AVERROR(ENOSYS);
    s->off = off;
    if (s->filesize >= 0 && off >= s->filesize) { /* nothing is there */
        end_request(s);
        return off;
    }
    ret = request(h);
    if (ret < 0) {
        s->off = before;
        return ret;
    }
    return off;
}

static int http_close(URLContext *h)
{
    HTTPContext *s = h->priv_data;
    end_request(s);
    av_freep(&s->new_location);
    return 0;
}

void ff_http_init_auth_state(URLContext *dest, const URLContext *src) { }

int ff_http_do_new_request(URLContext *h, const char *uri) { return ff_http_do_new_request2(h, uri, NULL); }

int ff_http_do_new_request2(URLContext *h, const char *uri, AVDictionary **opts)
{
    HTTPContext *s = h->priv_data;
    int ret;
    s->off = s->end_off = 0;
    av_freep(&s->new_location);
    if (opts && (ret = av_opt_set_dict(s, opts)) < 0)
        return ret;
    return http_open(h, uri, AVIO_FLAG_READ, NULL);
}

const char *ff_http_get_new_location(URLContext *h) { return ((HTTPContext *)h->priv_data)->new_location; }

static const AVClass http_class = {
    .class_name = "http",
    .item_name  = av_default_item_name,
    .option     = options,
    .version    = LIBAVUTIL_VERSION_INT,
};

const URLProtocol ff_http_protocol = {
    .name                = "http",
    .url_open2           = http_open,
    .url_read            = http_read,
    .url_seek            = http_seek,
    .url_close           = http_close,
    .priv_data_size      = sizeof(HTTPContext),
    .priv_data_class     = &http_class,
    .flags               = URL_PROTOCOL_FLAG_NETWORK,
    .default_whitelist   = "http,https,tls,rtp,tcp,udp,crypto,data",
};

const URLProtocol ff_https_protocol = {
    .name                = "https",
    .url_open2           = http_open,
    .url_read            = http_read,
    .url_seek            = http_seek,
    .url_close           = http_close,
    .priv_data_size      = sizeof(HTTPContext),
    .priv_data_class     = &http_class,
    .flags               = URL_PROTOCOL_FLAG_NETWORK,
    .default_whitelist   = "http,https,tls,rtp,tcp,udp,crypto,data",
};
