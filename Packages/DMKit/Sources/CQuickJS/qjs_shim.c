#include "qjs_shim.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <realtimeapiset.h>
#pragma comment(lib, "mincore.lib")
#endif

typedef struct {
    _Atomic uint64_t deadline_ns;
    _Atomic bool interrupt_requested;
    qjs_host_dispatch_fn dispatch;
} qjs_rt_state;

static qjs_rt_state *state_of(JSRuntime *rt) {
    return (qjs_rt_state *)JS_GetRuntimeOpaque(rt);
}

uint64_t qjs_now_ns(void) {
#if defined(__APPLE__)
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#elif defined(_WIN32)
    // Stands still while the computer sleeps, as the others do.
    ULONGLONG now = 0;
    QueryUnbiasedInterruptTimePrecise(&now);
    return now * 100;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
#endif
}

static int interrupt_handler(JSContext *ctx, void *opaque) {
    (void)ctx;
    qjs_rt_state *st = (qjs_rt_state *)opaque;
    if (atomic_load_explicit(&st->interrupt_requested, memory_order_relaxed)) return 1;
    uint64_t deadline = atomic_load_explicit(&st->deadline_ns, memory_order_relaxed);
    return deadline != 0 && qjs_now_ns() > deadline;
}

static void rejection_tracker(JSContext *ctx, JSValueConst promise, JSValueConst reason,
                              bool is_handled, void *opaque) {
    qjs_rt_state *st = (qjs_rt_state *)opaque;
    void *owner = JS_GetContextOpaque(ctx);
    if (!st->dispatch || !owner) return;
    JSValueConst argv[2] = { promise, reason };
    int magic = is_handled ? QJS_MAGIC_REJECTION_HANDLED : QJS_MAGIC_REJECTION_UNHANDLED;
    JSValue ret = st->dispatch(ctx, owner, magic, 2, argv);
    JS_FreeValue(ctx, ret);
}

JSRuntime *qjs_runtime_new(size_t memory_limit, size_t max_stack_size, qjs_host_dispatch_fn dispatch) {
    qjs_rt_state *st = calloc(1, sizeof(qjs_rt_state));
    if (!st) return NULL;
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) {
        free(st);
        return NULL;
    }
    st->dispatch = dispatch;
    JS_SetRuntimeOpaque(rt, st);
    JS_SetMemoryLimit(rt, memory_limit);
    JS_UpdateStackTop(rt);
    JS_SetMaxStackSize(rt, max_stack_size);
    JS_SetInterruptHandler(rt, interrupt_handler, st);
    JS_SetHostPromiseRejectionTracker(rt, rejection_tracker, st);
    return rt;
}

void qjs_runtime_free(JSRuntime *rt) {
    qjs_rt_state *st = state_of(rt);
    JS_FreeRuntime(rt);
    free(st);
}

void qjs_set_deadline(JSRuntime *rt, uint64_t deadline_ns) {
    atomic_store_explicit(&state_of(rt)->deadline_ns, deadline_ns, memory_order_relaxed);
}

bool qjs_deadline_passed(JSRuntime *rt) {
    uint64_t deadline = atomic_load_explicit(&state_of(rt)->deadline_ns, memory_order_relaxed);
    return deadline != 0 && qjs_now_ns() > deadline;
}

void qjs_request_interrupt(JSRuntime *rt) {
    atomic_store(&state_of(rt)->interrupt_requested, true);
}

static JSValue host_trampoline(JSContext *ctx, JSValueConst this_val, int argc,
                               JSValueConst *argv, int magic) {
    (void)this_val;
    qjs_rt_state *st = state_of(JS_GetRuntime(ctx));
    void *owner = JS_GetContextOpaque(ctx);
    if (!st || !st->dispatch || !owner) return JS_ThrowInternalError(ctx, "host is gone");
    return st->dispatch(ctx, owner, magic, argc, argv);
}

JSValue qjs_new_host_function(JSContext *ctx, const char *name, int length, int magic) {
    return JS_NewCFunctionMagic(ctx, host_trampoline, name, length, JS_CFUNC_generic_magic, magic);
}

JSValue qjs_undefined(void) { return JS_UNDEFINED; }
JSValue qjs_null(void) { return JS_NULL; }
JSValue qjs_bool(bool value) { return value ? JS_TRUE : JS_FALSE; }
JSValue qjs_exception(void) { return JS_EXCEPTION; }

int qjs_tag(JSValueConst v) { return JS_VALUE_GET_TAG(v); }
bool qjs_is_exception(JSValueConst v) { return JS_IsException(v); }
bool qjs_is_undefined(JSValueConst v) { return JS_IsUndefined(v); }
bool qjs_is_null(JSValueConst v) { return JS_IsNull(v); }
bool qjs_is_string(JSValueConst v) { return JS_IsString(v); }
bool qjs_is_object(JSValueConst v) { return JS_IsObject(v); }

uintptr_t qjs_ptr(JSValueConst v) {
    return JS_VALUE_HAS_REF_COUNT(v) ? (uintptr_t)JS_VALUE_GET_PTR(v) : 0;
}

void qjs_free(JSContext *ctx, JSValue v) { JS_FreeValue(ctx, v); }
JSValue qjs_dup(JSContext *ctx, JSValueConst v) { return JS_DupValue(ctx, v); }

JSValue qjs_throw_type_error(JSContext *ctx, const char *message) {
    return JS_ThrowTypeError(ctx, "%s", message);
}

JSValue qjs_throw_internal_error(JSContext *ctx, const char *message) {
    return JS_ThrowInternalError(ctx, "%s", message);
}
