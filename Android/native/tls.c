#include "tls.h"

#include <brotli/decode.h>
#include <openssl/bio.h>
#include <openssl/bytestring.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pool.h>
#include <openssl/ssl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

struct indium_tls {
    SSL *ssl;
    void (*identify)(void *context, indium_tls *tls, const char *host);
    void *context;
};

static SSL_CTX *client, *server;
static const uint8_t http[] = {8, 'h', 't', 't', 'p', '/', '1', '.', '1'};

static enum ssl_verify_result_t anybody(SSL *ssl, uint8_t *alert) {
    (void) ssl, (void) alert;
    return ssl_verify_ok;
}

static int choose_protocol(SSL *ssl, const uint8_t **out, uint8_t *out_size, const uint8_t *in, unsigned in_size, void *unused) {
    (void) ssl, (void) unused;
    return SSL_select_next_proto((uint8_t **) out, out_size, http, sizeof(http), in, in_size) == OPENSSL_NPN_NEGOTIATED ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_NOACK;
}

static int name_known(SSL *ssl, void *unused) {
    (void) unused;
    indium_tls *tls = SSL_get_app_data(ssl);
    const char *host = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
    tls->identify(tls->context, tls, host != NULL ? host : "");
    return 1;
}

static void make_contexts(void) {
    client = SSL_CTX_new(TLS_with_buffers_method());
    SSL_CTX_set_min_proto_version(client, TLS1_2_VERSION);
    SSL_CTX_set_custom_verify(client, SSL_VERIFY_PEER, anybody);
    SSL_CTX_set_alpn_protos(client, http, sizeof(http));
    SSL_CTX_set_grease_enabled(client, 1);
    server = SSL_CTX_new(TLS_with_buffers_method());
    SSL_CTX_set_min_proto_version(server, TLS1_2_VERSION);
    SSL_CTX_set_alpn_select_cb(server, choose_protocol, NULL);
    SSL_CTX_set_cert_cb(server, name_known, NULL);
}

static indium_tls *make(int is_server) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, make_contexts);
    indium_tls *tls = calloc(1, sizeof(*tls));
    if (tls == NULL)
        return NULL;
    tls->ssl = SSL_new(is_server ? server : client);
    BIO *in = BIO_new(BIO_s_mem()), *out = BIO_new(BIO_s_mem());
    if (tls->ssl == NULL || in == NULL || out == NULL) {
        BIO_free(in);
        BIO_free(out);
        SSL_free(tls->ssl);
        free(tls);
        return NULL;
    }
    // An empty one means "later", not the end.
    BIO_set_mem_eof_return(in, -1);
    BIO_set_mem_eof_return(out, -1);
    SSL_set_bio(tls->ssl, in, out);
    SSL_set_app_data(tls->ssl, tls);
    if (is_server)
        SSL_set_accept_state(tls->ssl);
    else
        SSL_set_connect_state(tls->ssl);
    return tls;
}

indium_tls *indium_tls_client(const char *name) {
    indium_tls *tls = make(0);
    // An address is not a name (RFC 6066).
    if (tls != NULL && strchr(name, ':') == NULL && strspn(name, "0123456789.") != strlen(name))
        SSL_set_tlsext_host_name(tls->ssl, name);
    return tls;
}

indium_tls *indium_tls_server(void (*identify)(void *, indium_tls *, const char *), void *context) {
    indium_tls *tls = make(1);
    if (tls != NULL) {
        tls->identify = identify;
        tls->context = context;
    }
    return tls;
}

void indium_tls_free(indium_tls *tls) {
    SSL_free(tls->ssl);
    free(tls);
}

int indium_tls_identity(indium_tls *tls, const uint8_t *certificate, size_t certificate_size, const uint8_t *key, size_t key_size) {
    CBS bytes;
    CBS_init(&bytes, key, key_size);
    EVP_PKEY *private_key = EVP_parse_private_key(&bytes);
    CRYPTO_BUFFER *leaf = CRYPTO_BUFFER_new(certificate, certificate_size, NULL);
    int good = private_key != NULL && leaf != NULL && SSL_set_chain_and_key(tls->ssl, &leaf, 1, private_key, NULL);
    CRYPTO_BUFFER_free(leaf);
    EVP_PKEY_free(private_key);
    return good;
}

void indium_tls_feed(indium_tls *tls, const void *bytes, size_t size) {
    for (const uint8_t *at = bytes; size > 0;) {
        int n = BIO_write(SSL_get_rbio(tls->ssl), at, size > 1 << 30 ? 1 << 30 : (int) size);
        if (n <= 0)
            return;
        at += n;
        size -= (size_t) n;
    }
}

size_t indium_tls_pull(indium_tls *tls, void *bytes, size_t size) {
    int n = BIO_read(SSL_get_wbio(tls->ssl), bytes, size > 1 << 30 ? 1 << 30 : (int) size);
    return n > 0 ? (size_t) n : 0;
}

int indium_tls_handshake(indium_tls *tls) {
    ERR_clear_error();
    int n = SSL_do_handshake(tls->ssl);
    if (n == 1)
        return 1;
    int error = SSL_get_error(tls->ssl, n);
    return error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE ? 0 : -1;
}

int indium_tls_read(indium_tls *tls, void *bytes, int size) {
    ERR_clear_error();
    int n = SSL_read(tls->ssl, bytes, size);
    if (n > 0)
        return n;
    switch (SSL_get_error(tls->ssl, n)) {
    case SSL_ERROR_WANT_READ:
    case SSL_ERROR_WANT_WRITE: return 0;
    case SSL_ERROR_ZERO_RETURN: return -1;
    default: return -2;
    }
}

int indium_tls_write(indium_tls *tls, const void *bytes, size_t size) {
    ERR_clear_error();
    for (const uint8_t *at = bytes; size > 0;) {
        int n = SSL_write(tls->ssl, at, size > 1 << 30 ? 1 << 30 : (int) size);
        if (n <= 0)
            return 0;
        at += n;
        size -= (size_t) n;
    }
    return 1;
}

void indium_tls_end(indium_tls *tls) {
    ERR_clear_error();
    SSL_shutdown(tls->ssl);
}

size_t indium_tls_certificate(indium_tls *tls, size_t index, const uint8_t **bytes) {
    const STACK_OF(CRYPTO_BUFFER) *chain = SSL_get0_peer_certificates(tls->ssl);
    if (chain == NULL || index >= sk_CRYPTO_BUFFER_num(chain))
        return 0;
    const CRYPTO_BUFFER *certificate = sk_CRYPTO_BUFFER_value(chain, index);
    *bytes = CRYPTO_BUFFER_data(certificate);
    return CRYPTO_BUFFER_len(certificate);
}

// ==== Codings ====

struct indium_decoder {
    enum { GZIP, DEFLATE, BROTLI } kind;
    z_stream zlib;
    BrotliDecoderState *brotli;
    // zlib runs; its data has ended; a gzip member has, and another may follow.
    int is_open, has_ended, is_between;
    // The first byte of `deflate` data, until the second one says what it is.
    uint8_t first;
    int has_first;
};

indium_decoder *indium_decoder_new(const char *coding) {
    int kind = strcasecmp(coding, "gzip") == 0 || strcasecmp(coding, "x-gzip") == 0 ? GZIP : strcasecmp(coding, "deflate") == 0 ? DEFLATE : strcasecmp(coding, "br") == 0 ? BROTLI : -1;
    indium_decoder *decoder = kind < 0 ? NULL : calloc(1, sizeof(*decoder));
    if (decoder == NULL)
        return NULL;
    decoder->kind = kind;
    if (kind == BROTLI && (decoder->brotli = BrotliDecoderCreateInstance(NULL, NULL, NULL)) == NULL) {
        free(decoder);
        return NULL;
    }
    return decoder;
}

void indium_decoder_free(indium_decoder *decoder) {
    if (decoder->is_open)
        inflateEnd(&decoder->zlib);
    if (decoder->brotli != NULL)
        BrotliDecoderDestroyInstance(decoder->brotli);
    free(decoder);
}

typedef void (*sink)(void *context, const uint8_t *bytes, size_t size);

static int feed_brotli(indium_decoder *decoder, const uint8_t *bytes, size_t size, int end, sink out, void *context) {
    uint8_t buffer[32 << 10];
    while (!decoder->has_ended) {
        uint8_t *at = buffer;
        size_t room = sizeof(buffer);
        BrotliDecoderResult result = BrotliDecoderDecompressStream(decoder->brotli, &size, &bytes, &room, &at, NULL);
        if (at > buffer)
            out(context, buffer, (size_t) (at - buffer));
        if (result == BROTLI_DECODER_RESULT_ERROR)
            return 0;
        if (result == BROTLI_DECODER_RESULT_SUCCESS)
            decoder->has_ended = 1;
        if (result == BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT)
            return !end;
    }
    return 1;
}

// Inflates what there is. What is left of it when a member ends stays in `bytes`.
static int inflate_some(indium_decoder *decoder, const uint8_t **bytes, size_t *size, sink out, void *context) {
    uint8_t buffer[32 << 10];
    z_stream *zlib = &decoder->zlib;
    zlib->next_in = (Bytef *) *bytes;
    zlib->avail_in = (uInt) *size;
    int good = 1;
    do {
        zlib->next_out = buffer;
        zlib->avail_out = sizeof(buffer);
        int status = inflate(zlib, Z_NO_FLUSH);
        if (zlib->avail_out < sizeof(buffer))
            out(context, buffer, sizeof(buffer) - zlib->avail_out);
        if (status == Z_STREAM_END) {
            inflateEnd(zlib);
            decoder->is_open = 0;
            if (decoder->kind == GZIP)
                decoder->is_between = 1;
            else
                decoder->has_ended = 1;
        } else if (status != Z_OK && !(status == Z_BUF_ERROR && zlib->avail_in == 0)) {
            good = 0;
        }
    } while (good && decoder->is_open && (zlib->avail_in > 0 || zlib->avail_out == 0));
    *bytes = zlib->next_in;
    *size = zlib->avail_in;
    return good;
}

static int open_zlib(indium_decoder *decoder, int bits) {
    memset(&decoder->zlib, 0, sizeof(decoder->zlib));
    return decoder->is_open = inflateInit2(&decoder->zlib, bits) == Z_OK;
}

int indium_decoder_feed(indium_decoder *decoder, const uint8_t *bytes, size_t size, int end, sink out, void *context) {
    if (decoder->kind == BROTLI)
        // An empty body is no file either way.
        return size == 0 && end && !BrotliDecoderIsUsed(decoder->brotli) ? 1 : feed_brotli(decoder, bytes, size, end, out, context);
    while (size > 0 && !decoder->has_ended) {
        if (decoder->is_between) {
            // Another member, or the end: what else follows is left out, as browsers do.
            if (bytes[0] != 0x1f) {
                decoder->has_ended = 1;
                break;
            }
            decoder->is_between = 0;
        }
        if (!decoder->is_open) {
            if (decoder->kind == DEFLATE) {
                if (!decoder->has_first) {
                    decoder->first = *bytes++;
                    size--;
                    decoder->has_first = 1;
                    continue;
                }
                // zlib's wrapper (RFC 1950); some servers send the bare data instead.
                int is_wrapped = (decoder->first & 0x0f) == 8 && (decoder->first << 8 | bytes[0]) % 31 == 0;
                const uint8_t *first = &decoder->first;
                size_t one = 1;
                if (!open_zlib(decoder, is_wrapped ? 15 : -15) || !inflate_some(decoder, &first, &one, out, context))
                    return 0;
                continue;
            }
            if (!open_zlib(decoder, 15 + 16))
                return 0;
        }
        if (!inflate_some(decoder, &bytes, &size, out, context))
            return 0;
    }
    if (end && decoder->is_between)
        decoder->has_ended = 1;
    // The data stopped short of its end.
    return !(end && !decoder->has_ended && (decoder->is_open || decoder->has_first));
}
