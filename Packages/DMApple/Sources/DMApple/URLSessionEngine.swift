import DMCore
import Foundation

/// Built-in engine on a background URLSession: keeps downloading while the app is suspended.
/// Each entry is one URLSessionDownloadTask whose `taskDescription` is "<taskID>|<entryID>".
/// The entry id is what counts: a download started before an update may name a task id that no
/// longer holds the entry (old saved tasks were split into groups), so callbacks look the owner up
/// (`current(_:)`) and pausing or cancelling matches downloads by entry.
public final class URLSessionEngine: NSObject, WebFileEngine, @unchecked Sendable {
    public nonisolated let ref = EngineRef.http
    /// Set by the app delegate when iOS relaunches the app for this session's events.
    @MainActor public var backgroundCompletionHandler: (() -> Void)?

    let store: TaskStore
    let layout: StorageLayout
    var session: URLSession!
    private let lock = NSLock()
    private var pausing = Set<UUID>()        // entries we cancelled to pause
    private var httpFailures = [UUID: Int]() // entries whose response was an HTTP error
    /// Responses the web area's proxy took over, by entry (`adopt`, plan section 10 takeover by the proxy).
    @MainActor var adopted: [UUID: AdoptedTransfer] = [:]
    /// Taken-over entries the user paused (their transfer ends with an error that is not a failure).
    @MainActor var pausingAdopted = Set<UUID>()
    /// Entries that are paused, while their download still ends, and those of them that are to go on right after.
    @MainActor private var ending = Set<UUID>(), startWhenEnded = Set<UUID>()
    /// The entries the system went on with while there was no app, and which nobody has started since; nil until it has said so.
    @MainActor private var live: Set<UUID>?
    /// What was started before that.
    @MainActor private var early: [(task: UUID, entry: UUID)] = []
    /// Downloads started before there was a task for them (`provisional`, plan section 10 background route).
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
        join()
    }

    // MARK: Control

    /// `Cookie` headers the coordinator read for `cookies: "jar"` files (plan section 9); memory only,
    /// used when the file's download is created.
    @MainActor private var cookieHeaders: [UUID: String] = [:]

    /// Reads what is played before it is there (`origin`); set by the app.
    @MainActor public var transport: (any HTTPTransport)?
    /// The files that are played, by task: their ranks.
    @MainActor private var wanted: [UUID: [UUID: Int]] = [:]
    /// How many files of one task download at once; 0: all.
    @MainActor private var filesAtOnce = 0
    /// Files that wait for others of their task, by task.
    @MainActor private var waiting: [UUID: Set<UUID>] = [:]
    @MainActor private var pumping: Set<UUID> = []
    /// The headers of files that are being downloaded, for `origin`.
    @MainActor private var sentCookies: [UUID: String] = [:]

    @MainActor public var playsUnfinished: Bool { transport != nil }

    @MainActor
    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        wanted[taskID] = files.isEmpty ? nil : Dictionary(files.map { ($0.entry, $0.rank) }) { $1 }
        let entries = Set(store.task(taskID)?.entries.map(\.id) ?? []), wanted = wanted[taskID] ?? [:]
        session.getAllTasks { [weak self] tasks in
            for task in tasks {
                guard let entry = self?.ids(task)?.entry, entries.contains(entry) else { continue }
                task.priority = Self.priority(wanted[entry])
            }
        }
        pump(taskID)
    }

    @MainActor
    public func limit(files: Int) {
        filesAtOnce = files
        Array(waiting.keys).forEach(pump)
    }

    /// Files that begin as soon as there is room among those of their task.
    @MainActor
    private func enqueue(_ taskID: UUID, _ entries: [TaskEntry]) {
        guard !entries.isEmpty else { return }
        let ids = Set(entries.map(\.id))
        store.update(taskID) { task in
            for i in task.entries.indices where ids.contains(task.entries[i].id) {
                task.entries[i].state = .queued
                task.entries[i].error = nil
            }
        }
        waiting[taskID, default: []].formUnion(ids)
        pump(taskID)
    }

    /// Begins the files that wait while the task has room: what plays first (at once), then as they are listed.
    @MainActor
    private func pump(_ taskID: UUID) {
        guard let line = waiting[taskID], pumping.insert(taskID).inserted else { return }
        defer {
            pumping.remove(taskID)
            if waiting[taskID]?.isEmpty == true { waiting[taskID] = nil }
        }
        guard let task = store.task(taskID), owns(taskID) else { return waiting[taskID] = [] }
        let ranks = wanted[taskID] ?? [:]
        func isBusy(_ entry: TaskEntry) -> Bool { [.downloading, .queued].contains(entry.state) }
        var busy = task.entries.filter { !line.contains($0.id) && isBusy($0) }.count
        let next = task.entries.filter { line.contains($0.id) }.enumerated().sorted {
            (ranks[$0.element.id] ?? .max, $0.offset) < (ranks[$1.element.id] ?? .max, $1.offset)
        }
        for (_, entry) in next {
            guard filesAtOnce <= 0 || busy < filesAtOnce || ranks[entry.id] == 1 else { return }
            waiting[taskID]?.remove(entry.id)
            begin(task, entry)
            if store.task(taskID)?.entries.first(where: { $0.id == entry.id }).map(isBusy) == true { busy += 1 }
        }
    }

    /// One of the task's files is through: the next one may begin.
    @MainActor
    func settled(_ taskID: UUID) { pump(taskID) }

    private static func priority(_ rank: Int?) -> Float { rank == 1 ? 1 : rank == 2 ? URLSessionTask.highPriority : URLSessionTask.defaultPriority }

    /// The system keeps a file to itself until it is finished, so what is played is read from the server. One that was
    /// taken over is written by the app.
    @MainActor
    public func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart? {
        let partial = partialFile(of: entryID)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value, size > offset else { return nil }
        return ReadablePart(file: partial, bytes: size - offset)
    }

    @MainActor
    public func origin(_ taskID: UUID, _ entryID: UUID) -> FileOrigin? {
        guard let transport, let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { return nil }
        return .of(entry.request, cookie: sentCookies[entryID], policy: task.policy, transport: transport)
    }

    /// Files are placed under the names the store has at the end.
    @MainActor public var handles: Set<EngineAbility> { [.leaveOut, .rename, .again] }

    @MainActor public func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange { .app }

    @MainActor
    public func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange {
        waiting[taskID]?.subtract(entryIDs)
        drop(entryIDs)
        // They leave the list after this.
        onMain { [weak self] in self?.settled(taskID) }
        return .app
    }

    /// Ends the downloads of these files, and what there is of them goes.
    @MainActor
    private func drop(_ entryIDs: Set<UUID>) {
        for id in entryIDs {
            try? FileManager.default.removeItem(at: layout.resumeDataFile(for: id))
            if let transfer = adopted.removeValue(forKey: id) { transfer.cancel() }
            removePartial(of: id)
            sentCookies[id] = nil
        }
        session.getAllTasks { [weak self] tasks in
            for task in tasks where self?.ids(task).map({ entryIDs.contains($0.entry) }) == true { task.cancel() }
        }
    }

    @MainActor func takeCookieHeader(for entryID: UUID) -> String? { cookieHeaders.removeValue(forKey: entryID) }

    @MainActor
    public func start(_ message: EngineStart) {
        for (entry, header) in message.cookieHeaders { (cookieHeaders[entry], sentCookies[entry]) = (header, header) }
        if let response = message.handle as? ArrivingResponse, let entry = store.task(message.taskID)?.entries.first {
            store.updateEntry(task: message.taskID, entry: entry.id) { $0.state = .downloading; $0.error = nil }
            if (try? response.arrive(in: self, taskID: message.taskID, entryID: entry.id)) != nil { return }
            // No room for it: the request goes out again.
            store.updateEntry(task: message.taskID, entry: entry.id) { $0.state = .queued }
        }
        start(message.taskID)
    }

    @MainActor
    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        let entries = task.entries.filter { $0.state != .downloading && $0.state.isToDo }
        let still = Set(entries.map(\.id)).intersection(ending)
        startWhenEnded.formUnion(still)
        store.update(taskID) { task in
            for i in task.entries.indices where still.contains(task.entries[i].id) { (task.entries[i].state, task.entries[i].error) = (.queued, nil) }
        }
        enqueue(taskID, entries.filter { !still.contains($0.id) })
    }

    /// The download of a paused entry is over, and what it had is kept.
    @MainActor
    func ended(_ taskID: UUID, _ entryID: UUID) {
        ending.remove(entryID)
        guard startWhenEnded.remove(entryID) != nil else { return }
        enqueue(taskID, store.task(taskID)?.entries.filter { $0.id == entryID && $0.state == .queued } ?? [])
    }

    /// A changed descriptor (plan section 7): files added to a running folder task start at once.
    /// A task that is not running starts them when the coordinator starts it.
    @MainActor
    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard case .descriptor = message, let task = store.task(taskID),
              task.entries.contains(where: { $0.state == .downloading }) else { return }
        enqueue(taskID, task.entries.filter { $0.state == .queued })
    }

    @MainActor
    public func pause(_ taskID: UUID) {
        let entries = store.task(taskID)?.entries ?? [], entryIDs = Set(entries.map(\.id))
        waiting[taskID] = nil
        startWhenEnded.subtract(entryIDs)
        let going = Set(entries.filter { $0.state == .downloading }.map(\.id))
        ending.formUnion(going)
        // At once: the app may end before the downloads have, and they would go on after the next launch.
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading].contains(task.entries[i].state) {
                task.entries[i].state = .paused
            }
        }
        for id in entryIDs {
            guard let transfer = adopted[id] else { continue }
            pausingAdopted.insert(id)
            transfer.cancel()
        }
        let own = going.subtracting(adopted.keys)
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            let gone = own.subtracting(tasks.compactMap { self.ids($0)?.entry })
            self.onMain { gone.forEach { self.ended(taskID, $0) } }
            for case let download as URLSessionDownloadTask in tasks {
                guard let ids = self.ids(download), entryIDs.contains(ids.entry) else { continue }
                self.lock.withLock { _ = self.pausing.insert(ids.entry) }
                download.cancel(byProducingResumeData: { data in
                    if let data { try? self.writeResumeData(data, for: ids.entry) }
                    self.onMain { self.ended(taskID, ids.entry) }
                })
            }
        }
    }

    @MainActor
    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        let task = store.task(taskID)
        if deleteFiles, let task { layout.removeFiles(of: task) }
        store.remove(taskID)
        (wanted[taskID], waiting[taskID]) = (nil, nil)
        drop(Set(task?.entries.map(\.id) ?? []))
    }

    // MARK: Internals

    @MainActor
    private func begin(_ task: DownloadTask, _ entry: TaskEntry) {
        guard !entry.request.isBlob else {
            return fail((task.id, entry.id), L("This file has to be made by the plug-in and can't be downloaded with URLSession"))
        }
        // The system connects, and follows redirects, by itself: the firewall is asked once, here.
        // Queued while a name is looked up, so that pausing and removing work as before.
        var looking = false
        Firewall.shared.beforeStart(entry.request.url, within: task.policy, go: { [weak self] in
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
        settled(ids.task)
    }

    @MainActor
    func startEntry(task: DownloadTask, entry: TaskEntry) {
        // Its body is coming already: taken over from the proxy, or a provisional download it became.
        guard adopted[entry.id] == nil, !attachments.holds(entry: entry.id) else { return }
        guard live != nil else {
            if !early.contains(where: { $0.entry == entry.id }) { early.append((task.id, entry.id)) }
            return
        }
        if live?.remove(entry.id) != nil {
            return store.updateEntry(task: task.id, entry: entry.id) { ($0.state, $0.error) = (.downloading, nil) }
        }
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
        download.priority = Self.priority(wanted[task.id]?[entry.id])
        store.updateEntry(task: task.id, entry: entry.id) {
            $0.state = .downloading
            $0.error = nil
        }
        download.resume()
    }

    /// What the system went on with while there was no app. What the app has started again by now (`TaskCoordinator`) goes on as it is; all
    /// else stops, and what there is of it is kept: it waits for a slot, was paused as the app ended, or is gone.
    @MainActor
    func join() {
        session.getAllTasks { [weak self] tasks in
            self?.onMain {
                guard let self else { return }
                var live = Set<UUID>()
                for case let download as URLSessionDownloadTask in tasks {
                    guard let ids = self.ids(download) else { continue }
                    guard !self.isAtWork(ids.entry) else { live.insert(ids.entry); continue }
                    self.lock.withLock { _ = self.pausing.insert(ids.entry) }
                    self.ending.insert(ids.entry)
                    download.cancel(byProducingResumeData: { [weak self] data in
                        self?.onMain {
                            guard let self else { return }
                            let ids = self.current(ids)
                            if let data, self.owns(ids.task) { try? self.writeResumeData(data, for: ids.entry) }
                            self.ended(ids.task, ids.entry)
                        }
                    })
                }
                self.live = live
                for (taskID, entryID) in self.early {
                    guard self.isAtWork(entryID), let task = self.store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { continue }
                    self.startEntry(task: task, entry: entry)
                }
                self.early = []
            }
        }
    }

    @MainActor
    private func isAtWork(_ entryID: UUID) -> Bool {
        guard let task = store.taskID(holding: entryID).flatMap({ store.task($0) }), owns(task.id), !task.isWaitingInQueue else { return false }
        return task.entries.contains { $0.id == entryID && [.downloading, .queued].contains($0.state) }
    }

    /// The user closed the app, and the system ended its downloads with it. One that was at work tries again, from where it was;
    /// it may have begun from the start by now.
    @MainActor
    private func wentWithTheApp(_ ids: (task: UUID, entry: UUID)) {
        guard isAtWork(ids.entry) else { return }
        live?.remove(ids.entry)
        let hasMore = FileManager.default.fileExists(atPath: layout.resumeDataFile(for: ids.entry).path)
        session.getAllTasks { [weak self] tasks in
            let anew = tasks.filter { self?.ids($0)?.entry == ids.entry && $0.state == .running }
            guard hasMore || anew.isEmpty else { return }
            anew.forEach { $0.cancel() }
            self?.onMain {
                guard let self, self.isAtWork(ids.entry), let task = self.store.task(ids.task) else { return }
                self.enqueue(ids.task, task.entries.filter { $0.id == ids.entry && [.downloading, .queued].contains($0.state) })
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
            // (The last word of a download that was stopped, while the next one of the file waits for its end.)
            let isWaiting = store.task(ids.task)?.isWaitingInQueue == true || self.ending.contains(ids.entry)
            store.updateEntry(task: ids.task, entry: ids.entry) {
                $0.receivedBytes = offset + totalBytesWritten
                if totalBytesExpectedToWrite > 0 { $0.expectedBytes = offset + totalBytesExpectedToWrite }
                if $0.state == .queued, !isWaiting { $0.state = .downloading }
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
                try FileManager.default.takeDownload(location, to: staged)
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
            self.settled(ids.task)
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
                self.settled(current.task)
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
                self.wentWithTheApp(self.current(ids))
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

extension FileManager {
    /// Takes the file a session downloaded. Only its user could read it; on a Mac it goes where every other file may be read.
    func takeDownload(_ location: URL, to staged: URL) throws {
        try moveItem(at: location, to: staged)
        try? setAttributes([.posixPermissions: 0o644], ofItemAtPath: staged.path)
    }
}
