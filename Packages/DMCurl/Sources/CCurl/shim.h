#ifndef DM_CURL_SHIM_H
#define DM_CURL_SHIM_H

#include <curl/curl.h>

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

static inline CURLMcode dm_curl_multi_setopt_long(CURLM *multi, CURLMoption option, long value) {
    return curl_multi_setopt(multi, option, value);
}

#endif
