import Foundation

/// Built-in download engine on the HTTP client port: `builtin/http` on the Mac, Android, Windows and Linux, and
/// `builtin/libcurl` everywhere. iPhones and iPads run `builtin/http` on `URLSessionEngine` instead, whose downloads
/// continue while the app is suspended; there this one is a `ForegroundHTTPEngine`. Both have the same error texts, so plugins see no difference (docs/architecture-next.md, "HTTP engines").
///
/// Each entry downloads into `<staging>/<entry>.part`. When the server names a validator (a strong
/// ETag or Last-Modified), it goes into the entry's resume file, and the next start continues with
/// `Range` and `If-Range`. A server that ignores them sends the whole file, which starts over. Entries
/// that were downloading when the process ended start again (and resume) at the next launch. One that loses its
/// connection goes on by itself (`Job.run`).
///
/// Where somebody plays the file, the download goes to what they need (`priority`), into the same file, and comes back
/// for what it left out: it is done when no part is missing (`FileParts`). A server that does not say it can do that
/// gives the file from its start to its end.
@MainActor
public class HTTPDownloadEngine: DownloadEngine {
    public nonisolated let ref: EngineRef
    /// Same limit as URLSession.
    public nonisolated static let maxRedirects = 16

    let store: TaskStore
    let layout: StorageLayout
    let transport: any HTTPTransport
    private let maxPerHost: Int
    let timeout: TimeInterval

    private struct Run {
        let token = UUID()
        let taskID: UUID
        let host: String
        var work: Task<Void, Never>?
    }

    /// Downloads in progress, by entry id.
    private var running: [UUID: Run] = [:]
    /// How many files of one task download at once; 0: all.
    private var filesAtOnce = 0
    /// The files that are played, by task: their ranks.
    private var wanted: [UUID: [UUID: Int]] = [:]
    /// Entries waiting for a connection slot on their host, oldest first; those that are played before them.
    private var waiting: [(taskID: UUID, entryID: UUID)] = []
    /// What of the unfinished files is here, by entry id.
    private var parts: [UUID: FileParts] = [:]
    /// `Cookie` headers the coordinator read for `cookies: "jar"` files at their last start; memory only.
    private var cookieHeaders: [UUID: String] = [:]
    /// Downloads that were stopped but may still be closing their file, by entry id. A new run of the
    /// entry, or removing its partial file, waits for them.
    var stopping: [UUID: Task<Void, Never>] = [:]
    /// Files whose bytes come from somewhere else (`HTTPDownloadEngine+Web`), by entry id.
    var adopted: [UUID: AdoptedTransfer] = [:]
    /// ... and those that were stopped and have not ended yet.
    var leaving: [ObjectIdentifier: (entry: UUID, end: AsyncStream<Void>.Continuation)] = [:]
    /// Downloads no task holds yet, by their id.
    var provisionals: [UUID: Provisional] = [:]

    /// - Parameters:
    ///   - ref: the engine id tasks use; `builtin/http`.
    ///   - maxConnectionsPerHost: downloads that run at once against one host; the rest wait.
    ///   - timeout: idle timeout of each request.
    public required init(store: TaskStore, layout: StorageLayout, transport: any HTTPTransport,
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
        note(message.taskID, message.wanted)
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
            if deleteFiles { layout.removeFiles(of: task) }
        }
        store.remove(taskID)
        wanted[taskID] = nil
        pump()
    }

    public func limit(files: Int) {
        filesAtOnce = files
        pump()
    }

    // MARK: Files

    private func note(_ taskID: UUID, _ files: [WantedFile]) {
        for id in (wanted[taskID] ?? [:]).keys where !files.contains(where: { $0.entry == id }) { parts[id]?.want([]) }
        wanted[taskID] = files.isEmpty ? nil : Dictionary(files.map { ($0.entry, $0.rank) }) { $1 }
        for file in files { parts(file.entry).want(file.ranges) }
    }

    /// The files that are played go first where downloads wait for their host, and what is needed of them first.
    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        note(taskID, files)
        guard !files.isEmpty else { return }
        waiting = waiting.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        // Where its host has no room left, one of the others makes some, and waits in its place.
        for file in files where file.rank == 1 && waiting.contains(where: { $0.entryID == file.entry }) {
            guard let host = store.task(taskID)?.entries.first(where: { $0.id == file.entry })?.request.url.host,
                  running.values.filter({ $0.host == host }).count >= maxPerHost,
                  let other = running.first(where: { $0.value.host == host && rank(($0.value.taskID, $0.key)) == .max }) else { continue }
            stop([other.key], dropPartial: false)
            waiting.append((other.value.taskID, other.key))
        }
        pump()
    }

    private func rank(_ item: (taskID: UUID, entryID: UUID)) -> Int { wanted[item.taskID]?[item.entryID] ?? .max }

    public var playsUnfinished: Bool { true }

    public func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart? {
        let parts = parts(entryID), bytes = parts.readable(from: offset)
        return bytes > 0 ? ReadablePart(file: parts.file, bytes: bytes) : nil
    }

    func parts(_ entryID: UUID) -> FileParts {
        if let known = parts[entryID] { return known }
        let made = FileParts(partialFile(entryID), record: layout.resumeDataFile(for: entryID))
        parts[entryID] = made
        return made
    }

    public func origin(_ taskID: UUID, _ entryID: UUID) -> FileOrigin? {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { return nil }
        if running[entryID] != nil, parts(entryID).comes { return nil }
        return .of(entry.request, cookie: cookieHeaders[entryID], policy: task.policy, transport: transport)
    }

    /// Files are placed under the names the store has at the end.
    public var handles: Set<EngineAbility> { [.leaveOut, .rename, .again] }

    public func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange { .app }

    public func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange {
        stop(Array(entryIDs), dropPartial: true)
        Task { @MainActor [weak self] in self?.pump() }
        return .app
    }

    // MARK: Leaving and coming back

    /// The computer slept, and what was connected before is not any more: what has brought nothing for a while asks again,
    /// at once.
    public func reconnect() {
        let quiet = running.filter { parts($0.key).isQuiet }.map { (taskID: $0.value.taskID, entryID: $0.key) }
        stop(quiet.map(\.entryID), dropPartial: false)
        waiting.insert(contentsOf: quiet, at: 0)
        pump()
    }

    fileprivate func leave() {
        for task in store.allTasks where task.engine.id == ref.id {
            let stopped = stop(task.entries.map(\.id), dropPartial: false)
            guard !stopped.isEmpty else { continue }
            store.update(task.id) { task in
                for i in task.entries.indices where stopped.contains(task.entries[i].id) { task.entries[i].state = .needsForeground }
            }
        }
    }

    fileprivate func comeBack() {
        for task in store.allTasks where task.engine.id == ref.id {
            for entry in task.entries where entry.state == .needsForeground && !isActive(entry.id) { begin(task, entry) }
        }
    }

    // MARK: Scheduling

    private func isActive(_ entryID: UUID) -> Bool {
        running[entryID] != nil || adopted[entryID] != nil || waiting.contains { $0.entryID == entryID }
    }

    /// Queues the download.
    func begin(_ task: DownloadTask, _ entry: TaskEntry) {
        if entry.request.isBlob {
            store.updateEntry(task: task.id, entry: entry.id) {
                $0.state = .failed
                $0.error = L("This file has to be made by the plug-in and can't be downloaded directly over HTTP")
            }
            return
        }
        // What is there of the file would be taken for lost.
        if case .gone(let name)? = layout.obstacle(task) {
            store.updateEntry(task: task.id, entry: entry.id) { ($0.state, $0.error) = (.failed, DiskObstacle.gone(name).message) }
            return
        }
        guard !isActive(entry.id) else { return }
        if parts(entry.id).isOnce {
            store.updateEntry(task: task.id, entry: entry.id) {
                ($0.state, $0.error) = (.failed, L("The download was interrupted and this file can't be resumed. Go back to the page and download again"))
            }
            return dropPartial(entry.id)
        }
        store.updateEntry(task: task.id, entry: entry.id) {
            $0.state = .downloading
            $0.error = nil
        }
        let item = (taskID: task.id, entryID: entry.id)
        waiting.insert(item, at: rank(item) == .max ? waiting.count : waiting.firstIndex { rank($0) > rank(item) } ?? waiting.count)
        pump()
    }

    /// Starts waiting downloads while their hosts, and their tasks, have room.
    private func pump() {
        var busy: [String: Int] = [:], files: [UUID: Int] = [:]
        for run in running.values {
            busy[run.host, default: 0] += 1
            files[run.taskID, default: 0] += 1
        }
        var index = 0
        while index < waiting.count {
            let (taskID, entryID) = waiting[index]
            guard let entry = store.task(taskID)?.entries.first(where: { $0.id == entryID }),
                  entry.state == .downloading else {
                waiting.remove(at: index)
                continue
            }
            let host = entry.request.url.host ?? ""
            // What plays now does not wait for the others of its task.
            if busy[host, default: 0] >= maxPerHost || filesAtOnce > 0 && files[taskID, default: 0] >= filesAtOnce && rank(waiting[index]) != 1 {
                index += 1
                continue
            }
            waiting.remove(at: index)
            busy[host, default: 0] += 1
            files[taskID, default: 0] += 1
            launch(taskID: taskID, entry: entry, host: host)
        }
    }

    private func launch(taskID: UUID, entry: TaskEntry, host: String) {
        var run = Run(taskID: taskID, host: host)
        let token = run.token
        let entryID = entry.id
        var request = entry.request
        if let cookie = cookieHeaders[entryID] { request.headers["Cookie"] = cookie }
        let parts = parts(entryID)
        parts.begins()
        let job = Job(request: request, parts: parts, transport: transport, timeout: timeout,
                      policy: store.task(taskID)?.policy)
        let previous = stopping[entryID]
        run.work = Task.detached { [weak self] in
            await previous?.value
            let outcome = await job.run { [weak self] received, expected in
                Task { @MainActor [weak self] in self?.progress(taskID, entryID, token, received, expected) }
            } lost: { [weak self] why in
                Task { @MainActor [weak self] in self?.lost(taskID, entryID, token, why) }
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
            if let transfer = adopted.removeValue(forKey: id) {
                stopped.insert(id)
                stopping[id] = leave(transfer, of: id)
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
            if $0.error != nil { $0.error = nil }
        }
    }

    /// It has no connection for the moment, and tries again.
    private func lost(_ taskID: UUID, _ entryID: UUID, _ token: UUID, _ why: String) {
        guard running[entryID]?.token == token else { return }
        store.updateEntry(task: taskID, entry: entryID) { $0.error = why }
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
            forget(entryID)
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
        for task in store.allTasks where task.engine.id == ref.id && task.runsOnEngine && task.goesOnAfterLaunch {
            for entry in task.entries where [.downloading, .queued].contains(entry.state) && !isActive(entry.id) {
                begin(task, entry)
            }
        }
    }

    // MARK: Files

    /// Its file goes to its place.
    func forget(_ entryID: UUID) { parts[entryID] = nil }

    func partialFile(_ entryID: UUID) -> URL {
        (store.taskID(holding: entryID).flatMap { store.task($0) }.map(layout.staging) ?? layout.stagingDir).appendingPathComponent("\(entryID.uuidString).part")
    }

    /// The partial file and its resume record belong to one request; a changed request starts over.
    /// Waits for a download that is still closing the file.
    func dropPartial(_ entryID: UUID) {
        let files = [parts[entryID]?.file ?? partialFile(entryID), layout.resumeDataFile(for: entryID)]
        parts[entryID] = nil
        let remove = { files.forEach { $0.discard() } }
        if let closing = stopping[entryID] {
            Task.detached {
                await closing.value
                remove()
            }
        } else {
            remove()
        }
    }
}

/// What of an unfinished file is here, for its download, for whoever reads it, and on the disk for the next start.
final class FileParts: @unchecked Sendable {
    /// What the resume file records.
    struct Record: Codable {
        var url: URL
        var method: String
        /// `If-Range` value: a strong ETag or a Last-Modified date.
        var validator: String
        /// Once something was left out; else the file has all from its start on.
        var size: Int64?
        var parts: [[Int64]]?
        var name: String?
        /// Nobody can ask for it a second time: a form's answer, which came from its page.
        var once: Bool?
    }

    let file: URL
    private let recordFile: URL
    private let lock = NSLock()
    private var here: Parts<Int64>
    /// What the disk has taken of it for certain (`FileHandle.settle`).
    private var safe: Parts<Int64>
    private var wanted: [Range<Int64>] = []
    private var size: Int64?
    private var record: Record?
    /// The server gives any part; nil: it has not answered yet.
    private var gives: Bool?
    /// Where the download writes, how much the connection has brought, and since when; and when it brought something last.
    private var place: Int64 = 0
    private var brought: Int64 = 0
    private var since = Date()
    private var lastNews = Date()
    private var body: HTTPBody?
    private var isLeaving = false
    private var _thrownAway = 0

    init(_ file: URL, record recordFile: URL) {
        (self.file, self.recordFile) = (file, recordFile)
        // What cannot be read is taken for gone, and begun again.
        let size = (try? file.patiently { try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber })?.int64Value ?? 0
        record = (try? recordFile.patiently { try Data(contentsOf: recordFile) }).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
        self.size = record?.size
        here = Parts((record?.parts ?? [[0, size]]).compactMap { $0.count == 2 && 0 <= $0[0] && $0[0] < min($0[1], size) ? $0[0]..<min($0[1], size) : nil })
        safe = here
    }

    // MARK: Whoever plays it

    func readable(from offset: Int64) -> Int64 { lock.withLock { here.here.first { $0.contains(offset) }.map { $0.upperBound - offset } ?? 0 } }

    /// What is needed comes by itself: nobody has to ask the server a second time.
    var comes: Bool { lock.withLock { gives != false && lastNews > Date().addingTimeInterval(-3) } }

    func want(_ ranges: [Range<Int64>]) {
        let isElsewhere = lock.withLock {
            wanted = ranges
            return body != nil && elsewhere != nil
        }
        // The download sees it with the next bytes; a connection that brings none is given up.
        if isElsewhere { Task.detached { [weak self] in
            for _ in 0..<2 {
                self?.leaveIfStuck()
                try? await Task.sleep(nanoseconds: 1_100_000_000)
            }
        } }
    }

    private func leaveIfStuck() {
        let left = lock.withLock { () -> HTTPBody? in
            guard let body, !isLeaving, lastNews < Date().addingTimeInterval(-1), elsewhere != nil else { return nil }
            isLeaving = true
            return body
        }
        left?.cancel()
    }

    // MARK: The download

    /// What can be gone on with; else nothing is here any more.
    func resume(_ url: URL, _ method: String) -> Record? {
        lock.withLock {
            if let record, record.url == url, record.method == method, !here.here.isEmpty { return record }
            startOver()
            return nil
        }
    }

    func reset() { lock.withLock { startOver() } }

    /// How often what was here had to be thrown away.
    var thrownAway: Int { lock.withLock { _thrownAway } }

    /// The server has answered since the download began.
    var answered: Bool { lock.withLock { gives != nil } }

    /// Nothing has come for a while.
    var isQuiet: Bool { lock.withLock { lastNews < Date().addingTimeInterval(-5) } }

    private func startOver() {
        if !here.here.isEmpty { _thrownAway += 1 }
        (here, safe, size, record, gives) = (Parts(), Parts(), nil, nil, nil)
        for file in [file, recordFile] { try? FileManager.default.removeItem(at: file) }
    }

    var isOnce: Bool { lock.withLock { record?.once == true } }

    /// So much is here from the start on, written by somebody else.
    func grew(to end: Int64) {
        lock.withLock {
            if end > 0 { here.add(0..<end) }
            (safe, place, lastNews) = (here, end, Date())
        }
    }

    func begins() { lock.withLock { (lastNews, gives) = (Date(), nil) } }

    /// What the server said of the file.
    func know(size: Int64?, gives: Bool) { lock.withLock { (self.size, self.gives) = (size, gives && size != nil) } }

    func gives(_ value: Bool) { lock.withLock { gives = value } }

    func keep(_ new: Record?) {
        lock.withLock { record = new }
        if new == nil { try? FileManager.default.removeItem(at: recordFile) } else { save() }
    }

    /// Written before the file has bytes that its size does not tell of, and now and then.
    func save() {
        let now = lock.withLock { () -> Record? in
            guard var now = record else { return nil }
            let isPlain = here.here.isEmpty || here.here.count == 1 && here.here[0].lowerBound == 0 && place == here.here[0].upperBound
            (now.size, now.parts) = isPlain ? (nil, nil) : (size, here.here.map { [$0.lowerBound, $0.upperBound] })
            return now
        }
        guard let now else { return }
        try? FileManager.default.createDirectory(at: recordFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(now).write(whole: recordFile)
    }

    var received: Int64 { lock.withLock { Self.count(here) } }
    /// How much of it the disk may still refuse.
    var unsettled: Int64 { lock.withLock { Self.count(here) - Self.count(safe) } }
    private static func count(_ parts: Parts<Int64>) -> Int64 { parts.here.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }

    func settled() { lock.withLock { safe = here } }

    /// The disk refused some of what was written since, and does not say what: all of that has to come again.
    func lostSome() {
        lock.withLock {
            here = safe
            // One part from the start on is known by the file's size.
            guard here.here.count < 2, here.here.first?.lowerBound ?? 0 == 0 else { return }
            place = here.here.first?.upperBound ?? 0
            if let handle = try? FileHandle(forWritingTo: file) {
                try? handle.truncate(atOffset: UInt64(place))
                try? handle.close()
            }
        }
    }

    var expected: Int64? { lock.withLock { size } }
    var isPlain: Bool { lock.withLock { here.here.count < 2 && here.here.first?.lowerBound ?? 0 == 0 && place == here.here.first?.upperBound ?? 0 } }

    /// The part to fetch next; nil: all is here. Where the size is unknown, that is what follows.
    func next() -> Range<Int64>? { lock.withLock { nextPart } }
    private var nextPart: Range<Int64>? { here.next(in: 0..<(size ?? .max), wanted: size == nil ? [] : wanted, at: place) }

    /// A connection brings the file from here on.
    func begins(_ body: HTTPBody, at place: Int64) {
        lock.withLock { (self.body, self.place, brought, since, lastNews, isLeaving) = (body, place, 0, Date(), Date(), false) }
    }

    /// So many of the bytes at the place are not here yet.
    var room: Int64 { lock.withLock { here.here.contains { $0.contains(place) } ? 0 : (here.here.first { $0.lowerBound > place }?.lowerBound ?? size ?? .max) - place } }

    func wrote(_ count: Int) {
        lock.withLock {
            here.add(place..<place + Int64(count))
            place += Int64(count)
            brought += Int64(count)
            lastNews = Date()
        }
    }

    var position: Int64 { lock.withLock { place } }

    /// Whether the connection was given up for another place (`want`).
    func leaves() -> Bool {
        lock.withLock {
            defer { (isLeaving, body) = (false, nil) }
            return isLeaving
        }
    }

    /// Another part is needed first, and this connection does not get there soon.
    var leave: Range<Int64>? { lock.withLock { elsewhere } }
    private var elsewhere: Range<Int64>? {
        guard gives == true, let next = nextPart, next.lowerBound != place else { return nil }
        // A new one takes a moment, too.
        let soon = max(64 << 10, min(4 << 20, Int64(Double(brought) / max(0.2, Date().timeIntervalSince(since)))))
        let onTheWay = next.lowerBound > place && next.lowerBound - place < soon && !here.here.contains { $0.lowerBound >= place && $0.lowerBound < next.lowerBound }
        return onTheWay ? nil : next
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

    let request: TaskRequest
    let parts: FileParts
    let transport: any HTTPTransport
    let timeout: TimeInterval
    /// The task's own rules.
    var policy: NetworkPolicy?

    /// Seconds between the tries of a download that has lost its connection; about ten minutes in all.
    private static let waits: [Double] = [1, 2, 5, 10, 20, 30] + Array(repeating: 60, count: 8)

    /// Fetches what is missing. A file that was coming goes on by itself when its connection is lost, as long as it gets
    /// further now and then; one that never came says at once what is wrong.
    /// - Parameter lost: it has no connection, why, and tries again.
    func run(progress: @escaping @Sendable (Int64, Int64?) -> Void, lost: @escaping @Sendable (String) -> Void = { _ in }) async -> Outcome {
        var most = parts.received, tries = 0, came = most > 0
        // Without a validator, or where the file changes, each try begins at the start.
        let thrownAway = parts.thrownAway
        func mayBeginAgain() -> Bool { parts.thrownAway - thrownAway < 2 }
        while true {
            let end: Outcome, why: String
            do {
                end = try await attempt(progress: progress)
                guard case .httpStatus(let status) = end, [408, 429, 500, 502, 503, 504].contains(status) else { return end }
                why = "HTTP \(status)"
            } catch is RangeRejected {
                parts.reset()
                guard mayBeginAgain() else { return .failed(L("The server can't resume")) }
                continue
            } catch {
                end = outcome(for: error)
                guard case .failed(let message) = end, Self.isConnection(error) else { return end }
                why = message
            }
            if parts.received > most { (most, tries) = (parts.received, 0) }
            came = came || parts.answered
            guard came, request.method.uppercased() == "GET", mayBeginAgain(), tries < Self.waits.count else { return end }
            lost(why)
            try? await Task.sleep(nanoseconds: UInt64(Self.waits[tries] * 1_000_000_000))
            if Task.isCancelled { return .cancelled }
            tries += 1
        }
    }

    private struct RangeRejected: Error {}
    private struct Incomplete: Error { let received, expected: Int64 }

    /// The connection went, or there is none for the moment.
    private static func isConnection(_ error: Error) -> Bool {
        if error is Incomplete { return true }
        guard let error = error as? HTTPTransportError else { return false }
        return [.cannotConnect, .timedOut, .tls].contains(error.kind)
    }

    private func outcome(for error: Error) -> Outcome {
        switch error {
        case is CancellationError: .cancelled
        case let error as HTTPTransportError: .failed(Self.message(for: error))
        case let error as Incomplete: .failed(L("Incomplete download: \(error.received) bytes received, \(error.expected) expected"))
        default: .failed(error.localizedDescription)
        }
    }

    /// - Parameter part: nil: all of it.
    private func ask(for part: Range<Int64>?, _ validator: String?) async throws -> HTTPResponse {
        var http = HTTPRequest(url: request.url, method: request.method,
                               headers: request.headers.sorted { $0.key < $1.key }.map { HTTPHeader($0.key, $0.value) },
                               body: request.body.map { Data($0.utf8) }, timeout: timeout, policy: policy,
                               connection: request.connection.isEmpty ? nil : request.connection)
        if let part {
            let isLast = part.upperBound >= parts.expected ?? 0
            http.setHeader("Range", "bytes=\(part.lowerBound)-" + (isLast ? "" : "\(part.upperBound - 1)"))
            if let validator, !validator.isEmpty { http.setHeader("If-Range", validator) }
        }
        return try await transport.send(http, followingRedirects: HTTPDownloadEngine.maxRedirects) { _ in }.0
    }

    private func attempt(progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Outcome {
        let fm = FileManager.default
        try fm.createDirectory(at: parts.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let record = parts.resume(request.url, request.method)
        // Ended between the last byte and the file's place.
        if let record, parts.next() == nil { return .finished(staged: parts.file, suggestedName: record.name) }
        let part = record == nil ? nil : parts.next()
        var response = try await ask(for: part, record?.validator)

        var place = part?.lowerBound ?? 0
        let isCompressed = Self.isCompressed(response)
        switch response.status {
        case 206 where part != nil:
            guard let range = Self.contentRange(response.value(forHeader: "content-range")), range.start == place else {
                response.body.cancel()
                throw RangeRejected()
            }
            parts.know(size: range.total ?? parts.expected ?? response.expectedLength.map { place + $0 }, gives: true)
        case 416 where part != nil:
            response.body.cancel()
            throw RangeRejected()
        case 200..<300:
            // The whole file: another one than before, or the server knows nothing else. What arrives compressed is
            // unpacked: neither the size nor a place in the file mean anything on the wire.
            parts.reset()
            place = 0
            let ranges = response.value(forHeader: "accept-ranges")?.lowercased().contains("bytes") == true
            parts.know(size: isCompressed ? nil : response.expectedLength, gives: ranges && !isCompressed && request.method.uppercased() == "GET")
            guard fm.createFile(atPath: parts.file.path, contents: nil) else {
                response.body.cancel()
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: parts.file.path])
            }
        default:
            response.body.cancel()
            return .httpStatus(response.status)
        }
        let name = response.suggestedFilename, validator = isCompressed ? nil : Self.validator(of: response)
        parts.begins(response.body, at: place)
        // Keep (or drop) what the next start needs to continue this file.
        parts.keep(validator.map { FileParts.Record(url: request.url, method: request.method, validator: $0, name: name) })
        defer { parts.save() }
        let handle = try FileHandle(forWritingTo: parts.file)
        defer { try? handle.close() }
        // However it ends, what is here is to be on the disk.
        defer { try? settle(handle) }

        // Progress goes out at most five times a second, including after the data stops.
        let first = parts.received
        progress(first, parts.expected)
        let reporter = Task.detached { [parts] in
            var last = first, unsaved = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                // Woken by the end: what comes after that has its own words.
                if Task.isCancelled { return }
                let now = parts.received
                guard now != last else { continue }
                last = now
                progress(now, parts.expected)
                unsaved += 1
                if unsaved >= 10, !parts.isPlain {
                    parts.save()
                    unsaved = 0
                }
            }
        }
        defer { reporter.cancel() }

        while true {
            let end = try await take(response, handle, validator)
            if case .elsewhere(let next) = end {
                response = next
                continue
            }
            try Task.checkCancellation()
            guard parts.expected != nil, let part = parts.next() else { break }
            // It ended before its time.
            if case .over = end, parts.room > 0 { break }
            guard let next = try await go(to: part, validator) else { return .failed(L("The server can't resume")) }
            response = next
        }
        try settle(handle)
        reporter.cancel()
        await reporter.value
        let received = parts.received, expected = parts.expected
        progress(received, expected)
        if let expected, received != expected { throw Incomplete(received: received, expected: expected) }
        parts.keep(nil)
        return .finished(staged: parts.file, suggestedName: name)
    }

    private func settle(_ handle: FileHandle) throws {
        do { try handle.settle() } catch {
            parts.lostSome()
            throw error
        }
        parts.settled()
    }

    private enum End {
        /// It brought all it had, or what follows is here.
        case over
        /// Another part is needed first: the connection for that, or none yet.
        case elsewhere(HTTPResponse), left
    }

    /// Writes what a connection brings, as long as it is of use.
    private func take(_ response: HTTPResponse, _ handle: FileHandle, _ validator: String?) async throws -> End {
        var incoming = response.body.makeAsyncIterator()
        func write(_ chunk: Data) throws {
            let data = chunk.prefix(Int(clamping: parts.room))
            guard !data.isEmpty else { return }
            try handle.seek(toOffset: UInt64(parts.position))
            try handle.write(contentsOf: data)
            parts.wrote(data.count)
            if parts.unsettled >= 32 << 20 { try settle(handle) }
        }
        while true {
            do {
                guard let chunk = try await incoming.next() else { break }
                try write(chunk)
            } catch {
                response.body.cancel()
                if !Task.isCancelled, parts.leaves() { return .left }
                throw error
            }
            if parts.room == 0 {
                response.body.cancel()
                break
            }
            guard let part = parts.leave else { continue }
            // The old connection goes once the new one is there. Without one the file comes in its order.
            guard let next = try? await ask(for: part, validator) else { parts.gives(false); continue }
            guard fits(next, part) else {
                next.body.cancel()
                parts.gives(false)
                continue
            }
            response.body.cancel()
            while let chunk = try? await incoming.next() { try write(chunk) }
            begin(next, part)
            return .elsewhere(next)
        }
        return parts.leaves() ? .left : .over
    }

    private func fits(_ response: HTTPResponse, _ part: Range<Int64>) -> Bool {
        guard response.status == 206, !Self.isCompressed(response), let range = Self.contentRange(response.value(forHeader: "content-range")) else { return false }
        return range.start == part.lowerBound && (range.total == nil || range.total == parts.expected)
    }

    private func begin(_ response: HTTPResponse, _ part: Range<Int64>) {
        parts.begins(response.body, at: part.lowerBound)
        parts.save()
    }

    /// A connection for a part, when there is none. Nil: the server does not give it any more.
    private func go(to part: Range<Int64>, _ validator: String?) async throws -> HTTPResponse? {
        var failure: Error?
        for wait in [0, 1, 3] as [UInt64] {
            try await Task.sleep(nanoseconds: wait * 1_000_000_000)
            do {
                let next = try await ask(for: part, validator)
                if fits(next, part) {
                    begin(next, part)
                    return next
                }
                next.body.cancel()
                // Another file by now.
                if next.status == 200 || next.status == 416 { throw RangeRejected() }
                failure = nil
            } catch {
                if error is CancellationError || error is RangeRejected { throw error }
                failure = error
            }
        }
        if let failure { throw failure }
        return nil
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

    static func isCompressed(_ response: HTTPResponse) -> Bool {
        response.value(forHeader: "content-encoding").map { !["", "identity"].contains($0.lowercased()) } ?? false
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
        case .cannotConnect: summary = L("Couldn't connect to the server")
        case .timedOut: summary = L("The connection timed out")
        case .tls: summary = L("The secure connection failed")
        case .tooManyRedirects: summary = L("Too many redirects")
        case .invalidResponse: summary = L("The server's response is invalid")
        case .tooLarge, .other: return error.message
        }
        return error.message.isEmpty ? summary : L("\(summary) (\(error.message))")
    }
}

/// Where the process does not go on in the background: its downloads stop with the app and go on where they were.
public final class ForegroundHTTPEngine: HTTPDownloadEngine, ForegroundOnlyEngine {
    public func enterBackground() { leave() }
    public func enterForeground() { comeBack() }
}
