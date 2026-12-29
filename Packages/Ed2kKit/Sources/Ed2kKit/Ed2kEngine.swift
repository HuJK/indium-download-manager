import CFirewall
import DMCore
import Foundation

/// `builtin/ed2k`: files of the ed2k and Kad networks, on njMule's engine. One engine serves all tasks. It connects by
/// itself, so it runs only while the app is in front (or has a background permit), and only while there are tasks for
/// it.
///
/// A task is held to its own rules by the engine: a connection belongs to a peer, who may have several of the files, so
/// what is asked is whether this peer may be a source of this file. Servers and Kad are everybody's, like
/// BitTorrent's DHT.
@MainActor
public final class Ed2kEngine: ForegroundOnlyEngine {
    public nonisolated let ref = EngineRef.ed2k

    /// The app was suspended, and iOS may have taken njMule's sockets back: the one it listens on and its UDP (Kad)
    /// are put back the next time njMule waits for them (Packages/NativeGate).
    public nonisolated static func socketsMayBeTakenBack() { Ed2kSession.socketsMayBeTakenBack() }
    /// Ended after this long without a task.
    public var idleTimeout: TimeInterval = 30
    /// How we are connected, for the task's page; nil while the engine does not run.
    public private(set) var connection: String?
    /// The port others can reach us at, 0 while it does not run.
    public private(set) var port = 0

    /// The engine made a mistake and was ended; what it said, for its log.
    public var onBroken: ((String) -> Void)?

    private let store: TaskStore
    private let layout: StorageLayout
    /// The engine's own: its settings, what it knows of the networks, and the parts of unfinished files.
    private let folder: URL
    private var settings: Ed2kSettings
    private let session = Ed2kSession.shared
    private struct Place: Hashable {
        var task: UUID, entry: UUID
    }
    /// The files being downloaded, by their hashes, and how each goes.
    private var active: [Data: Place] = [:]
    private var known: [Data: Ed2kDownload] = [:]
    /// Files that wait for others of their task, by task; how many of one task go at once, 0: all; and what plays first.
    private var waiting: [UUID: Set<UUID>] = [:]
    private var filesAtOnce = 0
    private var wanted: [UUID: [UUID: Int]] = [:]
    private var pumping: Set<UUID> = []
    /// The rules tasks that run are held to.
    private var held: [UUID: [FirewallRules]] = [:]
    private var isForeground = true
    private var starting: Task<Void, Never>?
    private var isRunning = false
    private var ticker: Task<Void, Never>?
    private var lastConnect = Date.distantPast
    private var idle: Task<Void, Never>?

    public init(store: TaskStore, layout: StorageLayout, settings: Ed2kSettings = Ed2kSettings()) {
        self.store = store
        self.layout = layout
        self.settings = settings
        folder = layout.supportRoot.appendingPathComponent("Ed2k", isDirectory: true)
        session.onEvent { [weak self] event in
            Task { @MainActor in self?.heard(event) }
        }
    }

    /// The user's rules for ed2k as a whole.
    public static func apply(_ rules: FirewallRules) { Ed2kSession.rules.apply(rules) }

    public func apply(_ settings: Ed2kSettings) {
        guard settings != self.settings else { return }
        self.settings = settings
        if isRunning { session.apply(settings) }
    }

    /// Tasks that were running when the app last ended go on.
    public func restore() {
        for task in store.allTasks where task.engine.id == ref.id && task.runsOnEngine && [.downloading, .queued, .needsForeground].contains(task.state) && !task.isWaitingInQueue {
            start(task.id)
        }
    }

    // MARK: DownloadEngine

    /// A link is one file; a collection is the files in it.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        guard let file = offer.file else {
            guard Ed2kLink(offer.request.url) != nil else { throw UserFacingError(L("Only ed2k file links can be downloaded")) }
            return EngineAnswer()
        }
        guard file.size <= PickedFile.largestPiece, let list = Ed2kCollection(try file.read(0, Int(file.size))) else {
            throw UserFacingError(L("There are no ed2k links in \"\(file.name)\""))
        }
        let name = list.name.map { FileNames.sanitize($0, fallback: "") } ?? ""
        return EngineAnswer(name: name.isEmpty ? (file.name as NSString).deletingPathExtension : name,
                            files: list.links.map { ResolvedFile(name: $0.name, size: $0.size, request: TaskRequest(url: $0.url)) })
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        let entries = task.entries.filter { entry in entry.state != .completed && !active.values.contains { $0.entry == entry.id } }
        guard isForeground else { return set(taskID, entries) { $0.state = .needsForeground } }
        enqueue(taskID, entries)
    }

    /// Files that begin as soon as there is room among those of their task.
    private func enqueue(_ taskID: UUID, _ entries: [TaskEntry]) {
        guard !entries.isEmpty else { return }
        set(taskID, entries) { ($0.state, $0.error) = (.queued, nil) }
        waiting[taskID, default: []].formUnion(entries.map(\.id))
        pump(taskID)
    }

    /// Begins the files that wait while the task has room: what plays first (at once), then as they are listed.
    private func pump(_ taskID: UUID) {
        guard let line = waiting[taskID], pumping.insert(taskID).inserted else { return }
        defer {
            pumping.remove(taskID)
            if waiting[taskID]?.isEmpty == true { waiting[taskID] = nil }
        }
        guard let task = store.task(taskID) else { return waiting[taskID] = [] }
        let ranks = wanted[taskID] ?? [:]
        let next = task.entries.filter { line.contains($0.id) }.enumerated().sorted {
            (ranks[$0.element.id] ?? .max, $0.offset) < (ranks[$1.element.id] ?? .max, $1.offset)
        }
        for (_, entry) in next {
            guard filesAtOnce <= 0 || active.values.filter({ $0.task == taskID }).count < filesAtOnce || ranks[entry.id] == 1 else { return }
            waiting[taskID]?.remove(entry.id)
            begin(task, entry)
        }
    }

    private func begin(_ task: DownloadTask, _ entry: TaskEntry) {
        let place = Place(task: task.id, entry: entry.id)
        guard let link = Ed2kLink(entry.request.url) else { return fail(place, L("Not an ed2k file link")) }
        let hash = link.hashBytes
        if let other = active[hash], other != place { return fail(place, L("This file is already downloading: \(store.task(other.task)?.title ?? link.name)")) }
        guard session.hold(hash, to: task.descriptor?.firewall ?? []) else { return fail(place, L("Too many tasks are running at once")) }
        active[hash] = place
        held[task.id] = task.descriptor?.firewall ?? []
        idle?.cancel()
        update(place) { entry in
            entry.state = .downloading
            entry.error = nil
            if entry.name.isEmpty { entry.name = link.name }
            entry.expectedBytes = link.size
        }
        // Done while nobody was there to take it.
        if takeFinished(place, link) { return }
        Task { [weak self] in
            guard let self, await self.launch(), self.active[hash] == place else { return }
            if let failure = await self.session.add(link.text) { return self.failed(hash, failure) }
            if self.active[hash] != place { self.session.pause(hash) }
        }
    }

    public func limit(files: Int) {
        filesAtOnce = files
        Array(waiting.keys).forEach(pump)
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        wanted[taskID] = files.isEmpty ? nil : Dictionary(files.map { ($0.entry, $0.rank) }) { $1 }
        pump(taskID)
    }

    public func pause(_ taskID: UUID) {
        waiting[taskID] = nil
        for hash in hashes(of: taskID) {
            release(hash)
            session.pause(hash)
        }
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground, .needsUser].contains(task.entries[i].state) { task.entries[i].state = .paused }
        }
        store.setLiveProgress(taskID, nil)
    }

    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        waiting[taskID] = nil
        if let task = store.task(taskID) {
            drop(task.entries, of: taskID)
            if deleteFiles { layout.removeFiles(of: task) }
        }
        store.remove(taskID)
        wanted[taskID] = nil
    }

    /// Files are placed under the names the store has at the end.
    public var handles: Set<EngineAbility> { [.leaveOut, .rename, .again] }

    public func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange { .app }

    public func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange {
        waiting[taskID]?.subtract(entryIDs)
        drop(store.task(taskID)?.entries.filter { entryIDs.contains($0.id) } ?? [], of: taskID)
        Task { [weak self] in self?.pump(taskID) }
        return .app
    }

    /// What there is of an unfinished file is the engine's: it has to run to take it away. Another task for the same file
    /// goes on with it.
    private func drop(_ entries: [TaskEntry], of taskID: UUID) {
        let ids = Set(entries.map(\.id))
        let unfinished = Set(entries.filter { $0.state != .completed }.compactMap { Ed2kLink($0.request.url)?.hashBytes })
        for hash in unfinished {
            if active[hash]?.task == taskID { release(hash) }
            let isKept = store.allTasks.contains { task in
                task.engine.id == ref.id && task.entries.contains { !ids.contains($0.id) && $0.state != .completed && Ed2kLink($0.request.url)?.hashBytes == hash }
            }
            if !isKept { forget(hash) }
        }
    }

    /// Files that were added to a task that runs begin. Changed rules: the engine forgets the files' sources and looks for
    /// them again.
    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard let task = store.task(taskID) else { return }
        if case .again = message { return enqueue(taskID, task.entries.filter { $0.state == .queued }) }
        guard case .descriptor(let descriptor) = message else { return }
        let hashes = hashes(of: taskID)
        guard !hashes.isEmpty else { return }
        enqueue(taskID, task.entries.filter { $0.state == .queued })
        let rules = descriptor.firewall ?? []
        guard rules != held[taskID] ?? [] else { return }
        held[taskID] = rules
        for hash in hashes {
            guard session.hold(hash, to: rules) else { failed(hash, L("Too many tasks are running at once")); continue }
            guard isRunning, let entry = active[hash]?.entry, let link = task.entries.first(where: { $0.id == entry }).flatMap({ Ed2kLink($0.request.url) }) else { continue }
            session.pause(hash)
            Task { [session] in _ = await session.add(link.text) }
        }
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for taskID in Set(active.values.map(\.task)).union(waiting.keys) {
            store.update(taskID) { task in
                for i in task.entries.indices where [.queued, .downloading].contains(task.entries[i].state) { task.entries[i].state = .needsForeground }
            }
        }
        (active, known, waiting) = ([:], [:], [:])
        shutDown()
    }

    public func enterForeground() {
        isForeground = true
        for task in store.allTasks where task.engine.id == ref.id && task.runsOnEngine {
            enqueue(task.id, task.entries.filter { $0.state == .needsForeground })
        }
    }

    // MARK: Running

    /// True once the engine runs. Every task waits for the one start.
    private func launch() async -> Bool {
        if isRunning { return true }
        if starting == nil {
            starting = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.session.start(folder: self.folder, settings: self.settings)
                    self.isRunning = true
                    self.tick()
                } catch {
                    for hash in Array(self.active.keys) { self.failed(hash, error.localizedDescription) }
                }
                self.starting = nil
            }
        }
        await starting?.value
        return isRunning
    }

    private func shutDown() {
        ticker?.cancel()
        ticker = nil
        idle?.cancel()
        isRunning = false
        connection = nil
        port = 0
        lastConnect = .distantPast
        session.stop()
    }

    private func scheduleIdle() {
        guard active.isEmpty else { return }
        idle?.cancel()
        idle = Task { [weak self, idleTimeout] in
            try? await Task.sleep(nanoseconds: UInt64(idleTimeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.active.isEmpty, self.isRunning else { return }
            self.shutDown()
        }
    }

    /// Once a second: how the files go, and whether we are connected.
    private func tick() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let status = await self.session.status(), !Task.isCancelled else { return }
                self.port = status.port
                self.connection = [status.server.map { status.low ? L("Server \($0) (others can't connect to you)") : L("Server \($0)") }, status.kad ? "Kad" : nil]
                    .compactMap { $0 }.joinedAsList()
                if status.server == nil, Date().timeIntervalSince(self.lastConnect) > 60, !self.active.isEmpty {
                    self.lastConnect = Date()
                    Task { await self.session.connect() }
                }
                self.show(status.downloads)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func show(_ downloads: [Ed2kDownload]) {
        var tasks = Set<UUID>()
        for download in downloads {
            guard let hash = Data(hex: download.hash), let place = active[hash] else { continue }
            known[hash] = download
            tasks.insert(place.task)
            update(place) { $0.receivedBytes = download.completed }
        }
        for taskID in tasks {
            guard let task = store.task(taskID) else { continue }
            let running = hashes(of: taskID).compactMap { known[$0] }
            let sending = running.reduce(0) { $0 + $1.transferring }, sources = running.reduce(0) { $0 + $1.sources }
            let phase = running.contains { $0.status == "no_space" } ? L("Not enough space") : sending > 0
                ? L("\(sending) of \(sources) sources sending") : sources > 0 ? L("Queued, sources: \(sources)") : L("Looking for sources")
            store.setLiveProgress(taskID, EngineProgress(receivedBytes: task.receivedBytes, expectedBytes: task.expectedBytes,
                                                         downloadRate: running.reduce(0) { $0 + $1.rate }, phase: phase,
                                                         info: connection.map { ["connection": .string($0.isEmpty ? L("Connecting...") : $0)] } ?? [:]))
        }
    }

    /// A mistake in the engine: it goes on without a part of itself, so it is ended. The user's next start is a new one.
    private func broke(_ why: String) {
        onBroken?(why)
        let line = waiting, message = L("The ed2k engine stopped because of an error")
        waiting = [:]
        for (taskID, ids) in line {
            set(taskID, store.task(taskID)?.entries.filter { ids.contains($0.id) } ?? []) { ($0.state, $0.error) = (.failed, message) }
        }
        for hash in Array(active.keys) { failed(hash, message) }
        if isRunning { shutDown() }
    }

    private func heard(_ event: Ed2kEvent) {
        if event.event == "broken" { return broke(event.reason ?? "") }
        guard let download = event.download, let hash = Data(hex: download.hash) else { return }
        switch event.event {
        case "progress": show([download])
        case "failed": failed(hash, event.reason ?? L("Download Failed"))
        case "completed":
            guard let place = active[hash], let file = event.file else { return }
            settle(place, URL(fileURLWithPath: file))
            release(hash)
            session.remove(hash) // off its list; the file is gone from its folder
            pump(place.task)
        default: break
        }
    }

    // MARK: The end of a file

    private var incoming: URL { folder.appendingPathComponent("incoming", isDirectory: true) }

    /// The app ended between the file's end and here.
    private func takeFinished(_ place: Place, _ link: Ed2kLink) -> Bool {
        let file = incoming.appendingPathComponent(link.name)
        guard (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value == link.size else { return false }
        settle(place, file)
        release(link.hashBytes)
        forget(link.hashBytes)
        return true
    }

    private func settle(_ place: Place, _ file: URL) {
        // Its own library's word for where the file is: only a file in its folder counts.
        let name = file.lastPathComponent
        guard file.resolvingSymlinksInPath().deletingLastPathComponent() == incoming.resolvingSymlinksInPath(),
              let staged = try? EngineFolder.file(name, in: incoming) else { return fail(place, L("The downloaded file wasn't found")) }
        if hashes(of: place.task).count == 1 { store.setLiveProgress(place.task, nil) }
        store.placeFinishedFile(taskID: place.task, entryID: place.entry, staged: staged, suggestedName: name, layout: layout)
    }

    private func failed(_ hash: Data, _ message: String) {
        guard let place = active[hash] else { return }
        release(hash)
        fail(place, message)
        pump(place.task)
    }

    private func hashes(of taskID: UUID) -> [Data] { active.filter { $0.value.task == taskID }.map(\.key) }

    /// The file is not this engine's to get any more.
    private func release(_ hash: Data) {
        guard let place = active.removeValue(forKey: hash) else { return }
        known[hash] = nil
        _ = session.hold(hash, to: [])
        if hashes(of: place.task).isEmpty { held[place.task] = nil }
        scheduleIdle()
    }

    private func forget(_ hash: Data) {
        Task { [weak self] in
            guard let self, self.isForeground, await self.launch() else { return }
            self.session.remove(hash)
            self.scheduleIdle()
        }
    }

    private func fail(_ place: Place, _ message: String) { update(place) { ($0.state, $0.error) = (.failed, message) } }

    private func update(_ place: Place, _ change: (inout TaskEntry) -> Void) { store.updateEntry(task: place.task, entry: place.entry, change) }

    private func set(_ taskID: UUID, _ entries: [TaskEntry], _ change: (inout TaskEntry) -> Void) {
        let ids = Set(entries.map(\.id))
        store.update(taskID) { task in
            for i in task.entries.indices where ids.contains(task.entries[i].id) { change(&task.entries[i]) }
        }
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return nil }
        self = Data(stride(from: 0, to: 32, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! })
    }
}
