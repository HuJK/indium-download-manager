import Foundation

/// A synchronous host operation, reachable from JS as `__host_call(op, json)`.
/// Runs on the runtime's JS thread. Thrown `JSHostError`s become JS exceptions of that type.
public typealias JSSyncOp = (_ args: JSHostValue) throws -> JSHostValue

/// Completion of an async host operation. May be called from any thread, at most once.
public typealias JSAsyncCompletion = @Sendable (Result<JSHostValue, Error>) -> Void

/// An asynchronous host operation, reachable from JS as `__host_async(op, json)` (a Promise).
/// Starts on the JS thread. Returns an optional cancel handler, called if JS abandons the call
/// or the runtime closes.
public typealias JSAsyncOp = (_ args: JSHostValue, _ completion: @escaping JSAsyncCompletion) -> (() -> Void)?

/// An error raised into JS as `new <name>(message)` (TypeError, RangeError, AbortError...).
public struct JSHostError: Error, Sendable, LocalizedError {
    public var name: String
    public var message: String

    public init(_ name: String, _ message: String) {
        self.name = name
        self.message = message
    }

    public static func typeError(_ message: String) -> JSHostError { JSHostError("TypeError", message) }
    public static func rangeError(_ message: String) -> JSHostError { JSHostError("RangeError", message) }

    public var errorDescription: String? { "\(name): \(message)" }
}

/// An exception thrown by JS code.
public struct JSException: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    public var name: String
    public var message: String
    public var stack: String

    public init(name: String, message: String, stack: String = "") {
        self.name = name
        self.message = message
        self.stack = stack
    }

    public var description: String { stack.isEmpty ? "\(name): \(message)" : "\(name): \(message)\n\(stack)" }
    public var errorDescription: String? { "\(name): \(message)" }
}

public enum JSRuntimeError: Error, Sendable, Equatable, LocalizedError {
    /// JS threw (or a returned promise rejected).
    case exception(JSException)
    /// The execution deadline passed (busy loop, or waiting too long on timers/network).
    case timeout
    /// The runtime ran past its memory limit.
    case outOfMemory
    /// The runtime was closed before the work finished.
    case closed
    /// The runtime could not be created or the prelude failed to load.
    case setupFailed(String)

    public var errorDescription: String? {
        switch self {
        case .exception(let e): return e.errorDescription
        case .timeout: return "JavaScript execution timed out"
        case .outOfMemory: return "JavaScript runtime ran out of memory"
        case .closed: return "JavaScript runtime was closed"
        case .setupFailed(let reason): return "JavaScript runtime setup failed: \(reason)"
        }
    }
}

/// The `{"v": value}` / `{"e": {name, message}}` envelope that host op results travel in.
enum HostEnvelope {
    static func success(_ value: JSHostValue) -> String {
        "{\"v\":" + value.jsonString + "}"
    }

    static func failure(_ error: Error) -> String {
        let name: String, message: String
        switch error {
        case let e as JSHostError: (name, message) = (e.name, e.message)
        case let e as JSException: (name, message) = (e.name, e.message)
        default: (name, message) = ("Error", error.localizedDescription)
        }
        let payload: JSHostValue = ["e": ["name": .string(name), "message": .string(message)]]
        return payload.jsonString
    }

    static func encode(_ result: Result<JSHostValue, Error>) -> String {
        switch result {
        case .success(let v): return success(v)
        case .failure(let e): return failure(e)
        }
    }
}
