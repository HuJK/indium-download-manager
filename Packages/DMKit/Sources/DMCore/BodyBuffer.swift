import Foundation

/// What a connection has brought of a body and nobody has read yet. Whoever reads more slowly than it comes, onto a slow disk
/// for one, makes the connection wait: else all of a large file would come to lie in memory.
public final class BodyBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [Data] = []
    private var first = 0
    private var bytes = 0
    private var _isFull = false
    private var isOver = false
    private var failure: (any Error)?
    private var reader: CheckedContinuation<Data?, any Error>?
    private let most: Int
    private let hold: @Sendable (Bool) -> Void
    private let left: @Sendable () -> Void

    /// - Parameters:
    ///   - most: so many bytes are too many.
    ///   - hold: the connection waits (true), and goes on (false), by turns. Called with a lock held: it must not come back here.
    ///   - left: the reader is gone before the end.
    public init(most: Int = 8 << 20, hold: @escaping @Sendable (Bool) -> Void = { _ in }, left: @escaping @Sendable () -> Void) {
        (self.most, self.hold, self.left) = (most, hold, left)
    }

    /// Nothing more should be added until `hold(false)`; what is, is kept.
    public var isFull: Bool { lock.withLock { _isFull } }

    public func add(_ data: Data) {
        guard !data.isEmpty else { return }
        let waiting = lock.withLock { () -> CheckedContinuation<Data?, any Error>? in
            guard !isOver else { return nil }
            if let reader {
                self.reader = nil
                return reader
            }
            parts.append(data)
            bytes += data.count
            if !_isFull, bytes >= most {
                _isFull = true
                hold(true)
            }
            return nil
        }
        waiting?.resume(returning: data)
    }

    /// Nothing more comes. What is here can still be read; the failure follows it.
    public func finish(_ failure: (any Error)? = nil) {
        let waiting = lock.withLock { () -> CheckedContinuation<Data?, any Error>? in
            guard !isOver else { return nil }
            isOver = true
            defer { reader = nil }
            if reader == nil { self.failure = failure }
            return reader
        }
        if let failure { waiting?.resume(throwing: failure) } else { waiting?.resume(returning: nil) }
    }

    /// The next part; nil at the end, and when the reading task was cancelled.
    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let now = lock.withLock { () -> Result<Data?, any Error>? in
                    if first < parts.count {
                        let part = parts[first]
                        parts[first] = Data()
                        first += 1
                        bytes -= part.count
                        if first == parts.count { (parts, first) = ([], 0) }
                        if _isFull, bytes <= most / 4 {
                            _isFull = false
                            hold(false)
                        }
                        return .success(part)
                    }
                    if isOver {
                        defer { failure = nil }
                        return failure.map { .failure($0) } ?? .success(nil)
                    }
                    reader = continuation
                    return nil
                }
                if let now { continuation.resume(with: now) }
            }
        } onCancel: { leave() }
    }

    func leave() {
        let (isEarly, waiting) = lock.withLock { () -> (Bool, CheckedContinuation<Data?, any Error>?) in
            guard !isOver else { return (false, nil) }
            isOver = true
            (parts, first, bytes) = ([], 0, 0)
            defer { reader = nil }
            return (true, reader)
        }
        waiting?.resume(returning: nil)
        if isEarly { left() }
    }
}
