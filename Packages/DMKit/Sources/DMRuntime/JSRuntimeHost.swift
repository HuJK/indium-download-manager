import CQuickJS
import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct JSRuntimeConfiguration: Sendable {
    /// QuickJS heap limit (JS_SetMemoryLimit).
    public var memoryLimit: Int
    /// Deadline for `evaluate` calls that pass no timeout, and the default fetch timeout.
    public var defaultTimeout: TimeInterval
    /// What `fetch` / XMLHttpRequest may reach: the plugin's rules as they are now, and those of the one task
    /// the runtime works for. Redirect targets are checked too.
    public var network: NetworkPolicy { policy.current.adding(taskRules) }
    public var policy: LivePolicy
    public var taskRules: [FirewallRules]?
    /// The rules of one of the tasks a daemon works for, by its id; nil when it is not running there.
    public var rulesOfTask: (@Sendable (String) -> [FirewallRules]?)?
    /// Carries `fetch` / XMLHttpRequest (the HTTP client port).
    public var transport: any HTTPTransport
    /// How `fetch` connects when it is not told: as the user said for the link this runtime works on.
    public var connection = ConnectionOptions()
    /// Responses larger than this fail with a TypeError.
    public var maxResponseSize: Int
    /// Receives console.* output and host diagnostics.
    public var logger: PluginLogger
    /// Used to name the runtime's thread.
    public var name: String
    /// Whose work its thread does.
    public var label: RunLabel?
    /// The plugin's login data for `fetch(url, { credentials: "jar" })` (plan section 9); nil when
    /// the plugin declared `cookies: none`.
    public var cookieJar: CookieJar?

    public init(memoryLimit: Int = 64 << 20, defaultTimeout: TimeInterval = 30,
                network: NetworkPolicy = .denyAll, policy: LivePolicy? = nil, taskRules: [FirewallRules]? = nil, transport: any HTTPTransport = URLSessionTransport.shared,
                maxResponseSize: Int = 64 << 20, logger: PluginLogger = .none,
                name: String = "js") {
        self.memoryLimit = memoryLimit
        self.defaultTimeout = defaultTimeout
        self.policy = policy ?? LivePolicy(network)
        self.taskRules = taskRules
        self.transport = transport
        self.maxResponseSize = maxResponseSize
        self.logger = logger
        self.name = name
    }
}

/// One QuickJS runtime + context with the Web API prelude (fetch, URL, timers, TextEncoder...).
/// All JS runs on a dedicated thread owned by the host; the API is safe to call from anywhere.
public final class JSRuntimeHost: @unchecked Sendable {
    /// Stack of the JS thread, and the part of it QuickJS may use before throwing a RangeError.
    static let threadStackSize = 4 << 20
    static let jsStackSize = 3 << 20

    public let configuration: JSRuntimeConfiguration

    private final class State: @unchecked Sendable {
        var engine: JSEngine?
        var setupError: JSRuntimeError?
        let bodies = BodyStore()
    }

    private let executor: JSExecutor
    private let state = State()
    private let lock = NSLock()
    private var closed = false
    private var runtime: OpaquePointer?

    public init(configuration: JSRuntimeConfiguration = JSRuntimeConfiguration()) {
        self.configuration = configuration
        executor = JSExecutor(name: "DMRuntime.\(configuration.name)", stackSize: Self.threadStackSize, label: configuration.label)
        let state = self.state, executor = self.executor
        executor.async { [weak self] in
            do {
                let engine = try JSEngine(memoryLimit: configuration.memoryLimit, maxStackSize: Self.jsStackSize,
                                          sliceLimit: configuration.defaultTimeout, executor: executor,
                                          logger: configuration.logger)
                engine.installStandardOps(configuration, bodies: state.bodies)
                do {
                    try engine.loadPrelude(try Prelude.source("prelude"), filename: "prelude.js")
                } catch {
                    engine.close()
                    throw error
                }
                state.engine = engine
                self?.didCreateRuntime(engine.runtimePointer)
            } catch {
                state.setupError = error as? JSRuntimeError ?? .setupFailed(error.localizedDescription)
            }
        }
    }

    deinit { close() }

    /// Evaluates a global script and returns its completion value as JSON (undefined becomes null).
    /// If the value is a promise (e.g. an async IIFE), waits for it to settle.
    /// Throws `JSRuntimeError` (`.exception` for JS errors and rejections).
    public func evaluate(_ script: String, filename: String = "<eval>",
                         timeout: TimeInterval? = nil) async throws -> JSHostValue {
        let timeout = timeout ?? configuration.defaultTimeout
        let state = self.state
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSHostValue, Error>) in
            let accepted = executor.async {
                guard let engine = state.engine else {
                    return continuation.resume(throwing: state.setupError ?? JSRuntimeError.closed)
                }
                engine.evaluate(script, filename: filename, timeout: timeout) { continuation.resume(with: $0) }
            }
            if !accepted { continuation.resume(throwing: JSRuntimeError.closed) }
        }
    }

    /// Queues a script right away, so scripts submitted one after another run in that order (the
    /// async `evaluate` runs off the caller's actor first, so two calls may swap); the result comes
    /// to `completion` on the JS thread.
    public func submit(_ script: String, filename: String = "<eval>", timeout: TimeInterval? = nil,
                       completion: @escaping @Sendable (Result<JSHostValue, Error>) -> Void) {
        let timeout = timeout ?? configuration.defaultTimeout
        let state = self.state
        let accepted = executor.async {
            guard let engine = state.engine else { return completion(.failure(state.setupError ?? JSRuntimeError.closed)) }
            engine.evaluate(script, filename: filename, timeout: timeout) { completion($0.mapError { $0 }) }
        }
        if !accepted { completion(.failure(JSRuntimeError.closed)) }
    }

    /// Evaluates a script and decodes its JSON result.
    public func evaluate<T: Decodable>(_ script: String, as type: T.Type, filename: String = "<eval>",
                                       timeout: TimeInterval? = nil) async throws -> T {
        try await evaluate(script, filename: filename, timeout: timeout).decode(T.self)
    }

    /// Adds a sync op callable from JS as `__host_call(name, json)`. Runs on the JS thread.
    public func registerSyncOp(_ name: String, _ handler: @escaping JSSyncOp) {
        let state = self.state
        executor.async { state.engine?.syncOps[name] = handler }
    }

    /// A sync op with bytes both ways, `__host_bytes(name, json, bytes)`. The bytes are there only during the call.
    func registerBytesOp(_ name: String, _ handler: @escaping (JSHostValue, Data) throws -> Data) {
        let state = self.state
        executor.async { state.engine?.bytesOps[name] = handler }
    }

    /// Adds an async op callable from JS as `__host_async(name, json)`, which returns a Promise.
    public func registerAsyncOp(_ name: String, _ handler: @escaping JSAsyncOp) {
        let state = self.state
        executor.async { state.engine?.asyncOps[name] = handler }
    }

    /// An async op that waits for the user: none of the program's time passes until it is done or cancelled.
    public func registerWaitingOp(_ name: String, _ handler: @escaping JSAsyncOp) {
        registerAsyncOp(name) { [weak self] args, completion in
            let hold = self.map(JSHold.init)
            let cancel = handler(args) { result in
                hold?.end()
                completion(result)
            }
            return {
                hold?.end()
                cancel?()
            }
        }
    }

    fileprivate func hold(_ on: Bool) {
        let state = self.state
        executor.async { if on { state.engine?.hold() } else { state.engine?.unhold() } }
    }

    /// Whether `close()` was called.
    public var isClosed: Bool { lock.withLock { closed } }

    /// Interrupts running JS, fails pending evaluations with `.closed` and frees the runtime.
    public func close() {
        let (wasClosed, runtime) = lock.withLock { () -> (Bool, OpaquePointer?) in
            defer { closed = true }
            return (closed, self.runtime)
        }
        guard !wasClosed else { return }
        // The runtime is only freed by the task queued below, so the pointer is still valid here.
        if let runtime { qjs_request_interrupt(runtime) }
        let state = self.state, over = self.over
        executor.async {
            state.engine?.close()
            state.engine = nil
            state.bodies.removeAll()
            over.happened()
        }
        executor.stop()
    }

    private let over = Event()
    /// Comes back once it was closed and nothing in it runs any more.
    package func gone() async { await over.wait() }

    private func didCreateRuntime(_ runtime: OpaquePointer) {
        lock.withLock { self.runtime = runtime }
    }
}

/// The user is being waited for: a runtime's deadlines stand still from its making to `end`.
public final class JSHold: @unchecked Sendable {
    private let lock = NSLock()
    private weak var runtime: JSRuntimeHost?

    public init(_ runtime: JSRuntimeHost) {
        self.runtime = runtime
        runtime.hold(true)
    }

    /// Only the first counts.
    public func end() {
        lock.withLock {
            defer { runtime = nil }
            return runtime
        }?.hold(false)
    }

    deinit { runtime?.hold(false) }
}

/// JS sources bundled in Sources/DMRuntime/JS.
enum Prelude {
    private static let cache = NSCache<NSString, NSString>()

    static func source(_ name: String) throws -> String {
        if let cached = cache.object(forKey: name as NSString) { return cached as String }
        guard let url = Bundle.app.url(forResource: name, withExtension: "js", subdirectory: "JS")
                ?? Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "JS")
                ?? Bundle.module.url(forResource: name, withExtension: "js") else {
            throw JSRuntimeError.setupFailed("missing bundled \(name).js")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        cache.setObject(text as NSString, forKey: name as NSString)
        return text
    }
}
