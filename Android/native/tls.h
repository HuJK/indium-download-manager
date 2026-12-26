#pragma once
#include <stddef.h>
#include <stdint.h>

// TLS and content codings for the local proxy, out of what libcurl brings along (BoringSSL, Brotli) and the system's zlib.
// No sockets: bytes go in and out. One thread at a time for each object.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct indium_tls indium_tls;

/// A client that asks for `name` and speaks HTTP/1.1. It takes any certificate: look at `indium_tls_certificate` before sending.
indium_tls *_Nullable indium_tls_client(const char *_Nonnull name);
/// A server. `identify` is called with the host the client names (or "") and gives the certificate with `indium_tls_identity`.
indium_tls *_Nullable indium_tls_server(void (*_Nonnull identify)(void *_Nullable context, indium_tls *_Nonnull tls, const char *_Nonnull host), void *_Nullable context);
void indium_tls_free(indium_tls *_Nonnull tls);
/// A certificate and its private key (PKCS #8), as DER. 1: good.
int indium_tls_identity(indium_tls *_Nonnull tls, const uint8_t *_Nonnull certificate, size_t certificate_size, const uint8_t *_Nonnull key, size_t key_size);

/// What came from the other side.
void indium_tls_feed(indium_tls *_Nonnull tls, const void *_Nonnull bytes, size_t size);
/// What is to go there: how much was written to `bytes`; 0: nothing.
size_t indium_tls_pull(indium_tls *_Nonnull tls, void *_Nonnull bytes, size_t size);
/// 1: done, 0: it needs more from the other side, -1: failed.
int indium_tls_handshake(indium_tls *_Nonnull tls);
/// Plain bytes: how many; 0: it needs more, -1: the other side has ended it, -2: failed.
int indium_tls_read(indium_tls *_Nonnull tls, void *_Nonnull bytes, int size);
/// All of it: 1; 0: failed.
int indium_tls_write(indium_tls *_Nonnull tls, const void *_Nonnull bytes, size_t size);
/// Says that nothing more comes.
void indium_tls_end(indium_tls *_Nonnull tls);
/// The other side's certificates (DER), its own first. The size; 0: there is no such one.
size_t indium_tls_certificate(indium_tls *_Nonnull tls, size_t index, const uint8_t *_Nullable *_Nonnull bytes);

typedef struct indium_decoder indium_decoder;
/// `gzip`, `deflate` or `br`; NULL: another.
indium_decoder *_Nullable indium_decoder_new(const char *_Nonnull coding);
void indium_decoder_free(indium_decoder *_Nonnull decoder);
/// Decodes the next part. `end`: there is no more. 1: good, 0: this is not what the coding says.
int indium_decoder_feed(indium_decoder *_Nonnull decoder, const uint8_t *_Nullable bytes, size_t size, int end,
                        void (*_Nonnull out)(void *_Nullable context, const uint8_t *_Nonnull bytes, size_t size), void *_Nullable context);

#ifdef __cplusplus
}
#endif
