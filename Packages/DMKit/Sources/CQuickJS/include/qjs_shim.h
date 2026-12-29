#pragma once
// Small C layer over quickjs-ng for what Swift cannot import directly:
// value macros, variadic throw helpers, the interrupt deadline and the host-function trampoline.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "quickjs.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Magic values passed to the dispatcher for promise rejection tracking (host functions use >= 0).
#define QJS_MAGIC_REJECTION_UNHANDLED (-1)
#define QJS_MAGIC_REJECTION_HANDLED (-2)

/// Receives every host function call. `owner` is the context opaque pointer (the Swift engine),
/// `magic` identifies the host function. For the rejection magics, argv is [promise, reason].
typedef JSValue (*qjs_host_dispatch_fn)(JSContext *ctx, void *owner, int magic,
                                        int argc, JSValueConst *argv);

/// Creates a runtime with a memory limit, a max stack size (relative to the calling thread's
/// current stack position), an interrupt handler driven by qjs_set_deadline/qjs_request_interrupt,
/// and the dispatcher used by host functions and the promise rejection tracker.
JSRuntime *qjs_runtime_new(size_t memory_limit, size_t max_stack_size, qjs_host_dispatch_fn dispatch);
/// Frees the runtime and the shim state attached to it.
void qjs_runtime_free(JSRuntime *rt);

/// Whether the runtime came to its memory limit since `qjs_forget_refusal`. What it throws then may be null, for want of memory.
bool qjs_was_refused_memory(JSRuntime *rt);
void qjs_forget_refusal(JSRuntime *rt);

/// Monotonic clock in nanoseconds, the clock deadlines are measured in.
uint64_t qjs_now_ns(void);
/// Running JS is interrupted once qjs_now_ns() passes this value. 0 disables the deadline.
void qjs_set_deadline(JSRuntime *rt, uint64_t deadline_ns);
/// The same for one step (what runs until the next `await`) that takes longer than this. 0: as long as it likes.
void qjs_set_step_limit(JSRuntime *rt, uint64_t ns);
void qjs_begin_step(JSRuntime *rt);
/// Whether the step was more than a moment, and whether it was interrupted for its limit.
bool qjs_step_was_long(JSRuntime *rt);
bool qjs_step_was_stopped(JSRuntime *rt);
/// Thread-safe and sticky: every later interrupt check fails.
void qjs_request_interrupt(JSRuntime *rt);

/// A JS function that calls the runtime's dispatcher with `magic`.
JSValue qjs_new_host_function(JSContext *ctx, const char *name, int length, int magic);

JSValue qjs_undefined(void);
JSValue qjs_null(void);
JSValue qjs_bool(bool value);
JSValue qjs_exception(void);

int qjs_tag(JSValueConst v);
bool qjs_is_exception(JSValueConst v);
bool qjs_is_undefined(JSValueConst v);
bool qjs_is_null(JSValueConst v);
bool qjs_is_string(JSValueConst v);
bool qjs_is_object(JSValueConst v);
/// Identity of a heap value (objects, strings); 0 for immediates.
uintptr_t qjs_ptr(JSValueConst v);

void qjs_free(JSContext *ctx, JSValue v);
JSValue qjs_dup(JSContext *ctx, JSValueConst v);

JSValue qjs_throw_type_error(JSContext *ctx, const char *message);
JSValue qjs_throw_internal_error(JSContext *ctx, const char *message);

#ifdef __cplusplus
}
#endif
