import DMCore
import Foundation

/// Built-in engine on a background URLSession: keeps downloading while the app is suspended.
/// Each entry is one URLSessionDownloadTask whose `taskDescription` is "<taskID>|<entryID>".
/// The entry id is what counts: a download started before an update may name a task id that no
/// longer holds the entry (old saved tasks were split into groups), so callbacks look the owner up
/// (`current(_:)`) and pausing or cancelling matches downloads by entry.
public final class URLSessionEngine: NSObject, DownloadEngine, @unchecked Sendable {
    public nonisolated let ref = EngineRef.http
    /// Set by the app delegate when iOS relaunches the app for this session's events.
    @MainActor public var backgroundCompletionHandler: (() -> Void)?

    let store: TaskStore
    let layout: StorageLayout
    var session: URLSession!
    private let lock = NSLock()
    private var pausing = Set<UUID>()        // entries we cancelled to pause
    private var httpFailures = [UUID: Int]() // entries whose response was an HTTP error
    /// Responses the web area's proxy took over, by entry (`adopt`, plan section 10 代理接手).
    @MainActor var adopted: [UUID: AdoptedTransfer] = [:]
    /// Taken-over entries the user paused (their transfer ends with an error that is not a failure).
    @MainActor var pausingAdopted = Set<UUID>()
    /// Downloads started before there was a task for them (`provisional`, plan section 10 背景路線).
    @MainActor var provisionals: [UUID: ProvisionalDownload] = [:]
    /// Which entry a provisional download became (`attach`), kept on disk for a relaunch.
    let attachments: ProvisionalAttachments

    /// - Parameters:
    ///   - background: false gives a default session (tests, previews).
    ///   - configure: last-chance tweaks to the session configuration (tests install URLProtocol stubs).
    @MainActor
    public init(store: TaskStore, layout: StorageLayout, identifier: String, background: Bool = true,
                configure: ((URLSessionConfiguration) -> Void)? = nil) {
        self.store = store
        self.layout = layout
        attachments = ProvisionalAttachments(file: layout.supportRoot.appendingPathComponent("provisional-downloads.json"))
        super.init()
        let config = background ? URLSessionConfiguration.background(withIdentifier: identifier) : .default
        if background {
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
        }
        // Plugins pass cookies explicitly as a Cookie header; never mix in a shared cookie jar.
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = 4
        configure?(config)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        reconcile()
    }

    // MARK: Control

    /// `Cookie` headers the coordinator read for `cookies: "jar"` files (plan section 9); memory only,
    /// used when the file's download is created.
    @MainActor private var cookieHeaders: [UUID: String] = [:]

    @MainActor func takeCookieHeader(for entryID: UUID) -> String? { cookieHeaders.removeValue(forKey: entryID) }

    @MainActor
    public func start(_ message: EngineStart) {
        for (entry, header) in message.cookieHeaders { cookieHeaders[entry] = header }
        start(message.taskID)
    }

    @MainActor
    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        for entry in task.entries where [.queued, .failed, .paused, .needsForeground, .needsUser].contains(entry.state) {
            begin(task, entry)
        }
    }

    /// A changed descriptor (plan section 7): files added to a running folder task start at once.
    /// A task that is not running starts them when the coordinator starts it.
    @MainActor
    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard case .descriptor = message, let task = store.task(taskID),
              task.entries.contains(where: { $0.state == .downloading }) else { return }
        for entry in task.entries where entry.state == .queued { begin(task, entry) }
    }

    @MainActor
    public func pause(_ taskID: UUID) {
        let entryIDs = Set(store.task(taskID)?.entries.map(\.id) ?? [])
        store.update(taskID) { task in
            for i in task.entries.indices where task.entries[i].state == .queued {
                task.entries[i].state = .paused
            }
        }
        for id in entryIDs {
            guard let transfer = adopted[id] else { continue }
            pausingAdopted.insert(id)
            transfer.cancel()
        }
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            for case let download as URLSessionDownloadTask in tasks {
                guard let ids = self.ids(download), entryIDs.contains(ids.entry) else { continue }
                self.lock.withLock { _ = self.pausing.insert(ids.entry) }
                download.cancel(byProducingResumeData: { data in
                    if let data { try? self.writeResumeData(data, for: ids.entry) }
                    self.onMain {
                        self.store.updateEntry(task: taskID, entry: ids.entry) { $0.state = .paused }
                    }
                })
            }
        }
    }

    @MainActor
    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        let entryIDs = Set(store.task(taskID)?.entries.map(\.id) ?? [])
        if let task = store.task(taskID) {
            for entry in task.entries {
                try? FileManager.default.removeItem(at: layout.resumeDataFile(for: entry.id))
                if let transfer = adopted.removeValue(forKey: entry.id) { transfer.cancel() }
                removePartial(of: entry.id)
            }
            if deleteFiles { removeFiles(of: task) }
        }
        store.remove(taskID)
        session.getAllTasks { [weak self] tasks in
            for task in tasks where self?.ids(task).map({ entryIDs.contains($0.entry) }) == true { task.cancel() }
        }
    }

    // MARK: Internals

    @MainActor
    private func begin(_ task: DownloadTask, _ entry: TaskEntry) {
        if entry.request.isBlob {
            store.updateEntry(task: task.id, entry: entry.id) {
                $0.state = .failed
                $0.error = "這個檔案要由插件產生，無法用 URLSession 下載"
            }
            return
        }
        // The system connects, and follows redirects, by itself: the firewall is asked once, here.
        // Queued while a name is looked up, so that pausing and removing work as before.
        var looking = false
        Firewall.shared.beforeStart(entry.request.url, go: { [weak self] in
            guard let self else { return }
            guard looking else { return self.startEntry(task: task, entry: entry) }
            guard self.owns(task.id), let now = self.store.task(task.id),
                  let waiting = now.entries.first(where: { $0.id == entry.id }), waiting.state == .queued else { return }
            self.startEntry(task: now, entry: waiting)
        }, wait: {
            looking = true
            store.updateEntry(task: task.id, entry: entry.id) {
                $0.state = .queued
                $0.error = nil
            }
        }, refuse: { [weak self] in self?.fail((task.id, entry.id), $0) })
    }

    /// False once the task moved to another engine; late callbacks for it are ignored.
    @MainActor
    func owns(_ taskID: UUID) -> Bool {
        store.task(taskID)?.engine.id == ref.id
    }

    /// The ids a download's description names, with the task that holds the entry now.
    @MainActor
    func current(_ ids: (task: UUID, entry: UUID)) -> (task: UUID, entry: UUID) {
        (store.taskID(holding: ids.entry, hint: ids.task) ?? ids.task, ids.entry)
    }

    @MainActor
    func fail(_ described: (task: UUID, entry: UUID), _ message: String) {
        let ids = current(described)
        store.updateEntry(task: ids.task, entry: ids.entry) {
            $0.state = .failed
            $0.error = message
        }
    }

    @MainActor
    func startEntry(task: DownloadTask, entry: TaskEntry) {
        // Its body is coming already: taken over from the proxy, or a provisional download it became.
        guard adopted[entry.id] == nil, !attachments.holds(entry: entry.id) else { return }
        if let partial = partialInfo(of: entry.id) {
            return continuePartial(task: task, entry: entry, partial)
        }
        let resumeFile = layout.resumeDataFile(for: entry.id)
        let download: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resumeFile) {
            download = session.downloadTask(withResumeData: data)
            try? FileManager.default.removeItem(at: resumeFile)
        } else {
            var request = entry.request
            if let cookie = cookieHeaders.removeValue(forKey: entry.id) { request.headers["Cookie"] = cookie }
            download = session.downloadTask(with: Self.urlRequest(request))
        }
        download.taskDescription = "\(task.id.uuidString)|\(entry.id.uuidString)"
        store.updateEntry(task: task.id, entry: entry.id) {
            $0.state = .downloading
            $0.error = nil
        }
        download.resume()
    }

    /// After a relaunch, entries that were running when the app last stopped but have no live
    /// URLSession task are restarted (from resume data when there is some). Only entries that were
    /// already "downloading" at launch are considered, so a download the user starts meanwhile is safe.
    @MainActor
    private func reconcile() {
        var candidates = Set<UUID>()
        for task in store.tasks where task.engine.id == ref.id {
            for entry in task.entries where entry.state == .downloading { candidates.insert(entry.id) }
        }
        guard !candidates.isEmpty else { return }
        session.getAllTasks { [weak self] tasks in
            let live = Set(tasks.compactMap { self?.ids($0)?.entry })
            self?.onMain {
                guard let self else { return }
                for task in self.store.tasks where task.engine.id == self.ref.id {
                    for entry in task.entries where entry.state == .downloading
                        && candidates.contains(entry.id) && !live.contains(entry.id) {
                        self.begin(task, entry)
                    }
                }
            }
        }
    }

    static func urlRequest(_ request: TaskRequest) -> URLRequest {
        var r = URLRequest(url: request.url)
        r.httpMethod = request.method
        for (name, value) in request.headers { r.setValue(value, forHTTPHeaderField: name) }
        if let body = request.body { r.httpBody = Data(body.utf8) }
        return r
    }

    /// The task and entry a download is for: its description, or the entry a provisional download
    /// became. Nil for a provisional download no task holds yet.
    func ids(_ task: URLSessionTask) -> (task: UUID, entry: UUID)? {
        if let ids = Self.parse(task) { return ids }
        guard let id = Self.provisionalID(task) else { return nil }
        return attachments.get(id)
    }

    /// "<task>|<entry>", or "<task>|<entry>|<offset>" for the rest of a taken-over file.
    static func parse(_ task: URLSessionTask) -> (task: UUID, entry: UUID)? {
        guard let parts = task.taskDescription?.split(separator: "|"), parts.count == 2 || parts.count == 3,
              let t = UUID(uuidString: String(parts[0])), let e = UUID(uuidString: String(parts[1]))
        else { return nil }
        return (t, e)
    }

    private func writeResumeData(_ data: Data, for entryID: UUID) throws {
        try FileManager.default.createDirectory(at: layout.resumeDataDir, withIntermediateDirectories: true)
        try data.write(to: layout.resumeDataFile(for: entryID), options: .atomic)
    }

    @MainActor
    private func removeFiles(of task: DownloadTask) {
        if task.kind == .folder, let folder = task.folderName {
            try? FileManager.default.removeItem(at: layout.directory(task.directory).appendingPathComponent(folder))
        } else {
            for case let saved? in task.entries.map(\.savedPath) {
                try? FileManager.default.removeItem(at: layout.downloadsRoot.appendingPathComponent(saved))
            }
        }
    }

    /// Delegate callbacks run on a serial queue; hop to the main actor in arrival order.
    func onMain(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(work) }
    }

}

extension URLSessionEngine: URLSessionDownloadDelegate {
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        guard let described = ids(downloadTask) else {
            return provisionalProgress(downloadTask, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
        let offset = Self.offset(downloadTask)
        onMain { [weak self, store] in
            guard let self else { return }
            let ids = self.current(described)
            guard self.owns(ids.task) else { return }
            store.updateEntry(task: ids.task, entry: ids.entry) {
                $0.receivedBytes = offset + totalBytesWritten
                if totalBytesExpectedToWrite > 0 { $0.expectedBytes = offset + totalBytesExpectedToWrite }
                if $0.state != .downloading { $0.state = .downloading }
            }
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        guard let ids = ids(downloadTask) else { return provisionalFinished(downloadTask, location: location) }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            lock.withLock { httpFailures[ids.entry] = http.statusCode }
            return
        }
        // The file at `location` is deleted when this method returns: move it now.
        var staged = layout.stagingDir.appendingPathComponent("\(ids.entry.uuidString)-\(downloadTask.taskIdentifier)")
        do {
            try FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
            if downloadTask.taskDescription?.split(separator: "|").count == 3 {
                // The rest of a taken-over file: 206 continues the partial, 200 is the whole file.
                staged = try finishPartial(ids.entry, rest: location,
                                           continued: (downloadTask.response as? HTTPURLResponse)?.statusCode == 206)
            } else {
                try? FileManager.default.removeItem(at: staged)
                try FileManager.default.moveItem(at: location, to: staged)
            }
        } catch {
            onMain { [weak self] in self?.fail(ids, error.localizedDescription) }
            return
        }
        let suggested = downloadTask.response?.suggestedFilename
        onMain { [weak self] in
            guard let self, self.owns(self.current(ids).task) else {
                try? FileManager.default.removeItem(at: staged) // finished just as the task moved
                return
            }
            let ids = self.current(ids)
            self.store.placeFinishedFile(taskID: ids.task, entryID: ids.entry, staged: staged,
                                         suggestedName: suggested, layout: self.layout)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ids = ids(task) else { return provisionalEnded(task, error: error) }
        // A provisional download that became this entry is the entry's own from now on.
        if let id = Self.provisionalID(task) { attachments.remove(id) }
        let (wasPausing, httpStatus) = lock.withLock {
            (pausing.remove(ids.entry) != nil, httpFailures.removeValue(forKey: ids.entry))
        }
        if let httpStatus {
            onMain { [weak self] in
                guard let self else { return }
                let current = self.current(ids)
                self.store.recordHTTPFailure(task: current.task, entry: current.entry, status: httpStatus)
            }
            return
        }
        guard let error = error as NSError? else { return }
        if wasPausing { return } // pause() records the state and resume data
        if let data = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            try? writeResumeData(data, for: ids.entry)
        }
        let forceQuit = (error.userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int)
            == NSURLErrorCancelledReasonUserForceQuitApplication
        onMain { [weak self] in
            guard let self else { return }
            if forceQuit {
                self.store.updateEntry(task: self.current(ids).task, entry: ids.entry) { $0.state = .paused }
            } else if error.code != NSURLErrorCancelled {
                self.fail(ids, error.localizedDescription)
            }
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        onMain { [weak self] in
            self?.backgroundCompletionHandler?()
            self?.backgroundCompletionHandler = nil
        }
    }
}
