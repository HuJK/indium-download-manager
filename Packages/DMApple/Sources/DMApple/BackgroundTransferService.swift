import DMCore
import Foundation

/// Delegated transfers on their own background URLSession: they keep going while the app is
/// suspended, and iOS relaunches the app when they finish, so a plugin's engine can be stopped while
/// it only waits and started again with the results (plan section 5). Each download task's
/// `taskDescription` is the transfer id; the ledger keeps the rest.
public final class BackgroundTransferService: NSObject, TransferService, @unchecked Sendable {
    @MainActor public var onEvent: ((UUID, TransferEvent) -> Void)?
    @MainActor public var resolveDestination: ((TransferJob) -> URL?)?
    @MainActor public var resolvePolicy: ((TransferJob) -> NetworkPolicy?)?
    /// Set by the app delegate when iOS relaunches the app for this session's events.
    @MainActor public var backgroundCompletionHandler: (() -> Void)?
    @MainActor public let ledger: TransferLedger

    var session: URLSession!
    private let stagingDir: URL
    private let lock = NSLock()
    private var cancelling = Set<UUID>()
    /// Tasks that were started since the app began.
    @MainActor private var started = Set<UUID>()
    /// Transfers the system went on with while there was no app; nil until it has said so.
    @MainActor private var live: Set<UUID>?
    /// Transfers that were made before that.
    @MainActor private var fresh = Set<UUID>()

    /// - Parameters:
    ///   - background: false gives a default session (tests).
    @MainActor
    public init(ledger: TransferLedger, identifier: String, stagingDir: URL, background: Bool = true,
                configure: ((URLSessionConfiguration) -> Void)? = nil) {
        self.ledger = ledger
        self.stagingDir = stagingDir
        super.init()
        let config = background ? URLSessionConfiguration.background(withIdentifier: identifier) : .default
        if background {
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
        }
        // Requests carry their cookies as a header (cookies: "jar" is resolved when the engine starts).
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = 4
        configure?(config)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        join()
    }

    // MARK: TransferService

    @MainActor
    public func start(_ job: TransferJob) {
        ledger.add(job)
        // (Not known to the session yet, and none of those from before.)
        if live == nil { fresh.insert(job.id) }
        launch(job)
    }

    @MainActor
    public func cancel(_ id: UUID) {
        lock.withLock { _ = cancelling.insert(id) }
        ledger.update(id) { if $0.phase == .running { $0.phase = .cancelled } }
        try? FileManager.default.removeItem(at: resumeFile(id))
        session.getAllTasks { tasks in
            for task in tasks where task.taskDescription == id.uuidString { task.cancel() }
        }
    }

    @MainActor
    public func cancelAll(taskID: UUID) {
        let jobs = ledger.jobs(taskID: taskID)
        for job in jobs { cancel(job.id) }
        for job in jobs { ledger.remove(job.id) }
    }

    @MainActor public func statuses(taskID: UUID) -> [TransferStatus] { ledger.statuses(taskID: taskID) }

    @MainActor public func forget(taskID: UUID) { ledger.forget(taskID: taskID) }

    // MARK: Running

    @MainActor
    private func launch(_ job: TransferJob) {
        // The system connects, and follows redirects, by itself: the firewall is asked once, here.
        Firewall.shared.beforeStart(job.sentRequest.url, within: resolvePolicy?(job), go: { [weak self] in
            guard self?.ledger.records[job.id]?.status.phase == .running else { return }
            self?.send(job)
        }, refuse: { [weak self] in
            if self?.ledger.records[job.id]?.status.phase == .running { self?.fail(job.id, $0) }
        })
    }

    @MainActor
    private func send(_ job: TransferJob) {
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resumeFile(job.id)) {
            task = session.downloadTask(withResumeData: data)
            try? FileManager.default.removeItem(at: resumeFile(job.id))
        } else {
            let sent = job.sentRequest
            var request = URLRequest(url: sent.url)
            request.httpMethod = sent.method
            for (name, value) in sent.headers { request.setValue(value, forHTTPHeaderField: name) }
            if let body = sent.body { request.httpBody = Data(body.utf8) }
            task = session.downloadTask(with: request)
        }
        task.taskDescription = job.id.uuidString
        // The system has few connections to one server, and does not begin with whoever came first.
        if job.isUrgent { task.priority = URLSessionTask.highPriority }
        task.resume()
    }

    @MainActor
    public func resume(taskID: UUID) {
        guard started.insert(taskID).inserted, live != nil else { return }
        goOn(taskID)
    }

    /// What the ledger says is under way, and the session no longer has (the app was ended, or the system dropped it), begins again, from its
    /// resume data when there is some.
    @MainActor
    private func goOn(_ taskID: UUID) {
        for job in ledger.jobs(taskID: taskID) where ledger.records[job.id]?.status.phase == .running && live?.remove(job.id) == nil && !fresh.contains(job.id) { launch(job) }
    }

    /// What the system went on with while there was no app goes on if its task has been started again by now. All else stops, and what there is
    /// of it is kept for when the task starts (`resume`).
    @MainActor
    func join() {
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.live = []
                for case let download as URLSessionDownloadTask in tasks {
                    guard let id = self.id(of: download), !self.fresh.contains(id) else { continue }
                    guard self.ledger.records[id].map({ !self.started.contains($0.job.taskID) }) ?? true else { self.live?.insert(id); continue }
                    _ = self.lock.withLock { self.cancelling.insert(id) }
                    let file = self.resumeFile(id)
                    download.cancel(byProducingResumeData: {
                        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? $0?.write(to: file)
                    })
                }
                self.started.forEach(self.goOn)
            }
        }
    }

    private nonisolated func resumeFile(_ id: UUID) -> URL {
        stagingDir.appendingPathComponent("transfer-\(id.uuidString).resume")
    }

    private nonisolated func id(of task: URLSessionTask) -> UUID? { task.taskDescription.flatMap(UUID.init(uuidString:)) }

    @MainActor
    private func fail(_ id: UUID, _ message: String) {
        guard let record = ledger.records[id] else { return }
        ledger.update(id) {
            $0.phase = .failed
            $0.error = message
        }
        onEvent?(record.job.taskID, .failed(id: id, file: record.job.file, message: message))
    }
}

extension BackgroundTransferService: URLSessionDownloadDelegate {
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = id(of: downloadTask) else { return }
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        Task { @MainActor in
            guard let record = self.ledger.records[id], record.status.phase == .running else { return }
            self.ledger.update(id, save: false) {
                $0.receivedBytes = totalBytesWritten
                if let expected { $0.expectedBytes = expected }
            }
            self.onEvent?(record.job.taskID, .progress(id: id, received: totalBytesWritten, expected: expected))
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = id(of: downloadTask) else { return }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            let status = http.statusCode
            Task { @MainActor in self.fail(id, "HTTP \(status)") }
            return
        }
        // The file at `location` is gone once this returns: move it first, then finish on the main actor.
        let staged = stagingDir.appendingPathComponent("transfer-\(id.uuidString).done")
        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.takeDownload(location, to: staged)
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in self.fail(id, message) }
            return
        }
        Task { @MainActor in
            guard let record = self.ledger.records[id] else { try? FileManager.default.removeItem(at: staged); return }
            do {
                try TransferFiles.place(staged, for: record.job, at: self.resolveDestination?(record.job) ?? record.job.destination,
                                        ledger: self.ledger)
                self.onEvent?(record.job.taskID, .finished(id: id, file: record.job.file))
            } catch {
                self.fail(id, error.localizedDescription)
            }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = id(of: task) else { return }
        let cancelled = lock.withLock { cancelling.remove(id) != nil }
        if cancelled { return }
        if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            try? data.write(to: resumeFile(id))
        }
        let message = error.localizedDescription
        Task { @MainActor in self.fail(id, message) }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.ledger.save()
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}
