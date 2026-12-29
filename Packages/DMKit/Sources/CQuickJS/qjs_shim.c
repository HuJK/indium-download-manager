#include "qjs_shim.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>
#if defined(__APPLE__)
#include <malloc/malloc.h>
#else
#include <malloc.h>
#endif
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
    // What the runtime has of the system's memory, and may have.
    size_t used, limit;
    bool was_refused;
    // A step's time runs from the first time the engine asks in it whether to go on: beginning one costs next to nothing.
    uint64_t step_limit_ns, step_began_ns;
    bool step_has_time, step_was_stopped;
} qjs_rt_state;

static qjs_rt_state *state_of(JSRuntime *rt) {
    return (qjs_rt_state *)JS_GetRuntimeOpaque(rt);
}

// The limit is kept here and not by JS_SetMemoryLimit, for the host to know when the runtime came to it: with nothing left the
// engine cannot even make the error that says so, and throws null.

static size_t size_of(const void *ptr) {
    if (!ptr) return 0;
#if defined(__APPLE__)
    return malloc_size(ptr);
#elif defined(_WIN32)
    return _msize((void *)ptr);
#else
    return malloc_usable_size((void *)ptr);
#endif
}

static bool may_have(qjs_rt_state *st, size_t more) {
    if (st->limit == 0 || (st->used < st->limit && more < st->limit - st->used)) return true;
    st->was_refused = true;
    return false;
}

static void *counted(qjs_rt_state *st, void *ptr) {
    if (ptr) st->used += size_of(ptr);
    else st->was_refused = true;
    return ptr;
}

static void *rt_malloc(void *opaque, size_t size) { return may_have(opaque, size) ? counted(opaque, malloc(size)) : NULL; }

static void *rt_calloc(void *opaque, size_t count, size_t size) {
    if (size != 0 && count > SIZE_MAX / size) return NULL;
    return may_have(opaque, count * size) ? counted(opaque, calloc(count, size)) : NULL;
}

static void rt_free(void *opaque, void *ptr) {
    ((qjs_rt_state *)opaque)->used -= size_of(ptr);
    free(ptr);
}

static void *rt_realloc(void *opaque, void *ptr, size_t size) {
    qjs_rt_state *st = opaque;
    size_t old = size_of(ptr);
    if (size > old && !may_have(st, size - old)) return NULL;
    void *moved = realloc(ptr, size);
    if (!moved) {
        st->was_refused = true;
        return NULL;
    }
    st->used = st->used - old + size_of(moved);
    return moved;
}

static const JSMallocFunctions memory = { rt_calloc, rt_malloc, rt_free, rt_realloc, size_of };

bool qjs_was_refused_memory(JSRuntime *rt) { return state_of(rt)->was_refused; }
void qjs_forget_refusal(JSRuntime *rt) { state_of(rt)->was_refused = false; }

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
    uint64_t const deadline = atomic_load_explicit(&st->deadline_ns, memory_order_relaxed), now = qjs_now_ns();
    if (deadline != 0 && now > deadline) return 1;
    if (!st->step_has_time) {
        st->step_has_time = true;
        st->step_began_ns = now;
    } else if (st->step_limit_ns != 0 && now - st->step_began_ns > st->step_limit_ns) {
        st->step_was_stopped = true;
        return 1;
    }
    return 0;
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
    st->limit = memory_limit;
    JSRuntime *rt = JS_NewRuntime2(&memory, st);
    if (!rt) {
        free(st);
        return NULL;
    }
    st->dispatch = dispatch;
    JS_SetRuntimeOpaque(rt, st);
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

void qjs_set_step_limit(JSRuntime *rt, uint64_t ns) { state_of(rt)->step_limit_ns = ns; }

void qjs_begin_step(JSRuntime *rt) {
    qjs_rt_state *st = state_of(rt);
    st->step_has_time = st->step_was_stopped = false;
}

bool qjs_step_was_long(JSRuntime *rt) { return state_of(rt)->step_has_time; }
bool qjs_step_was_stopped(JSRuntime *rt) { return state_of(rt)->step_was_stopped; }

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
