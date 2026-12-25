import CIndiumWasm
import DMRuntime
import Foundation

/// Sockets for scripts, with the TLS WebAssembly programs have (Wasm/host/src/net.rs).
public struct HostSockets: SocketCore {
    public init() {}
    public func open() -> any SocketSession { HostSocketSession() }
}

private final class HostSocketSession: SocketSession, @unchecked Sendable {
    private let lock = NSLock()
    private var pointer: UnsafeRawPointer?
    private var waiting: [UInt64: CheckedContinuation<(JSHostValue, Data), Error>] = [:]
    private var next: UInt64 = 1

    /// What the library holds: the session may be gone before it.
    private final class Ear { weak var session: HostSocketSession?; init(_ session: HostSocketSession) { self.session = session } }

    init() {
        pointer = indium_net_open(indium_net_callbacks(
            context: Unmanaged.passRetained(Ear(self)).toOpaque(),
            done: { context, id, ok, json, jsonLength, data, length in
                guard let session = Unmanaged<Ear>.fromOpaque(context!).takeUnretainedValue().session else { return }
                let value = json.flatMap { try? JSHostValue.parse(Data(bytes: $0, count: jsonLength)) } ?? .null
                let waiter = session.lock.withLock { session.waiting.removeValue(forKey: id) }
                if ok { waiter?.resume(returning: (value, data.map { Data(bytes: $0, count: length) } ?? Data())) } else { waiter?.resume(throwing: JSHostError.read(value)) }
            },
            ended: { Unmanaged<Ear>.fromOpaque($0!).release() }))
    }

    deinit { close() }

    func ask(_ method: String, _ params: JSHostValue, _ data: Data) async throws -> (JSHostValue, Data) {
        let id = lock.withLock { () -> UInt64 in
            defer { next += 1 }
            return next
        }
        let text = Data(params.jsonString.utf8)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isOpen = lock.withLock { () -> Bool in
                    guard let pointer, !Task.isCancelled else { return false }
                    waiting[id] = continuation
                    text.withUnsafeBytes { text in
                        data.withUnsafeBytes { data in
                            indium_net_ask(pointer, id, method, text.bindMemory(to: UInt8.self).baseAddress, text.count, data.bindMemory(to: UInt8.self).baseAddress, data.count)
                        }
                    }
                    return true
                }
                if !isOpen { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<(JSHostValue, Data), Error>? in
                if let pointer { indium_net_cancel(pointer, id) }
                return waiting.removeValue(forKey: id)
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func close() {
        let (pointer, left) = lock.withLock { () -> (UnsafeRawPointer?, [CheckedContinuation<(JSHostValue, Data), Error>]) in
            defer { (self.pointer, waiting) = (nil, [:]) }
            return (self.pointer, Array(waiting.values))
        }
        if let pointer { indium_net_close(pointer) }
        left.forEach { $0.resume(throwing: CancellationError()) }
    }
}
