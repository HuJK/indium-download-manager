import Foundation

/// Built-in download engine on the HTTP client port: `builtin/http` on Android, Windows and Linux, where
/// it runs on libcurl. Apple builds run `builtin/http` on `URLSessionEngine` instead, whose downloads
/// continue while the app is suspended. Both have the same error texts, so plugins see no difference (docs/architecture-next.md, 「HTTP 引擎」).
///
/// Each entry downloads into `<staging>/<entry>.part`. When the server names a validator (a strong
/// ETag or Last-Modified), it goes into the entry's resume file, and the next start continues with
/// `Range` and `If-Range`. A server that ignores them sends the whole file, which starts over. Entries
/// that were downloading when the process ended start again (and resume) at the next launch.
@MainActor
public final class HTTPDownloadEngine: DownloadEngine {
    public nonisolated let ref: EngineRef
    /// Same limit as URLSession.
    public nonisolated static let maxRedirects = 16

    private let store: TaskStore
    private let layout: StorageLayout
    private let transport: any HTTPTransport
    private let maxPerHost: Int
    private let timeout: TimeInterval

    private struct Run {
        let token = UUID()
        let taskID: UUID
        let host: String
        var work: Task<Void, Never>?
    }

    /// Downloads in progress, by entry id.
    private var running: [UUID: Run] = [:]
    /// Entries waiting for a connection slot on their host, oldest first.
    private var waiting: [(taskID: UUID, entryID: UUID)] = []
    /// `Cookie` headers the coordinator read for `cookies: "jar"` files at their last start; memory only.
    private var cookieHeaders: [UUID: String] = [:]
    /// Downloads that were stopped but may still be closing their file, by entry id. A new run of the
    /// entry, or removing its partial file, waits for them.
    private var stopping: [UUID: Task<Void, Never>] = [:]

    /// - Parameters:
    ///   - ref: the engine id tasks use; `builtin/http`.
    ///   - maxConnectionsPerHost: downloads that run at once against one host; the rest wait.
    ///   - timeout: idle timeout of each request.
    public init(store: TaskStore, layout: StorageLayout, transport: any HTTPTransport,
                ref: EngineRef = .http, maxConnectionsPerHost: Int = 4, timeout: TimeInterval = 60) {
        self.ref = ref
        self.store = store
        self.layout = layout
        self.transport = transport
        self.maxPerHost = max(1, maxConnectionsPerHost)
        self.timeout = timeout
        // After the caller finished setting up, restart what the last process left running.
        Task { @MainActor [weak self] in self?.reconcile() }
    }

    // MARK: Control

    public func start(_ message: EngineStart) {
        for (entry, header) in message.cookieHeaders { cookieHeaders[entry] = header }
        start(message.taskID)
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        for entry in task.entries where [.queued, .failed, .paused, .needsForeground, .needsUser].contains(entry.state)
            && !isActive(entry.id) {
            begin(task, entry)
        }
    }

    /// A changed descriptor (plan section 7): files added to a running folder task start at once.
    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard case .descriptor = message, let task = store.task(taskID),
              task.entries.contains(where: { $0.state == .downloading || isActive($0.id) }) else { return }
        for entry in task.entries where entry.state == .queued && !isActive(entry.id) { begin(task, entry) }
    }

    public func pause(_ taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        let ids = task.entries.map(\.id)
        let stopped = stop(ids, dropPartial: false)
        store.update(taskID) { task in
            for i in task.entries.indices where task.entries[i].state == .queued || stopped.contains(task.entries[i].id) {
                task.entries[i].state = .paused
            }
        }
        pump()
    }

    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        if let task = store.task(taskID) {
            let ids = task.entries.map(\.id)
            stop(ids, dropPartial: true)
            if deleteFiles { removeFiles(of: task) }
        }
        store.remove(taskID)
        pump()
    }

    // MARK: Scheduling

    private func isActive(_ entryID: UUID) -> Bool {
        running[entryID] != nil || waiting.contains { $0.entryID == entryID }
    }

    /// Queues the download.
    private func begin(_ task: DownloadTask, _ entry: TaskEntry) {
        if entry.request.isBlob {
            store.updateEntry(task: task.id, entry: entry.id) {
                $0.state = .failed
                $0.error = "這個檔案要由插件產生，無法直接用 HTTP 下載"
            }
            return
        }
        guard running[entry.id] == nil, !waiting.contains(where: { $0.entryID == entry.id }) else { return }
        store.updateEntry(task: task.id, entry: entry.id) {
            $0.state = .downloading
            $0.error = nil
        }
        waiting.append((task.id, entry.id))
        pump()
    }

    /// Starts waiting downloads while their hosts have free slots.
    private func pump() {
        var busy: [String: Int] = [:]
        for run in running.values { busy[run.host, default: 0] += 1 }
        var index = 0
        while index < waiting.count {
            let (taskID, entryID) = waiting[index]
            guard let entry = store.task(taskID)?.entries.first(where: { $0.id == entryID }),
                  entry.state == .downloading else {
                waiting.remove(at: index)
                continue
            }
            let host = entry.request.url.host ?? ""
            if busy[host, default: 0] >= maxPerHost {
                index += 1
                continue
            }
            waiting.remove(at: index)
            busy[host, default: 0] += 1
            launch(taskID: taskID, entry: entry, host: host)
        }
    }

    private func launch(taskID: UUID, entry: TaskEntry, host: String) {
        var run = Run(taskID: taskID, host: host)
        let token = run.token
        let entryID = entry.id
        var request = entry.request
        if let cookie = cookieHeaders[entryID] { request.headers["Cookie"] = cookie }
        let job = Job(request: request, partial: partialFile(entryID),
                      resumeFile: layout.resumeDataFile(for: entryID), transport: transport, timeout: timeout)
        let previous = stopping[entryID]
        run.work = Task.detached { [weak self] in
            await previous?.value
            let outcome = await job.run { [weak self] received, expected in
                Task { @MainActor [weak self] in self?.progress(taskID, entryID, token, received, expected) }
            }
            await self?.finish(taskID, entryID, token, outcome)
        }
        running[entryID] = run
    }

    /// Stops the given entries' downloads (running or waiting) and returns the ones that were stopped.
    @discardableResult
    private func stop(_ entryIDs: [UUID], dropPartial drop: Bool) -> Set<UUID> {
        let ids = Set(entryIDs)
        var stopped = Set<UUID>()
        waiting.removeAll { item in
            guard ids.contains(item.entryID) else { return false }
            stopped.insert(item.entryID)
            return true
        }
        for id in ids {
            if let run = running.removeValue(forKey: id), let work = run.work {
                work.cancel()
                stopped.insert(id)
                stopping[id] = work
                Task { @MainActor [weak self] in
                    await work.value
                    if self?.stopping[id] == work { self?.stopping[id] = nil }
                }
            }
            if drop { dropPartial(id) }
        }
        return stopped
    }

    // MARK: Results

    private func progress(_ taskID: UUID, _ entryID: UUID, _ token: UUID, _ received: Int64, _ expected: Int64?) {
        guard running[entryID]?.token == token else { return }
        store.updateEntry(task: taskID, entry: entryID) {
            $0.receivedBytes = received
            if let expected { $0.expectedBytes = expected }
        }
    }

    private func finish(_ taskID: UUID, _ entryID: UUID, _ token: UUID, _ outcome: Job.Outcome) {
        guard running[entryID]?.token == token else { return } // paused, cancelled or moved meanwhile
        running[entryID] = nil
        defer { pump() }
        guard store.task(taskID)?.engine.id == ref.id else {
            dropPartial(entryID) // finished just as the task moved
            return
        }
        switch outcome {
        case .finished(let staged, let suggestedName):
            store.placeFinishedFile(taskID: taskID, entryID: entryID, staged: staged,
                                    suggestedName: suggestedName, layout: layout)
        case .failed(let message):
            store.updateEntry(task: taskID, entry: entryID) {
                $0.state = .failed
                $0.error = message
            }
        case .httpStatus(let status):
            store.recordHTTPFailure(task: taskID, entry: entryID, status: status)
        case .cancelled:
            store.updateEntry(task: taskID, entry: entryID) { $0.state = .paused }
        }
    }

    /// Restarts entries that were downloading when the last process ended (they resume from their
    /// partial files).
    private func reconcile() {
        for task in store.tasks where task.engine.id == ref.id {
            for entry in task.entries where entry.state == .downloading && !isActive(entry.id) {
                begin(task, entry)
            }
        }
    }

    // MARK: Files

    private func partialFile(_ entryID: UUID) -> URL {
        layout.stagingDir.appendingPathComponent("\(entryID.uuidString).part")
    }

    /// The partial file and its resume record belong to one request; a changed request starts over.
    /// Waits for a download that is still closing the file.
    private func dropPartial(_ entryID: UUID) {
        let files = [partialFile(entryID), layout.resumeDataFile(for: entryID)]
        let remove = { for file in files { try? FileManager.default.removeItem(at: file) } }
        if let closing = stopping[entryID] {
            Task.detached {
                await closing.value
                remove()
            }
        } else {
            remove()
        }
    }

    private func removeFiles(of task: DownloadTask) {
        if task.kind == .folder, let folder = task.folderName {
            try? FileManager.default.removeItem(at: layout.directory(task.directory).appendingPathComponent(folder))
        } else {
            for case let saved? in task.entries.map(\.savedPath) {
                try? FileManager.default.removeItem(at: layout.downloadsRoot.appendingPathComponent(saved))
            }
        }
    }
}

/// One download of one entry, off the main actor.
struct Job: Sendable {
    enum Outcome: Sendable {
        case finished(staged: URL, suggestedName: String?)
        case failed(String)
        /// The server answered with an error status.
        case httpStatus(Int)
        case cancelled
    }

    /// What the resume file records.
    struct Resume: Codable {
        var url: URL
        var method: String
        /// `If-Range` value: a strong ETag or a Last-Modified date.
        var validator: String
    }

    let request: TaskRequest
    let partial: URL
    let resumeFile: URL
    let transport: any HTTPTransport
    let timeout: TimeInterval

    func run(progress: @escaping @Sendable (Int64, Int64?) -> Void) async -> Outcome {
        do {
            return try await attempt(resume: true, progress: progress)
        } catch is RangeRejected {
            // The server could not continue the partial file: start over once.
            do {
                return try await attempt(resume: false, progress: progress)
            } catch {
                return outcome(for: error)
            }
        } catch {
            return outcome(for: error)
        }
    }

    private struct RangeRejected: Error {}

    private func outcome(for error: Error) -> Outcome {
        if error is CancellationError { return .cancelled }
        if let error = error as? HTTPTransportError { return .failed(Self.message(for: error)) }
        if error is RangeRejected { return .failed("伺服器無法續傳") }
        return .failed(error.localizedDescription)
    }

    private func attempt(resume: Bool, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Outcome {
        let fm = FileManager.default
        try fm.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        var offset: Int64 = 0
        var record: Resume?
        if resume, let data = try? Data(contentsOf: resumeFile),
           let saved = try? JSONDecoder().decode(Resume.self, from: data),
           saved.url == request.url, saved.method == request.method,
           let size = (try? fm.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value, size > 0 {
            record = saved
            offset = size
        }

        var http = HTTPRequest(url: request.url, method: request.method,
                               headers: request.headers.sorted { $0.key < $1.key }.map { HTTPHeader($0.key, $0.value) },
                               body: request.body.map { Data($0.utf8) }, timeout: timeout)
        if let record, offset > 0 {
            http.setHeader("Range", "bytes=\(offset)-")
            http.setHeader("If-Range", record.validator)
        }
        let (response, _) = try await transport.send(http, followingRedirects: HTTPDownloadEngine.maxRedirects) { _ in }

        var expected: Int64?
        switch response.status {
        case 206 where offset > 0:
            guard let range = Self.contentRange(response.value(forHeader: "content-range")), range.start == offset else {
                response.body.cancel()
                throw RangeRejected()
            }
            expected = range.total ?? response.expectedLength.map { offset + $0 }
        case 416 where offset > 0:
            response.body.cancel()
            throw RangeRejected()
        case 200..<300:
            offset = 0
            expected = response.expectedLength
        default:
            response.body.cancel()
            return .httpStatus(response.status)
        }

        // Keep (or drop) what the next start needs to continue this file.
        if let validator = Self.validator(of: response) {
            let saved = Resume(url: request.url, method: request.method, validator: validator)
            try? fm.createDirectory(at: resumeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(saved).write(to: resumeFile, options: .atomic)
        } else {
            try? fm.removeItem(at: resumeFile)
        }

        if offset == 0 {
            try? fm.removeItem(at: partial)
            guard fm.createFile(atPath: partial.path, contents: nil) else {
                response.body.cancel()
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: partial.path])
            }
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seekToEnd()

        // Progress goes out at most five times a second, including after the data stops.
        let counter = ByteCounter(offset)
        progress(offset, expected)
        let reporter = Task.detached { [expected] in
            var last = offset
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                let now = counter.value
                if now != last {
                    last = now
                    progress(now, expected)
                }
            }
        }
        defer { reporter.cancel() }
        do {
            for try await chunk in response.body {
                try handle.write(contentsOf: chunk)
                counter.add(chunk.count)
            }
        } catch {
            response.body.cancel()
            throw error
        }
        try Task.checkCancellation()
        reporter.cancel()
        await reporter.value
        let received = counter.value
        progress(received, expected)
        if let expected, received != expected {
            return .failed("下載不完整：收到 \(received) 位元組，應該是 \(expected)")
        }
        try? fm.removeItem(at: resumeFile)
        return .finished(staged: partial, suggestedName: response.suggestedFilename)
    }

    /// `bytes start-end/total` (total may be `*`).
    static func contentRange(_ value: String?) -> (start: Int64, total: Int64?)? {
        guard let value, value.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = value.dropFirst(6)
        let parts = spec.split(separator: "/", maxSplits: 1)
        guard let range = parts.first, let dash = range.firstIndex(of: "-"),
              let start = Int64(range[..<dash].trimmingCharacters(in: .whitespaces)) else { return nil }
        let total = parts.count > 1 ? Int64(parts[1].trimmingCharacters(in: .whitespaces)) : nil
        return (start, total)
    }

    /// A strong ETag (weak ones are not allowed in If-Range), else Last-Modified.
    static func validator(of response: HTTPResponse) -> String? {
        if let etag = response.value(forHeader: "etag"), !etag.hasPrefix("W/"), !etag.isEmpty { return etag }
        if let modified = response.value(forHeader: "last-modified"), !modified.isEmpty { return modified }
        return nil
    }

    /// The same short texts on every platform (URLSession's are localized by the system, libcurl's
    /// are English), with the transport's detail after them.
    static func message(for error: HTTPTransportError) -> String {
        let summary: String
        switch error.kind {
        case .cannotConnect: summary = "連不上伺服器"
        case .timedOut: summary = "連線逾時"
        case .tls: summary = "安全連線失敗"
        case .tooManyRedirects: summary = "轉址太多次"
        case .invalidResponse: summary = "伺服器的回應無效"
        case .tooLarge, .other: return error.message
        }
        return error.message.isEmpty ? summary : "\(summary)（\(error.message)）"
    }
}

/// Bytes written so far, shared with the progress reporter.
private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int64

    init(_ start: Int64) { count = start }

    var value: Int64 { lock.withLock { count } }

    func add(_ bytes: Int) { lock.withLock { count += Int64(bytes) } }
}
