#ifndef INDIUM_CTLS_H
#define INDIUM_CTLS_H

#include <stddef.h>

// One end of a TLS connection as a state machine: what the other end sent goes in (`give`), what is to be sent to it comes out
// (`take`), and between them is what is said. It knows no socket and waits for nothing. Not for two threads at once.
typedef struct indium_tls indium_tls;

enum { INDIUM_TLS_MORE = 0, INDIUM_TLS_ENDED = -1, INDIUM_TLS_FAILED = -2 };

/// Why a server's certificate is not trusted.
enum { INDIUM_TLS_TRUSTED = 0, INDIUM_TLS_UNTRUSTED, INDIUM_TLS_EXPIRED, INDIUM_TLS_NOT_YET, INDIUM_TLS_WRONG_HOST, INDIUM_TLS_REVOKED };

/// Towards a server. Its certificate is looked at, but whoever uses this decides: ask `problem` before anything is said.
/// `authorities`: the certificates to trust (PEM); NULL: the system's.
indium_tls *_Nullable indium_tls_client(const char *_Nonnull host, const char *_Nullable authorities);

/// Writes the certificate (DER) for a host the client names ("" for none) and returns its length; 0: there is none.
typedef int (*indium_tls_leaf)(void *_Nullable context, const char *_Nonnull host, unsigned char *_Nonnull der, int size);
/// Towards a client, with certificates that all have this private key (DER).
indium_tls *_Nullable indium_tls_server(const unsigned char *_Nonnull key, long length, indium_tls_leaf _Nonnull leaf, void *_Nullable context);

void indium_tls_free(indium_tls *_Nullable tls);

/// 0: no memory.
int indium_tls_give(indium_tls *_Nonnull tls, const void *_Nonnull bytes, int count);
/// How many bytes there were for the other end.
int indium_tls_take(indium_tls *_Nonnull tls, void *_Nonnull bytes, int size);

/// 1: it stands.
int indium_tls_handshake(indium_tls *_Nonnull tls);
/// How many bytes were read, MORE, ENDED (the other end said so) or FAILED.
int indium_tls_read(indium_tls *_Nonnull tls, void *_Nonnull bytes, int size);
/// 1: all of it is written.
int indium_tls_write(indium_tls *_Nonnull tls, const void *_Nonnull bytes, int count);
/// Says that nothing more comes.
void indium_tls_end(indium_tls *_Nonnull tls);

/// A certificate the server sent (DER), its own first: the length; 0: there is no such one, or it does not fit.
int indium_tls_certificate(indium_tls *_Nonnull tls, int index, unsigned char *_Nonnull der, int size);
int indium_tls_problem(indium_tls *_Nonnull tls);

/// The public key of a certificate (DER) on P-256, uncompressed (65 bytes); 0: it is another kind.
int indium_certificate_key(const unsigned char *_Nonnull der, long length, unsigned char *_Nonnull key);
/// What a certificate says of itself. `until`: seconds since 1970; `name`: of its subject. 0: it is none.
int indium_certificate_facts(const unsigned char *_Nonnull der, long length, char *_Nonnull name, int size, long long *_Nonnull until, int *_Nonnull self_signed);

// Content codings.
typedef struct indium_decoder indium_decoder;
/// NULL: it cannot undo this one.
indium_decoder *_Nullable indium_decoder_new(const char *_Nonnull coding);
void indium_decoder_free(indium_decoder *_Nullable decoder);
/// Takes some of the input and gives some output. `used`: how much of the input it took.
/// Returns the size of the output, or -1: it is corrupt. All is done when neither moves any more.
int indium_decode(indium_decoder *_Nonnull decoder, const unsigned char *_Nullable input, int count, int *_Nonnull used, unsigned char *_Nonnull output, int size);
/// Whether what came was whole. An empty body is not.
int indium_decoder_whole(indium_decoder *_Nonnull decoder);

#endif
