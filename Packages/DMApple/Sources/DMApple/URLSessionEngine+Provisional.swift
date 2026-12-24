import DMCore
import Foundation

/// A download the background session makes before there is a task for it (plan section 10, the proxy's two routes
/// background route): the user long-pressed "Download File", or a plugin switched its pages to the background route.
/// Its head arrives at the first progress callback (or at the end, for an empty body); the new-task
/// window asks the user meanwhile and the download goes on. Yes: it becomes a task's entry without
/// a second request (`URLSessionEngine.attach`) and goes on in the background. No: it ends, and the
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
    weak var engine: URLSessionEngine?
    private var headWaiters: [CheckedContinuation<HTTPURLResponse?, Never>] = []
    private var endWaiters: [CheckedContinuation<Void, Never>] = []

    init(id: UUID, request: URLRequest, engine: URLSessionEngine) {
        self.id = id
        self.request = request
        self.engine = engine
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

    /// For the engine.
    func pullFile() -> URL? {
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
        engine?.cancelProvisional(self)
    }

    func progress(_ response: HTTPURLResponse?, received: Int64, expected: Int64) {
        if let response { responded(response) }
        self.received = received
        if expected > 0 { self.expected = expected }
    }

    func responded(_ response: HTTPURLResponse) {
        guard self.response == nil else { return }
        self.response = response
        let waiters = headWaiters
        headWaiters = []
        for waiter in waiters { waiter.resume(returning: response) }
    }

    func staged(_ file: URL) { self.file = file }

    func attach(task: UUID, entry: UUID) { attached = (task, entry) }

    func finish(_ error: Error?) {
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

/// Which entry each provisional download became: read on the delegate queue, written on the main
/// actor, kept on disk so a relaunch for background events still finds the entry.
final class ProvisionalAttachments: @unchecked Sendable {
    private struct Pair: Codable { var task: UUID; var entry: UUID }
    private let lock = NSLock()
    private let file: URL
    private var table: [UUID: Pair]

    init(file: URL) {
        self.file = file
        table = (try? JSONDecoder().decode([UUID: Pair].self, from: Data(contentsOf: file))) ?? [:]
    }

    func get(_ id: UUID) -> (task: UUID, entry: UUID)? {
        lock.withLock { table[id].map { ($0.task, $0.entry) } }
    }

    func holds(entry: UUID) -> Bool { lock.withLock { table.values.contains { $0.entry == entry } } }

    func set(_ id: UUID, task: UUID, entry: UUID) {
        lock.withLock {
            table[id] = Pair(task: task, entry: entry)
            save()
        }
    }

    func remove(_ id: UUID) {
        lock.withLock {
            guard table.removeValue(forKey: id) != nil else { return }
            save()
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(table).write(to: file, options: .atomic)
    }
}

extension URLSessionEngine {
    static let provisionalPrefix = "provisional|"

    static func provisionalID(_ task: URLSessionTask) -> UUID? {
        guard let description = task.taskDescription, description.hasPrefix(provisionalPrefix) else { return nil }
        return UUID(uuidString: String(description.dropFirst(provisionalPrefix.count)))
    }

    /// Starts a request on the background session before any task holds it. The request carries its
    /// own cookies (the session keeps none); it follows redirects itself.
    @MainActor
    public func provisional(_ request: URLRequest) -> ProvisionalDownload {
        let download = ProvisionalDownload(id: UUID(), request: request, engine: self)
        provisionals[download.id] = download
        let task = session.downloadTask(with: request)
        task.taskDescription = Self.provisionalPrefix + download.id.uuidString
        task.resume()
        return download
    }

    /// The user said yes: the download is now the entry's (no second request). The entry should be
    /// in the store already. One that ended meanwhile is placed (or failed) at once.
    @MainActor
    public func attach(_ download: ProvisionalDownload, taskID: UUID, entryID: UUID) {
        download.attach(task: taskID, entry: entryID)
        guard download.ended else {
            attachments.set(download.id, task: taskID, entry: entryID)
            provisionals[download.id] = nil
            store.updateEntry(task: taskID, entry: entryID) { entry in
                entry.state = .downloading
                entry.error = nil
                entry.receivedBytes = download.received
                if let expected = download.expected { entry.expectedBytes = expected }
            }
            // The whole body is here already, only its end callback is still to come.
            if let file = download.pullFile() {
                let status = download.response?.statusCode ?? 200
                if status >= 400 {
                    try? FileManager.default.removeItem(at: file)
                    store.recordHTTPFailure(task: taskID, entry: entryID, status: status)
                } else {
                    store.placeFinishedFile(taskID: taskID, entryID: entryID, staged: file,
                                            suggestedName: download.response?.suggestedFilename, layout: layout)
                }
            }
            return
        }
        provisionals[download.id] = nil
        let status = download.response?.statusCode ?? 0
        if let file = download.pullFile(), (200..<400).contains(status) {
            store.placeFinishedFile(taskID: taskID, entryID: entryID, staged: file,
                                    suggestedName: download.response?.suggestedFilename, layout: layout)
        } else if status >= 400 {
            if let file = download.pullFile() { try? FileManager.default.removeItem(at: file) }
            store.recordHTTPFailure(task: taskID, entry: entryID, status: status)
        } else {
            fail((taskID, entryID), download.failure?.localizedDescription ?? L("Download Failed"))
        }
    }

    @MainActor
    func cancelProvisional(_ download: ProvisionalDownload) {
        provisionals[download.id] = nil
        let description = Self.provisionalPrefix + download.id.uuidString
        session.getAllTasks { tasks in
            for task in tasks where task.taskDescription == description { task.cancel() }
        }
        download.finish(URLError(.cancelled))
    }

    // MARK: Its callbacks (delegate queue), for a download no entry holds yet

    func provisionalProgress(_ task: URLSessionDownloadTask, written: Int64, expected: Int64) {
        guard let id = Self.provisionalID(task) else { return }
        let response = task.response as? HTTPURLResponse
        onMain { [weak self] in
            guard let self else { return }
            if let ids = self.attachments.get(id) {
                // Attached since the callback started.
                self.store.updateEntry(task: ids.task, entry: ids.entry) {
                    $0.receivedBytes = written
                    if expected > 0 { $0.expectedBytes = expected }
                }
            } else {
                self.provisionals[id]?.progress(response, received: written, expected: expected)
            }
        }
    }

    func provisionalFinished(_ task: URLSessionDownloadTask, location: URL) {
        guard let id = Self.provisionalID(task) else { return }
        // The file at `location` is deleted when this method returns: move it now.
        let staged = layout.stagingDir.appendingPathComponent("provisional-\(id.uuidString)")
        do {
            try FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            return
        }
        let response = task.response as? HTTPURLResponse
        onMain { [weak self] in
            guard let self else { return }
            if let ids = self.attachments.get(id) {
                let status = response?.statusCode ?? 200
                if status >= 400 {
                    try? FileManager.default.removeItem(at: staged)
                    self.store.recordHTTPFailure(task: ids.task, entry: ids.entry, status: status)
                } else {
                    self.store.placeFinishedFile(taskID: ids.task, entryID: ids.entry, staged: staged,
                                                 suggestedName: response?.suggestedFilename, layout: self.layout)
                }
            } else if let download = self.provisionals[id] {
                if let response { download.responded(response) }
                download.staged(staged)
            } else {
                // Nobody waits for it (cancelled, or the app was started again meanwhile).
                try? FileManager.default.removeItem(at: staged)
            }
        }
    }

    func provisionalEnded(_ task: URLSessionTask, error: Error?) {
        guard let id = Self.provisionalID(task) else { return }
        let response = task.response as? HTTPURLResponse
        onMain { [weak self] in
            guard let self else { return }
            if let ids = self.attachments.get(id) {
                self.attachments.remove(id)
                if let error = error as NSError?, error.code != NSURLErrorCancelled {
                    self.fail(ids, error.localizedDescription)
                }
            } else if let download = self.provisionals.removeValue(forKey: id) {
                if let response { download.responded(response) }
                download.finish(error)
            }
        }
    }
}
