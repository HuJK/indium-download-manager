#include "ctls.h"

#ifdef _WIN32
// (Before OpenSSL's: both have an X509_NAME.)
#include <winsock2.h>
#include <windows.h>
#include <wincrypt.h>
#define timegm _mkgmtime
#endif
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>
#ifdef OPENSSL_IS_BORINGSSL // Android's, which is in our libcurl
#include <openssl/ec.h>
#include <openssl/ec_key.h>
#endif

struct indium_tls {
    SSL *ssl;
    BIO *in, *out;
    indium_tls_leaf leaf;
    void *context;
    char *host; // Windows is to say what is trusted for it
};

static const unsigned char http1[] = "\x08http/1.1";

/// The other end's own certificate, as long as the connection is there.
static X509 *peer(const indium_tls *tls) {
#ifdef OPENSSL_IS_BORINGSSL
    X509 *leaf = SSL_get_peer_certificate(tls->ssl);
    X509_free(leaf); // the session has it, too
    return leaf;
#else
    return SSL_get0_peer_certificate(tls->ssl);
#endif
}

// Reading the system's certificates takes a while: one context for all connections with the same.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static SSL_CTX *clients;
static char *clients_authorities;

#ifndef _WIN32
// Distributions keep them in different places, and an OpenSSL that comes with the app knows none of them.
static const char *const bundles[] = {
    "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem",
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/cert.pem",
};
#endif

static SSL_CTX *client_context(const char *authorities) {
    pthread_mutex_lock(&lock);
    int same = clients != NULL && (authorities == clients_authorities || (authorities != NULL && clients_authorities != NULL && strcmp(authorities, clients_authorities) == 0));
    if (!same) {
        SSL_CTX *context = SSL_CTX_new(TLS_client_method());
        if (context != NULL) {
            SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION);
            // It is checked all the same, and the connection goes on: `indium_tls_problem` has what was found.
            SSL_CTX_set_verify(context, SSL_VERIFY_NONE, NULL);
            SSL_CTX_set_alpn_protos(context, http1, sizeof(http1) - 1);
#ifdef OPENSSL_IS_BORINGSSL
            SSL_CTX_set_grease_enabled(context, 1);
#endif
            if (authorities != NULL)
                SSL_CTX_load_verify_locations(context, authorities, NULL);
#ifndef _WIN32
            else {
                SSL_CTX_set_default_verify_paths(context);
                for (size_t i = 0; getenv("SSL_CERT_FILE") == NULL && i < sizeof(bundles) / sizeof(bundles[0]); i++)
                    if (access(bundles[i], R_OK) == 0 && SSL_CTX_load_verify_locations(context, bundles[i], NULL) == 1)
                        break;
            }
#endif
            ERR_clear_error();
            SSL_CTX_free(clients);
            free(clients_authorities);
            clients = context;
            clients_authorities = authorities != NULL ? strdup(authorities) : NULL;
        }
    }
    SSL_CTX *context = clients;
    if (context != NULL)
        SSL_CTX_up_ref(context);
    pthread_mutex_unlock(&lock);
    return context;
}

static indium_tls *make(SSL_CTX *context) {
    indium_tls *tls = context != NULL ? calloc(1, sizeof(indium_tls)) : NULL;
    if (tls != NULL) {
        tls->ssl = SSL_new(context);
        tls->in = BIO_new(BIO_s_mem());
        tls->out = BIO_new(BIO_s_mem());
        if (tls->ssl != NULL && tls->in != NULL && tls->out != NULL) {
            BIO_set_mem_eof_return(tls->in, -1);
            BIO_set_mem_eof_return(tls->out, -1);
            SSL_set_bio(tls->ssl, tls->in, tls->out);
        } else {
            BIO_free(tls->in);
            BIO_free(tls->out);
            SSL_free(tls->ssl);
            free(tls);
            tls = NULL;
        }
    }
    SSL_CTX_free(context);
    return tls;
}

indium_tls *indium_tls_client(const char *host, const char *authorities) {
    indium_tls *tls = make(client_context(authorities));
    if (tls == NULL)
        return NULL;
    // An address has no name to send, and is another kind of entry in a certificate.
    // (Which one it is has to be known before: BoringSSL trusts nobody any more after a wrong try, and wants the length.)
    X509_VERIFY_PARAM *check = SSL_get0_param(tls->ssl);
    ASN1_OCTET_STRING *address = a2i_IPADDRESS(host);
    int named;
    if (address != NULL)
        named = X509_VERIFY_PARAM_set1_ip_asc(check, host) == 1;
    else {
        X509_VERIFY_PARAM_set_hostflags(check, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
        named = X509_VERIFY_PARAM_set1_host(check, host, strlen(host)) == 1 && SSL_set_tlsext_host_name(tls->ssl, host) == 1;
    }
    ASN1_OCTET_STRING_free(address);
    if (!named) {
        indium_tls_free(tls);
        return NULL;
    }
#ifdef _WIN32
    if (authorities == NULL && (tls->host = strdup(host)) == NULL) {
        indium_tls_free(tls);
        return NULL;
    }
#endif
    SSL_set_connect_state(tls->ssl);
    ERR_clear_error();
    return tls;
}

static int choose_leaf(SSL *ssl, void *unused) {
    (void) unused;
    indium_tls *tls = SSL_get_app_data(ssl);
    const char *host = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
    unsigned char der[4096];
    int length = tls->leaf(tls->context, host != NULL ? host : "", der, sizeof(der));
    return length > 0 && SSL_use_certificate_ASN1(ssl, der, length) == 1;
}

static int choose_protocol(SSL *ssl, const unsigned char **out, unsigned char *length, const unsigned char *in, unsigned int count, void *unused) {
    (void) ssl, (void) unused;
    if (SSL_select_next_proto((unsigned char **) out, length, http1, sizeof(http1) - 1, in, count) != OPENSSL_NPN_NEGOTIATED)
        return SSL_TLSEXT_ERR_NOACK;
    return SSL_TLSEXT_ERR_OK;
}

indium_tls *indium_tls_server(const unsigned char *key, long length, indium_tls_leaf leaf, void *context) {
    SSL_CTX *server = SSL_CTX_new(TLS_server_method());
    if (server == NULL)
        return NULL;
    SSL_CTX_set_min_proto_version(server, TLS1_2_VERSION);
    SSL_CTX_set_alpn_select_cb(server, choose_protocol, NULL);
    SSL_CTX_set_cert_cb(server, choose_leaf, NULL);
    const unsigned char *at = key;
    EVP_PKEY *private = d2i_AutoPrivateKey(NULL, &at, length);
    int has_key = private != NULL && SSL_CTX_use_PrivateKey(server, private) == 1;
    EVP_PKEY_free(private);
    if (!has_key) {
        SSL_CTX_free(server);
        return NULL;
    }
    indium_tls *tls = make(server);
    if (tls == NULL)
        return NULL;
    tls->leaf = leaf;
    tls->context = context;
    SSL_set_app_data(tls->ssl, tls);
    SSL_set_accept_state(tls->ssl);
    ERR_clear_error();
    return tls;
}

void indium_tls_free(indium_tls *tls) {
    if (tls == NULL)
        return;
    SSL_free(tls->ssl); // and both ends' bytes
    free(tls->host);
    free(tls);
}

int indium_tls_give(indium_tls *tls, const void *bytes, int count) { return count == 0 || BIO_write(tls->in, bytes, count) == count; }

int indium_tls_take(indium_tls *tls, void *bytes, int size) {
    int count = BIO_read(tls->out, bytes, size);
    return count > 0 ? count : 0;
}

static int outcome(indium_tls *tls, int result) {
    int error = SSL_get_error(tls->ssl, result);
    ERR_clear_error();
    switch (error) {
    case SSL_ERROR_WANT_READ:
    case SSL_ERROR_WANT_WRITE: return INDIUM_TLS_MORE;
    case SSL_ERROR_ZERO_RETURN: return INDIUM_TLS_ENDED;
    default: return INDIUM_TLS_FAILED;
    }
}

int indium_tls_handshake(indium_tls *tls) {
    ERR_clear_error();
    int result = SSL_do_handshake(tls->ssl);
    return result == 1 ? 1 : outcome(tls, result);
}

int indium_tls_read(indium_tls *tls, void *bytes, int size) {
    ERR_clear_error();
    int count = SSL_read(tls->ssl, bytes, size);
    return count > 0 ? count : outcome(tls, count);
}

int indium_tls_write(indium_tls *tls, const void *bytes, int count) {
    ERR_clear_error();
    // What goes out is kept in memory, which takes all of it.
    return count == 0 || SSL_write(tls->ssl, bytes, count) == count;
}

void indium_tls_end(indium_tls *tls) {
    ERR_clear_error();
    SSL_shutdown(tls->ssl);
    ERR_clear_error();
}

int indium_tls_certificate(indium_tls *tls, int index, unsigned char *der, int size) {
    STACK_OF(X509) *sent = SSL_get_peer_cert_chain(tls->ssl);
    X509 *one = index == 0 ? peer(tls) : sent != NULL && index < (int) sk_X509_num(sent) ? sk_X509_value(sent, index) : NULL;
    int length = one != NULL ? i2d_X509(one, NULL) : 0;
    if (length <= 0 || length > size)
        return 0;
    return i2d_X509(one, &der);
}

#ifdef _WIN32
// Windows knows more than the certificates in its store: it gets a root when it is first needed.
static int ask_windows(indium_tls *tls) {
    X509 *leaf = peer(tls);
    int problem = INDIUM_TLS_UNTRUSTED;
    HCERTSTORE others = CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, NULL);
    PCCERT_CONTEXT given = NULL;
    STACK_OF(X509) *sent = SSL_get_peer_cert_chain(tls->ssl);
    for (int i = -1; others != NULL && i < sk_X509_num(sent); i++) {
        unsigned char *der = NULL;
        int length = i2d_X509(i < 0 ? leaf : sk_X509_value(sent, i), &der);
        if (length > 0)
            CertAddEncodedCertificateToStore(others, X509_ASN_ENCODING, der, (DWORD) length, CERT_STORE_ADD_USE_EXISTING, i < 0 ? &given : NULL);
        OPENSSL_free(der);
    }
    char *for_servers = (char *) szOID_PKIX_KP_SERVER_AUTH;
    CERT_CHAIN_PARA wanted = {.cbSize = sizeof(wanted), .RequestedUsage = {USAGE_MATCH_TYPE_OR, {1, &for_servers}}};
    PCCERT_CHAIN_CONTEXT chain = NULL;
    if (given != NULL && CertGetCertificateChain(NULL, given, NULL, others, &wanted, 0, NULL, &chain)) {
        // The name is OpenSSL's part, as everywhere.
        SSL_EXTRA_CERT_CHAIN_POLICY_PARA server = {.cbSize = sizeof(server), .dwAuthType = AUTHTYPE_SERVER, .fdwChecks = 0x1000 /* SECURITY_FLAG_IGNORE_CERT_CN_INVALID */};
        CERT_CHAIN_POLICY_PARA policy = {.cbSize = sizeof(policy), .pvExtraPolicyPara = &server};
        CERT_CHAIN_POLICY_STATUS status = {.cbSize = sizeof(status)};
        if (CertVerifyCertificateChainPolicy(CERT_CHAIN_POLICY_SSL, chain, &policy, &status))
            switch (status.dwError) {
            case 0: problem = X509_check_ip_asc(leaf, tls->host, 0) == 1 || X509_check_host(leaf, tls->host, 0, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS, NULL) == 1 ? INDIUM_TLS_TRUSTED : INDIUM_TLS_WRONG_HOST; break;
            case (DWORD) CERT_E_EXPIRED: problem = CertVerifyTimeValidity(NULL, given->pCertInfo) < 0 ? INDIUM_TLS_NOT_YET : INDIUM_TLS_EXPIRED; break;
            case (DWORD) CERT_E_REVOKED: case (DWORD) CRYPT_E_REVOKED: problem = INDIUM_TLS_REVOKED; break;
            }
        CertFreeCertificateChain(chain);
    }
    CertFreeCertificateContext(given);
    if (others != NULL)
        CertCloseStore(others, 0);
    ERR_clear_error();
    return problem;
}
#endif

int indium_tls_problem(indium_tls *tls) {
    // Without a certificate the result is "good", too.
    if (peer(tls) == NULL)
        return INDIUM_TLS_UNTRUSTED;
#ifdef _WIN32
    if (tls->host != NULL)
        return ask_windows(tls);
#endif
    switch (SSL_get_verify_result(tls->ssl)) {
    case X509_V_OK: return INDIUM_TLS_TRUSTED;
    case X509_V_ERR_CERT_HAS_EXPIRED: return INDIUM_TLS_EXPIRED;
    case X509_V_ERR_CERT_NOT_YET_VALID: return INDIUM_TLS_NOT_YET;
    case X509_V_ERR_HOSTNAME_MISMATCH:
    case X509_V_ERR_IP_ADDRESS_MISMATCH: return INDIUM_TLS_WRONG_HOST;
    case X509_V_ERR_CERT_REVOKED: return INDIUM_TLS_REVOKED;
    default: return INDIUM_TLS_UNTRUSTED;
    }
}

int indium_certificate_key(const unsigned char *der, long length, unsigned char *key) {
    X509 *leaf = d2i_X509(NULL, &der, length);
    EVP_PKEY *public = leaf != NULL ? X509_get0_pubkey(leaf) : NULL;
#ifdef OPENSSL_IS_BORINGSSL
    const EC_KEY *point = public != NULL ? EVP_PKEY_get0_EC_KEY(public) : NULL;
    int is_there = point != NULL && EC_POINT_point2oct(EC_KEY_get0_group(point), EC_KEY_get0_public_key(point), POINT_CONVERSION_UNCOMPRESSED, key, 65, NULL) == 65;
#else
    size_t count = 0;
    int is_there = public != NULL && EVP_PKEY_get_base_id(public) == EVP_PKEY_EC
        && EVP_PKEY_get_octet_string_param(public, "encoded-pub-key", NULL, 0, &count) == 1 && count == 65
        && EVP_PKEY_get_octet_string_param(public, "encoded-pub-key", key, 65, &count) == 1 && key[0] == 4;
#endif
    X509_free(leaf);
    ERR_clear_error();
    return is_there;
}

int indium_certificate_facts(const unsigned char *der, long length, char *name, int size, long long *until, int *self_signed) {
    X509 *leaf = d2i_X509(NULL, &der, length);
    if (leaf == NULL) {
        ERR_clear_error();
        return 0;
    }
    name[0] = 0;
    X509_NAME *subject = X509_get_subject_name(leaf);
    static const int kinds[] = {NID_commonName, NID_organizationalUnitName, NID_organizationName};
    for (size_t i = 0; name[0] == 0 && i < sizeof(kinds) / sizeof(kinds[0]); i++) {
        int at = X509_NAME_get_index_by_NID(subject, kinds[i], -1);
        unsigned char *text = NULL;
        if (at >= 0 && ASN1_STRING_to_UTF8(&text, X509_NAME_ENTRY_get_data(X509_NAME_get_entry(subject, at))) > 0)
            snprintf(name, (size_t) size, "%s", (const char *) text);
        OPENSSL_free(text);
    }
#ifdef OPENSSL_IS_BORINGSSL
    int64_t when = 0;
    *until = ASN1_TIME_to_posix(X509_get0_notAfter(leaf), &when) == 1 ? when : 0;
#else
    struct tm when;
    memset(&when, 0, sizeof(when));
    *until = ASN1_TIME_to_tm(X509_get0_notAfter(leaf), &when) == 1 ? (long long) timegm(&when) : 0;
#endif
    *self_signed = X509_NAME_cmp(subject, X509_get_issuer_name(leaf)) == 0;
    X509_free(leaf);
    ERR_clear_error();
    return 1;
}
