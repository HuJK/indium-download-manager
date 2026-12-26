import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A download that runs before there is a task for it (plan section 10, the proxy's two routes
/// background route): the user long-pressed "Download File", or a plugin switched its pages to the background route.
/// Its head arrives at the first progress callback (or at the end, for an empty body); the new-task
/// window asks the user meanwhile and the download goes on. Yes: it becomes a task's entry without
/// a second request (`WebFileEngine.attach`) and goes on in the background. No: it ends, and the
/// file goes back to the page (`takeFile`).
@MainActor
public final class ProvisionalDownload {
    public let id: UUID
    public let request: URLRequest
    /// The response's head, once it arrived. Its `url` is the last one after redirects.
    public private(set) var response: HTTPURLResponse?
    public private(set) var received: Int64 = 0
    public private(set) var expected: Int64?
    /// Whether the download ended (finished, failed or cancelled).
    public private(set) var ended = false
    /// Why it ended short; nil when the whole body arrived (whatever its status).
    public private(set) var failure: Error?
    /// The entry it became.
    public private(set) var attached: (task: UUID, entry: UUID)?
    /// The whole body, in the engine's staging folder, until someone takes it.
    private var file: URL?
    private let stop: @MainActor (ProvisionalDownload) -> Void
    private var headWaiters: [CheckedContinuation<HTTPURLResponse?, Never>] = []
    private var endWaiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameter stop: ends the transfer; it has not ended yet.
    public init(id: UUID, request: URLRequest, stop: @escaping @MainActor (ProvisionalDownload) -> Void) {
        self.id = id
        self.request = request
        self.stop = stop
    }

    /// The response's head; nil when it failed before any answer.
    public func head() async -> HTTPURLResponse? {
        if response != nil || ended { return response }
        return await withCheckedContinuation { headWaiters.append($0) }
    }

    /// Waits for the end.
    public func end() async {
        if ended { return }
        await withCheckedContinuation { endWaiters.append($0) }
    }

    // Control is moved, never copied (`TaskHandle`): once a task has it, these do nothing.

    /// The whole body, once: the caller owns the file (and deletes it). Nil before the end, after a
    /// failure, once taken, or once it is a task's.
    public func takeFile() -> URL? { attached == nil ? pullFile() : nil }

    // MARK: For the engine

    public func pullFile() -> URL? {
        defer { file = nil }
        return file
    }

    /// Stops it; what arrived is deleted.
    public func cancel() {
        guard attached == nil else { return }
        guard !ended else {
            if let file = takeFile() { try? FileManager.default.removeItem(at: file) }
            return
        }
        stop(self)
    }

    public func progress(_ response: HTTPURLResponse?, received: Int64, expected: Int64) {
        if let response { responded(response) }
        self.received = received
        if expected > 0 { self.expected = expected }
    }

    public func responded(_ response: HTTPURLResponse) {
        guard self.response == nil else { return }
        self.response = response
        let waiters = headWaiters
        headWaiters = []
        for waiter in waiters { waiter.resume(returning: response) }
    }

    public func staged(_ file: URL) { self.file = file }

    public func attach(task: UUID, entry: UUID) { attached = (task, entry) }

    public func finish(_ error: Error?) {
        guard !ended else { return }
        ended = true
        failure = error
        let heads = headWaiters
        headWaiters = []
        for waiter in heads { waiter.resume(returning: response) }
        let ends = endWaiters
        endWaiters = []
        for waiter in ends { waiter.resume() }
    }
}
