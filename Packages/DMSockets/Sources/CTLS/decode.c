#include "ctls.h"

#include <brotli/decode.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <zlib.h>

enum kind { GZIP, DEFLATE, BROTLI };

struct indium_decoder {
    enum kind kind;
    z_stream zlib;
    BrotliDecoderState *brotli;
    int is_open;  // zlib is set up
    int between;  // gzip: a member ended; another may follow
    int is_whole; // what came so far is
    int is_over;  // whatever else follows is left out, as browsers do
    unsigned char first; // deflate: the first byte, until the second says which kind it is
    int has_first;
};

indium_decoder *indium_decoder_new(const char *coding) {
    enum kind kind;
    if (strcasecmp(coding, "gzip") == 0 || strcasecmp(coding, "x-gzip") == 0)
        kind = GZIP;
    else if (strcasecmp(coding, "deflate") == 0)
        kind = DEFLATE;
    else if (strcasecmp(coding, "br") == 0)
        kind = BROTLI;
    else
        return NULL;
    indium_decoder *decoder = calloc(1, sizeof(indium_decoder));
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
    if (decoder == NULL)
        return;
    if (decoder->is_open)
        inflateEnd(&decoder->zlib);
    if (decoder->brotli != NULL)
        BrotliDecoderDestroyInstance(decoder->brotli);
    free(decoder);
}

int indium_decoder_whole(indium_decoder *decoder) { return decoder->is_whole; }

static int unbrotli(indium_decoder *decoder, const unsigned char *input, int count, int *used, unsigned char *output, int size) {
    size_t in = (size_t) count, out = (size_t) size;
    BrotliDecoderResult result = BrotliDecoderDecompressStream(decoder->brotli, &in, &input, &out, &output, NULL);
    *used = count - (int) in;
    if (result == BROTLI_DECODER_RESULT_ERROR)
        return -1;
    if (result == BROTLI_DECODER_RESULT_SUCCESS)
        decoder->is_whole = decoder->is_over = 1;
    return size - (int) out;
}

int indium_decode(indium_decoder *decoder, const unsigned char *input, int count, int *used, unsigned char *output, int size) {
    *used = 0;
    if (decoder->is_over) {
        *used = count;
        return 0;
    }
    if (decoder->kind == BROTLI)
        return unbrotli(decoder, input, count, used, output, size);
    if (count == 0 && !decoder->is_open)
        return 0;
    z_stream *zlib = &decoder->zlib;
    unsigned char header[2];
    int from_header = 0;
    if (!decoder->is_open) {
        int bits = 15 + 16;
        if (decoder->between && input[0] != 0x1f) {
            decoder->is_over = 1;
            *used = count;
            return 0;
        }
        if (decoder->kind == DEFLATE) {
            // A zlib wrapper (RFC 1950); some servers send bare deflate data instead. Two bytes tell.
            if (!decoder->has_first) {
                decoder->first = input[0];
                decoder->has_first = 1;
                *used = 1;
                return 0;
            }
            header[0] = decoder->first;
            header[1] = input[0];
            from_header = 1;
            bits = (header[0] & 0x0f) == 8 && ((header[0] << 8) | header[1]) % 31 == 0 ? 15 : -15;
        }
        memset(zlib, 0, sizeof(*zlib));
        if (inflateInit2(zlib, bits) != Z_OK)
            return -1;
        decoder->is_open = 1;
        decoder->between = 0;
        decoder->is_whole = 0;
    }
    zlib->next_out = output;
    zlib->avail_out = (uInt) size;
    int result = Z_OK;
    if (from_header) {
        zlib->next_in = header;
        zlib->avail_in = 2;
        result = inflate(zlib, Z_NO_FLUSH);
        *used = 1; // two bytes at the beginning always go in
        if (zlib->avail_in != 0 && result != Z_STREAM_END)
            return -1;
    }
    if (result == Z_OK || result == Z_BUF_ERROR) {
        int rest = count - *used;
        zlib->next_in = (unsigned char *) input + *used;
        zlib->avail_in = (uInt) rest;
        result = inflate(zlib, Z_NO_FLUSH);
        *used += rest - (int) zlib->avail_in;
    }
    int made = size - (int) zlib->avail_out;
    if (result == Z_STREAM_END) {
        inflateEnd(zlib);
        decoder->is_open = 0;
        decoder->is_whole = 1;
        if (decoder->kind == GZIP)
            decoder->between = 1;
        else
            decoder->is_over = 1;
        return made;
    }
    // Nothing to do without more input or more room.
    return result == Z_OK || result == Z_BUF_ERROR ? made : -1;
}
