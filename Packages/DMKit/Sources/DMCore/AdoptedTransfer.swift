import Foundation

/// A response the web area's proxy took over (plan section 10, takeover by the proxy): its body arrives through
/// `receive` and goes into a partial file of the entry. The proxy is in the app, so this part only
/// runs in the foreground; when it breaks off (the app was suspended, the network dropped) a GET the
/// server can resume continues on the background session with `Range`, from where the file is.
public final class AdoptedTransfer: @unchecked Sendable {
    public let taskID: UUID
    public let entryID: UUID
    private let lock = NSLock()
    private var place: URL
    var file: URL { lock.withLock { place } }
    private var handle: FileHandle?
    private var cancelAction: (@Sendable () -> Void)?
    private var cancelled = false
    private var lastReport = Date.distantPast
    private var count: Int64 = 0
    public var received: Int64 { lock.withLock { count } }
    /// The engine's: how much there is now, and the end. Set before anything arrives.
    public var arrived: @Sendable (AdoptedTransfer, Int64) -> Void = { _, _ in }
    public var ended: @Sendable (AdoptedTransfer, Int64, (any Error)?) -> Void = { _, _, _ in }

    public init(taskID: UUID, entryID: UUID, file: URL) throws {
        self.taskID = taskID
        self.entryID = entryID
        place = file
        FileManager.default.createFile(atPath: file.path, contents: nil)
        handle = try FileHandle(forWritingTo: file)
    }

    /// What stops the transfer (pausing or dropping the download). The owner then still ends it
    /// with `finish(_:)`, as the proxy does when its connection goes.
    public func begin(cancel: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in
            cancelAction = cancel
            return cancelled
        }
        if now { cancel() }
    }

    public func receive(_ data: Data) {
        let report: Int64? = lock.withLock {
            guard let handle else { return nil }
            do { try handle.write(contentsOf: data) } catch { return nil }
            count += Int64(data.count)
            guard Date().timeIntervalSince(lastReport) > 0.25 else { return nil }
            lastReport = Date()
            return count
        }
        if let report { arrived(self, report) }
    }

    /// The file goes elsewhere, also while it grows. (Windows moves no file that is open.)
    func move(to new: URL) throws {
        try lock.withLock {
            let isOpen = handle != nil
            try? handle?.close()
            try? FileManager.default.removeItem(at: new)
            try FileManager.default.moveItem(at: place, to: new)
            place = new
            guard isOpen else { return }
            handle = try FileHandle(forWritingTo: new)
            try handle?.seekToEnd()
        }
    }

    public func finish(_ error: (any Error)?) {
        let total: Int64 = lock.withLock {
            try? handle?.close()
            handle = nil
            return count
        }
        ended(self, total, error)
    }

    public func cancel() {
        let action = lock.withLock { () -> (@Sendable () -> Void)? in
            cancelled = true
            return cancelAction
        }
        action?()
    }
}
