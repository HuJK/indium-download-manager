#ifndef DM_CURL_SHIM_H
#define DM_CURL_SHIM_H

// Apple: Vendor/IndiumCurl.xcframework (scripts/build-curl.sh), libcurl as changed by curl-impersonate. Windows: the same
// (Windows/scripts/build-curl.sh). Linux and Android: the same, with names of its own (LinuxApp/scripts/build-curl.sh, Android/scripts/build-curl.sh), or without it the
// system's libcurl, which can do everything but take on a browser's fingerprint.
#if defined(__APPLE__)
#include <IndiumCurl/curl.h>
#define DM_CURL_IMPERSONATE 1
#elif defined(_WIN32)
#include <indiumcurl/curl.h>
#define DM_CURL_IMPERSONATE 1
#elif __has_include(<indiumcurl/names.h>)
#include <indiumcurl/names.h>
#define DM_CURL_IMPERSONATE 1
#else
#include <curl/curl.h>
#endif

// Swift cannot call C variadic functions, so each curl_easy_setopt / getinfo argument type gets a
// fixed-signature wrapper.

static inline CURLcode dm_curl_global_init(void) { return curl_global_init(CURL_GLOBAL_DEFAULT); }

static inline CURLcode dm_curl_setopt_long(CURL *handle, CURLoption option, long value) {
    return curl_easy_setopt(handle, option, value);
}

static inline CURLcode dm_curl_setopt_ptr(CURL *handle, CURLoption option, const void *value) {
    return curl_easy_setopt(handle, option, value);
}

static inline CURLcode dm_curl_setopt_off(CURL *handle, CURLoption option, curl_off_t value) {
    return curl_easy_setopt(handle, option, value);
}

static inline CURLcode dm_curl_setopt_write_function(CURL *handle, curl_write_callback callback) {
    return curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, callback);
}

static inline CURLcode dm_curl_setopt_header_function(CURL *handle, curl_write_callback callback) {
    return curl_easy_setopt(handle, CURLOPT_HEADERFUNCTION, callback);
}

typedef int (*dm_curl_prereq_callback)(void *context, char *primary_ip, char *local_ip, int primary_port, int local_port);

/// Called once the connection is up, right before the request goes out (libcurl 7.80+).
/// Returns 0 when this libcurl is too old to support it.
static inline int dm_curl_setopt_prereq(CURL *handle, dm_curl_prereq_callback callback, void *context) {
#if LIBCURL_VERSION_NUM >= 0x075000
    curl_easy_setopt(handle, CURLOPT_PREREQDATA, context);
    return curl_easy_setopt(handle, CURLOPT_PREREQFUNCTION, callback) == CURLE_OK;
#else
    (void)handle; (void)callback; (void)context;
    return 0;
#endif
}

/// Called before each connection, with the address it is for; makes the socket, or returns CURL_SOCKET_BAD to refuse.
static inline CURLcode dm_curl_setopt_opensocket(CURL *handle, curl_opensocket_callback callback, void *context) {
    curl_easy_setopt(handle, CURLOPT_OPENSOCKETDATA, context);
    return curl_easy_setopt(handle, CURLOPT_OPENSOCKETFUNCTION, callback);
}

/// Takes on a browser's TLS and HTTP/2 habits and its usual headers. Before the other options: it sets many.
static inline CURLcode dm_curl_impersonate(CURL *handle, const char *browser) {
#ifdef DM_CURL_IMPERSONATE
    return curl_easy_impersonate(handle, browser, 1);
#else
    (void)handle; (void)browser;
    return CURLE_NOT_BUILT_IN;
#endif
}

/// The system decides which certificates are good (Apple: SecTrust, with the ones the user installed; Windows: its store).
static inline CURLcode dm_curl_use_system_trust(CURL *handle) {
#if LIBCURL_VERSION_NUM >= 0x074700
    return curl_easy_setopt(handle, CURLOPT_SSL_OPTIONS, (long)CURLSSLOPT_NATIVE_CA);
#else
    (void)handle;
    return CURLE_NOT_BUILT_IN;
#endif
}

static inline CURLMcode dm_curl_multi_setopt_long(CURLM *multi, CURLMoption option, long value) {
    return curl_multi_setopt(multi, option, value);
}

#endif
