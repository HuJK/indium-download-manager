import CQuickJS
import DMCore
import Foundation

/// One QuickJS runtime + context and its bridge to Swift.
/// Confined to its executor's thread: every method must be called from there.
///
/// Bridge: three native functions, `__host_call(op, json)` (sync, returns an envelope string),
/// `__host_async_start(op, json)` (returns an id; the prelude turns it into a Promise that Swift
/// settles later through the prelude's `settle(id, envelope)`), and `__host_bytes(op, json, Uint8Array)` (sync, for many bytes:
/// returns an ArrayBuffer, or an envelope with the error).
final class JSEngine: @unchecked Sendable {
    private enum Magic: Int32 {
        case call = 0
        case asyncStart = 1
        case bytes = 2
    }

    private struct Evaluation {
        /// Nil while the user is waited for (`hold`); `left` is what remains then.
        var deadline: UInt64?
        var left: UInt64 = 0
        var timerID: Int?
        let completion: (Result<JSHostValue, JSRuntimeError>) -> Void
    }

    let executor: JSExecutor
    let logger: PluginLogger
    var syncOps: [String: JSSyncOp] = [:]
    var asyncOps: [String: JSAsyncOp] = [:]
    /// The bytes are the script's own, and only there during the call.
    var bytesOps: [String: (JSHostValue, Data) throws -> Data] = [:]
    private(set) var isClosed = false

    private let rt: OpaquePointer
    private let ctx: OpaquePointer
    /// Upper bound for one entry into JS when no evaluation with its own deadline is running.
    private let sliceLimit: TimeInterval
    private var settleFn = qjs_undefined()
    private var trackFn = qjs_undefined()
    /// Pending async ops; the value is the op's cancel handler.
    private var pendingAsync: [Int32: (() -> Void)?] = [:]
    private var nextAsyncID: Int32 = 0
    private var evaluations: [Int32: Evaluation] = [:] { didSet { if !isClosed { qjs_set_deadline(rt, evaluations.values.lazy.compactMap(\.deadline).min() ?? 0) } } }
    private var nextEvaluationID: Int32 = 0
    /// How many ops wait for the user.
    private var holds = 0
    private var unhandledRejections: [(promise: UInt, message: String)] = []

    init(memoryLimit: Int, maxStackSize: Int, sliceLimit: TimeInterval,
         executor: JSExecutor, logger: PluginLogger) throws {
        guard let rt = qjs_runtime_new(memoryLimit, maxStackSize, jsEngineDispatch) else {
            throw JSRuntimeError.setupFailed("could not create a QuickJS runtime")
        }
        guard let ctx = JS_NewContext(rt) else {
            qjs_runtime_free(rt)
            throw JSRuntimeError.setupFailed("could not create a QuickJS context")
        }
        self.rt = rt
        self.ctx = ctx
        self.sliceLimit = sliceLimit
        self.executor = executor
        self.logger = logger
        qjs_set_step_limit(rt, UInt64(max(0, min(sliceLimit, 1e9)) * 1e9))
        JS_SetContextOpaque(ctx, Unmanaged.passUnretained(self).toOpaque())
        installNatives()
        syncOps["__done"] = { [unowned self] args in
            self.evaluationDone(args)
            return .null
        }
        syncOps["__cancel"] = { [unowned self] args in
            if let id = args["id"]?.intValue,
               let cancel = self.pendingAsync.removeValue(forKey: Int32(truncatingIfNeeded: id)) {
                cancel?()
            }
            return .null
        }
    }

    /// For qjs_request_interrupt from other threads. Only valid until close() runs.
    var runtimePointer: OpaquePointer { rt }

    // MARK: - Loading and evaluating

    /// Runs the prelude. Its completion value must be `{ settle, track }`.
    func loadPrelude(_ source: String, filename: String) throws {
        var failure: Error?
        enterJS {
            let value = evalRaw(source, filename: filename)
            defer { qjs_free(ctx, value) }
            if qjs_is_exception(value) {
                failure = JSRuntimeError.setupFailed(takeException().description)
                return
            }
            settleFn = JS_GetPropertyStr(ctx, value, "settle")
            trackFn = JS_GetPropertyStr(ctx, value, "track")
            if !JS_IsFunction(ctx, settleFn) || !JS_IsFunction(ctx, trackFn) {
                failure = JSRuntimeError.setupFailed("prelude did not return { settle, track }")
            }
        }
        if let failure { throw failure }
    }

    /// Evaluates a global script. If its completion value is a promise, waits for it.
    /// The result is the JSON form of the value (undefined becomes null).
    func evaluate(_ source: String, filename: String, timeout: TimeInterval,
                  completion: @escaping (Result<JSHostValue, JSRuntimeError>) -> Void) {
        guard !isClosed else { return completion(.failure(.closed)) }
        nextEvaluationID &+= 1
        let id = nextEvaluationID
        let now = qjs_now_ns(), deadline = JSExecutor.deadline(after: timeout)
        evaluations[id] = Evaluation(left: deadline > now ? deadline - now : 0, completion: completion)
        if holds == 0 { run(id) }
        enterJS {
            let value = evalRaw(source, filename: filename)
            if qjs_is_exception(value) {
                finishEvaluation(id, .failure(takeRuntimeError()))
                return
            }
            let result = call(trackFn, [value, JS_NewInt32(ctx, id)])
            if qjs_is_exception(result) {
                finishEvaluation(id, .failure(takeRuntimeError()))
            }
            qjs_free(ctx, result)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        let pendingEvaluations = evaluations
        evaluations.removeAll()
        for evaluation in pendingEvaluations.values {
            evaluation.timerID.map(executor.cancel(timer:))
            evaluation.completion(.failure(.closed))
        }
        let cancels = pendingAsync.values
        pendingAsync.removeAll()
        for cancel in cancels { cancel?() }
        qjs_free(ctx, settleFn)
        qjs_free(ctx, trackFn)
        settleFn = qjs_undefined()
        trackFn = qjs_undefined()
        JS_SetContextOpaque(ctx, nil)
        JS_FreeContext(ctx)
        qjs_runtime_free(rt)
    }

    // MARK: - Entering JS

    private func enterJS(_ body: () -> Void) {
        guard !isClosed else { return }
        JS_UpdateStackTop(rt)
        qjs_forget_refusal(rt)
        qjs_begin_step(rt)
        body()
        drainJobs()
        reportUnhandledRejections()
    }

    /// `sliceLimit` is for one step, what runs until the next `await`: one that never ends is stopped, many short ones are not.
    private func drainJobs() {
        var jobContext: OpaquePointer?
        var count = 0
        let turn = JSExecutor.deadline(after: sliceLimit)
        while !isClosed {
            qjs_begin_step(rt)
            let status = JS_ExecutePendingJob(rt, &jobContext)
            if status == 0 { break }
            if status < 0 {
                let error = takeRuntimeError()
                if error != .timeout {
                    logger(.error, "Uncaught error in promise job: \(describe(error))")
                } else if qjs_step_was_stopped(rt) {
                    // Nobody else hears of it: what waited for this step waits on.
                    logger(.error, "Stopped: one step took longer than \(sliceLimit.formatted()) seconds")
                }
            }
            count += 1
            // Steps without an end: timers and answers have their turn, then the rest goes on.
            if count % 256 == 0 || qjs_step_was_long(rt), qjs_now_ns() >= turn {
                _ = executor.schedule(at: qjs_now_ns()) { [weak self] in self?.enterJS {} }
                break
            }
        }
    }

    // MARK: - Waiting for the user

    /// The time the user takes costs the program nothing: deadlines stand still until as many `unhold`.
    func hold() {
        holds += 1
        guard holds == 1 else { return }
        let now = qjs_now_ns()
        for (id, evaluation) in evaluations {
            guard let deadline = evaluation.deadline else { continue }
            evaluation.timerID.map(executor.cancel(timer:))
            evaluations[id]?.left = deadline > now ? deadline - now : 0
            evaluations[id]?.deadline = nil
            evaluations[id]?.timerID = nil
        }
    }

    func unhold() {
        guard holds > 0 else { return }
        holds -= 1
        if holds == 0, !isClosed { Array(evaluations.keys).forEach(run) }
    }

    /// Lets an evaluation's time run.
    private func run(_ id: Int32) {
        guard let evaluation = evaluations[id], evaluation.deadline == nil else { return }
        let deadline = qjs_now_ns() &+ evaluation.left
        evaluations[id]?.deadline = deadline
        evaluations[id]?.timerID = executor.schedule(at: deadline) { [weak self] in self?.finishEvaluation(id, .failure(.timeout)) }
    }

    private func reportUnhandledRejections() {
        guard !unhandledRejections.isEmpty else { return }
        let pending = unhandledRejections
        unhandledRejections.removeAll()
        for item in pending { logger(.warn, "Unhandled promise rejection: \(item.message)") }
    }

    // MARK: - Async ops and evaluations

    private func startAsync(op: String, args: JSHostValue) -> Int32 {
        nextAsyncID &+= 1
        let id = nextAsyncID
        pendingAsync[id] = .some(nil)
        let completion: JSAsyncCompletion = { [weak self, executor] result in
            let envelope = HostEnvelope.encode(result)
            executor.async { self?.settle(id, envelope: envelope) }
        }
        guard let handler = asyncOps[op] else {
            completion(.failure(JSHostError.typeError("unknown host op: \(op)")))
            return id
        }
        let cancel = handler(args, completion)
        if pendingAsync[id] != nil { pendingAsync[id] = .some(cancel) }
        return id
    }

    private func settle(_ id: Int32, envelope: String) {
        // Missing means the op was cancelled from JS; its promise is abandoned.
        guard !isClosed, pendingAsync.removeValue(forKey: id) != nil else { return }
        enterJS {
            let result = call(settleFn, [JS_NewInt32(ctx, id), newString(envelope)])
            if qjs_is_exception(result) {
                logger(.error, "settle failed: \(describe(takeRuntimeError()))")
            }
            qjs_free(ctx, result)
        }
    }

    private func evaluationDone(_ args: JSHostValue) {
        guard let id = args["t"]?.intValue.map({ Int32(truncatingIfNeeded: $0) }) else { return }
        if let error = args["e"] {
            let exception = JSException(name: error["name"]?.stringValue ?? "Error",
                                        message: error["message"]?.stringValue ?? "",
                                        stack: error["stack"]?.stringValue ?? "")
            finishEvaluation(id, .failure(classify(exception)))
        } else {
            finishEvaluation(id, .success(args["v"] ?? .null))
        }
    }

    private func finishEvaluation(_ id: Int32, _ result: Result<JSHostValue, JSRuntimeError>) {
        guard let evaluation = evaluations.removeValue(forKey: id) else { return }
        evaluation.timerID.map(executor.cancel(timer:))
        evaluation.completion(result)
    }

    // MARK: - Native dispatch

    private func installNatives() {
        let global = JS_GetGlobalObject(ctx)
        defer { qjs_free(ctx, global) }
        JS_SetPropertyStr(ctx, global, "__host_call", qjs_new_host_function(ctx, "__host_call", 2, Magic.call.rawValue))
        JS_SetPropertyStr(ctx, global, "__host_async_start",
                          qjs_new_host_function(ctx, "__host_async_start", 2, Magic.asyncStart.rawValue))
        JS_SetPropertyStr(ctx, global, "__host_bytes", qjs_new_host_function(ctx, "__host_bytes", 3, Magic.bytes.rawValue))
    }

    fileprivate func dispatch(magic: Int32, argc: Int, argv: UnsafeMutablePointer<JSValue>?) -> JSValue {
        switch magic {
        case QJS_MAGIC_REJECTION_UNHANDLED:
            if argc >= 2, let argv {
                unhandledRejections.append((UInt(qjs_ptr(argv[0])), describeValue(argv[1])))
            }
            return qjs_undefined()
        case QJS_MAGIC_REJECTION_HANDLED:
            if argc >= 1, let argv {
                let promise = UInt(qjs_ptr(argv[0]))
                unhandledRejections.removeAll { $0.promise == promise }
            }
            return qjs_undefined()
        default:
            break
        }
        guard argc >= 1, let argv, let op = string(argv[0]) else {
            return qjs_throw_type_error(ctx, "expected (op, json)")
        }
        let json = argc >= 2 && !qjs_is_undefined(argv[1]) ? string(argv[1]) : nil
        let args: JSHostValue
        do {
            args = try json.map { $0.isEmpty ? .null : try JSHostValue.parse($0) } ?? .null
        } catch {
            return qjs_throw_type_error(ctx, "invalid JSON passed to host op \(op)")
        }
        switch Magic(rawValue: magic) {
        case .call:
            return newString(runSync(op: op, args: args))
        case .asyncStart:
            return JS_NewInt32(ctx, startAsync(op: op, args: args))
        case .bytes:
            return runBytes(op: op, args: args, argc >= 3 && !qjs_is_undefined(argv[2]) ? argv[2] : nil)
        case nil:
            return qjs_throw_internal_error(ctx, "unknown host function")
        }
    }

    private func runBytes(op: String, args: JSHostValue, _ array: JSValue?) -> JSValue {
        var data = Data()
        if let array {
            var count = 0
            guard let bytes = JS_GetUint8Array(ctx, &count, array) else { return qjs_exception() }
            data = Data(bytesNoCopy: bytes, count: count, deallocator: .none)
        }
        do {
            guard let handler = bytesOps[op] else { throw JSHostError.typeError("unknown host op: \(op)") }
            let answer = try handler(args, data)
            return answer.withUnsafeBytes { JS_NewArrayBufferCopy(ctx, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        } catch {
            return newString(HostEnvelope.failure(error))
        }
    }

    private func runSync(op: String, args: JSHostValue) -> String {
        guard let handler = syncOps[op] else {
            return HostEnvelope.failure(JSHostError.typeError("unknown host op: \(op)"))
        }
        do {
            return HostEnvelope.success(try handler(args))
        } catch {
            return HostEnvelope.failure(error)
        }
    }

    // MARK: - Values

    private func evalRaw(_ source: String, filename: String) -> JSValue {
        // JS_Eval needs a NUL-terminated buffer.
        let bytes = source.utf8CString
        return bytes.withUnsafeBufferPointer { buf in
            filename.withCString { name in
                JS_Eval(ctx, buf.baseAddress, buf.count - 1, name, 0 /* JS_EVAL_TYPE_GLOBAL */)
            }
        }
    }

    /// Calls `fn` with `args`, consuming the args.
    private func call(_ fn: JSValue, _ args: [JSValue]) -> JSValue {
        var args = args
        let result = args.withUnsafeMutableBufferPointer { buf in
            JS_Call(ctx, fn, qjs_undefined(), Int32(buf.count), buf.baseAddress)
        }
        for arg in args { qjs_free(ctx, arg) }
        return result
    }

    private func string(_ value: JSValue) -> String? {
        var length = 0
        guard let cstr = JS_ToCStringLen(ctx, &length, value) else {
            clearException()
            return nil
        }
        defer { JS_FreeCString(ctx, cstr) }
        return String(decoding: UnsafeRawBufferPointer(start: cstr, count: length), as: UTF8.self)
    }

    private func newString(_ string: String) -> JSValue {
        var string = string
        return string.withUTF8 { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return JS_NewStringLen(ctx, "", 0) }
            return base.withMemoryRebound(to: CChar.self, capacity: buf.count) { JS_NewStringLen(ctx, $0, buf.count) }
        }
    }

    private func property(_ object: JSValue, _ name: String) -> String? {
        let value = JS_GetPropertyStr(ctx, object, name)
        defer { qjs_free(ctx, value) }
        if qjs_is_exception(value) {
            clearException()
            return nil
        }
        if qjs_is_undefined(value) || qjs_is_null(value) { return nil }
        return string(value)
    }

    private func clearException() {
        qjs_free(ctx, JS_GetException(ctx))
    }

    private func describeValue(_ value: JSValue) -> String {
        if qjs_is_null(value), qjs_was_refused_memory(rt) { return describe(.outOfMemory) }
        if qjs_is_object(value), let message = property(value, "message") {
            return "\(property(value, "name") ?? "Error"): \(message)"
        }
        return string(value) ?? "<unprintable>"
    }

    private func takeException() -> JSException {
        let exception = JS_GetException(ctx)
        defer { qjs_free(ctx, exception) }
        guard qjs_is_object(exception) else {
            return JSException(name: "Error", message: qjs_is_null(exception) ? "null" : string(exception) ?? "unknown error")
        }
        return JSException(name: property(exception, "name") ?? "Error",
                           message: property(exception, "message") ?? string(exception) ?? "",
                           stack: property(exception, "stack") ?? "")
    }

    private func takeRuntimeError() -> JSRuntimeError {
        classify(takeException())
    }

    private func classify(_ exception: JSException) -> JSRuntimeError {
        // With nothing left there is no error that could say so.
        if exception.message == "null", qjs_was_refused_memory(rt) { return .outOfMemory }
        if exception.name == "InternalError" {
            if exception.message == "interrupted" { return .timeout }
            if exception.message.contains("out of memory") { return .outOfMemory }
        }
        if exception.name == "RangeError", exception.message.contains("out of memory") { return .outOfMemory }
        return .exception(exception)
    }

    private func describe(_ error: JSRuntimeError) -> String {
        if case .exception(let e) = error { return e.description }
        return error.localizedDescription
    }
}

/// The dispatcher every host function and the rejection tracker go through (see qjs_shim.h).
private let jsEngineDispatch: qjs_host_dispatch_fn = { ctx, owner, magic, argc, argv in
    guard let owner else { return qjs_exception() }
    let engine = Unmanaged<JSEngine>.fromOpaque(owner).takeUnretainedValue()
    return engine.dispatch(magic: magic, argc: Int(argc), argv: argv)
}
