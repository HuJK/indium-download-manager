import DMCore
import Foundation
import Observation

/// Live numbers for one torrent task, for the UI.
public struct TorrentStats: Sendable, Equatable {
    /// Payload bytes per second.
    public var downloadRate: Int
    public var uploadRate: Int
    public var peers: Int
    public var seeds: Int
    public var downloadedBytes: Int64
    public var uploadedBytes: Int64
    /// Uploaded bytes / torrent size.
    public var shareRatio: Double
}

/// BitTorrent engine on libtorrent. One torrent is one task: a `.folder` task for multi-file
/// torrents (files under `Documents/<folderName>/`), a `.file` task for single-file torrents.
///
/// The app calls, all on the main actor:
/// - `restore()` once after launch, to re-add unfinished and seeding torrents from the store;
/// - `add(magnet:)` / `add(torrentFile:)` to create and start tasks;
/// - `start` / `pause` / `cancel` (DownloadEngine), `stopSeeding` for seeding tasks;
/// - `enterBackground()` when the scene goes to the background and `enterForeground()` when it is
///   active again (iOS suspends the app, so BitTorrent only runs in the foreground);
/// - `shutdown()` when the engine is no longer needed (optional; saves resume data first).
@MainActor
@Observable
public final class TorrentEngine: ForegroundOnlyEngine {
    public struct Options: Sendable {
        public var session: TorrentSettings
        /// Keep uploading after a download finishes (task state `.seeding`).
        public var seedingEnabled: Bool
        /// Stop seeding once uploaded / size reaches this ratio; nil = until `stopSeeding`.
        public var shareRatioLimit: Double?
        /// How often modified resume data is saved while running.
        public var resumeSaveInterval: TimeInterval

        public init(session: TorrentSettings = .default, seedingEnabled: Bool = true,
                    shareRatioLimit: Double? = nil, resumeSaveInterval: TimeInterval = 60) {
            self.session = session
            self.seedingEnabled = seedingEnabled
            self.shareRatioLimit = shareRatioLimit
            self.resumeSaveInterval = resumeSaveInterval
        }

        /// Local-only session (127.0.0.1, no DHT/LSD/UPnP/NAT-PMP), for tests.
        public static func localOnly(host: String = "127.0.0.1", port: Int = 0) -> Options {
            Options(session: .localOnly(host: host, port: port))
        }
    }

    /// Shown as the only entry of a magnet task until the metadata arrives.
    public static let placeholderName = "正在取得種子資訊…"
    /// What a task added with `selectFiles` says once its file list is known.
    public static let selectFilesMessage = "選擇要下載的檔案"
    /// `engineState` key of a task that waits for `selectFiles(_:indices:)`.
    static let selectKey = "bt.selectFiles"
    /// `engineState` keys of what the user named the task before its file list was known.
    static let nameKey = "bt.name"
    static let titleKey = "bt.title"

    public nonisolated let ref = EngineRef.libtorrent

    /// Transfer numbers per task id, refreshed about once a second while the task is in the session.
    public private(set) var stats: [UUID: TorrentStats] = [:]
    /// The port libtorrent listens on (0 until known).
    public private(set) var listenPort: Int = 0
    /// True between `enterBackground()` and `enterForeground()`.
    public private(set) var isInBackground = false

    /// Changed with `apply(_:)` (the settings of the built-in plugin `builtin/libtorrent`).
    @ObservationIgnored public private(set) var options: Options
    @ObservationIgnored public let session: TorrentSession
    @ObservationIgnored private let store: TaskStore
    @ObservationIgnored private let layout: StorageLayout
    @ObservationIgnored private var running: [UUID: Running] = [:]
    @ObservationIgnored private var taskByTorrent: [TorrentID: UUID] = [:]
    /// Paths to delete once libtorrent confirms a removal (so it cannot write into them again).
    @ObservationIgnored private var pendingCleanup: [TorrentID: Cleanup] = [:]
    /// Resume data requested and not answered yet: torrent -> task.
    @ObservationIgnored private var awaitingResumeData: [TorrentID: UUID] = [:]
    /// Torrents to remove from the session once their final resume data is saved (stopSeeding).
    @ObservationIgnored private var removeAfterResumeData: Set<TorrentID> = []
    /// Finished torrents on their way out of the session (stopSeeding): task -> torrent, until REMOVED.
    @ObservationIgnored private var leaving: [UUID: TorrentID] = [:]
    /// Tasks to seed again as soon as their old torrent has left the session.
    @ObservationIgnored private var seedWhenGone: Set<UUID> = []
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastResumeSweep = Date()
    @ObservationIgnored private var isShutDown = false
    @ObservationIgnored private let pump = AlertPump()

    private struct Cleanup {
        var paths: [URL]
        /// Removed with delete_files: wait for libtorrent's DELETED alert, not REMOVED.
        var afterDelete: Bool
    }

    /// Per-task runtime state for a torrent that is in the session.
    private final class Running {
        let taskID: UUID
        let torrent: TorrentID
        /// The files live under the downloads root (false while a magnet's data sits in Incoming/).
        var placed: Bool
        /// Moves asked of libtorrent and not answered yet: placed once the last one is done.
        var moves = 0
        var userPaused: Bool
        /// The finish (seed or complete) has been handled.
        var finishHandled: Bool
        var lastDone: Int64 = -1
        var fileCount = 0
        /// Set when the engine itself failed the task (e.g. its files could not be moved in place).
        var failure: String?
        /// Added with `selectFiles`: nothing is downloaded until the user picks the files.
        var awaitingSelection = false
        /// The user asked to seed (`startSeeding`): it seeds whatever the settings say, until stopped.
        var forceSeed = false
        /// Trackers from the task options already handed to libtorrent.
        var addedTrackers: Set<String> = []

        init(taskID: UUID, torrent: TorrentID, placed: Bool, userPaused: Bool, finishHandled: Bool) {
            self.taskID = taskID
            self.torrent = torrent
            self.placed = placed
            self.userPaused = userPaused
            self.finishHandled = finishHandled
        }
    }

    public init(store: TaskStore, layout: StorageLayout, options: Options = Options()) throws {
        self.store = store
        self.layout = layout
        self.options = options
        session = try TorrentSession(settings: options.session)
        listenPort = session.listenPort
        let pump = self.pump
        pump.engine = self
        session.setAlertNotify { pump.signal() }
        startTicker()
    }

    // MARK: Options

    /// New engine options, e.g. after the user changed the plugin's settings. The session changes
    /// in place (see `TorrentSession.apply`); seeding follows on the next refresh.
    public func apply(_ newOptions: Options) {
        guard !isShutDown else { return }
        options = newOptions
        session.apply(newOptions.session)
        refreshAll()
    }

    /// The task's options (`taskOptions`), read from its descriptor.
    public func taskOptions(_ taskID: UUID) -> TorrentTaskOptions {
        TorrentTaskOptions(store.task(taskID)?.descriptor?.options ?? [:])
    }

    /// Changed task options: the coordinator keeps them in the descriptor first.
    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard case .options = message, let r = running[taskID] else { return }
        applyTaskOptions(r)
        refresh(r)
    }

    private func applyTaskOptions(_ r: Running) {
        let o = taskOptions(r.taskID)
        session.setLimits(r.torrent, download: o.downloadLimit, upload: o.uploadLimit)
        session.setSequential(r.torrent, o.sequential)
        let new = o.trackers.filter { !r.addedTrackers.contains($0) }
        if !new.isEmpty {
            session.addTrackers(r.torrent, new)
            r.addedTrackers.formUnion(new)
        }
    }

    /// Whether the finished torrent keeps uploading.
    private func seeds(_ r: Running) -> Bool {
        if r.forceSeed { return true }
        switch taskOptions(r.taskID).seeding {
        case .on: return true
        case .off: return false
        case .global: return options.seedingEnabled
        }
    }

    // MARK: Adding

    /// Adds a magnet link as a new task and starts it. Until the metadata arrives the task has a
    /// single placeholder entry (`placeholderName`, `.downloading`).
    /// With `selectFiles`, the torrent only fetches its file list: the task then shows every file,
    /// waits as `.needsUser` (`selectFilesMessage`) and downloads nothing until `selectFiles(_:indices:)`.
    @discardableResult
    public func add(magnet: String, source: TaskSource = TaskSource(), selectFiles: Bool = false,
                    placement: TaskPlacement = TaskPlacement()) throws -> UUID {
        try checkOpen()
        let link = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = try TorrentSession.parseMagnet(link)
        let taskID = UUID()
        let incoming = incomingDir(taskID)
        try? FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let torrent: TorrentID
        do {
            torrent = try session.add(TorrentAddParams(magnet: link, savePath: incoming.path))
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw mapDuplicate(error)
        }
        let url = URL(string: link) ?? URL(string: "magnet:?xt=urn:btih:\(parsed.infoHash)")!
        let title = parsed.name.map { FileNames.sanitize($0, fallback: parsed.infoHash) } ?? parsed.infoHash
        var task = DownloadTask(id: taskID, title: title, kind: .unknown, engine: ref, source: source,
                                entries: [Self.placeholder(url: url, infoHash: parsed.infoHash)])
        Self.prepare(&task, selectFiles: selectFiles, placement: placement)
        store.add(task)
        let r = register(taskID: taskID, torrent: torrent, placed: false, userPaused: false, finishHandled: false)
        r.awaitingSelection = selectFiles
        if let status = session.status(torrent), status.hasMetadata { applyMetadata(r) }
        refresh(r)
        return taskID
    }

    /// Adds a .torrent file as a new task and starts it. The file's bytes are kept under
    /// `supportRoot/Torrents/` so the task can be restored later.
    @discardableResult
    public func add(torrentFile data: Data, source: TaskSource = TaskSource(), selectFiles: Bool = false,
                    placement: TaskPlacement = TaskPlacement()) throws -> UUID {
        try checkOpen()
        let taskID = UUID()
        let incoming = incomingDir(taskID)
        try? FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let torrent: TorrentID
        do {
            // Paused until its files are renamed and moved to the downloads root.
            torrent = try session.add(TorrentAddParams(torrentData: data, savePath: incoming.path, paused: true))
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw mapDuplicate(error)
        }
        try? FileManager.default.createDirectory(at: torrentsDir, withIntermediateDirectories: true)
        try? data.write(to: torrentFileURL(taskID), options: .atomic)
        let infoHash = session.infoHash(torrent) ?? ""
        let url = session.magnetLink(torrent).flatMap { URL(string: $0) }
            ?? URL(string: "magnet:?xt=urn:btih:\(infoHash)")!
        let title = session.name(torrent).map { FileNames.sanitize($0) } ?? "torrent"
        var task = DownloadTask(id: taskID, title: title, kind: .folder, engine: ref, source: source,
                                entries: [Self.placeholder(url: url, infoHash: infoHash)])
        Self.prepare(&task, selectFiles: selectFiles, placement: placement)
        store.add(task)
        let r = register(taskID: taskID, torrent: torrent, placed: false, userPaused: false, finishHandled: false)
        r.awaitingSelection = selectFiles
        applyMetadata(r) // skips every file first when selecting
        session.resume(torrent) // the rename and move jobs are queued ahead of any write
        refresh(r)
        return taskID
    }

    @discardableResult
    public func add(torrentFile url: URL, source: TaskSource = TaskSource(), selectFiles: Bool = false) throws -> UUID {
        let data: Data
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            data = try Data(contentsOf: url)
        } catch {
            throw TorrentError.invalidTorrent(error.localizedDescription)
        }
        return try add(torrentFile: data, source: source, selectFiles: selectFiles)
    }

    // MARK: Name and place

    /// What the task needs to remember until its file list is known.
    private static func prepare(_ task: inout DownloadTask, selectFiles: Bool, placement: TaskPlacement) {
        var state: [String: JSONValue] = [:]
        if selectFiles { state[selectKey] = .bool(true) }
        if let name = placement.cleanName { state[nameKey] = .string(name) }
        if let title = placement.cleanTitle { state[titleKey] = .string(title) }
        task.engineState = state.isEmpty ? nil : .object(state)
        task.directory = placement.cleanDirectory
        if let title = placement.cleanTitle ?? placement.cleanName { task.title = title }
    }

    /// The new-task window's name and folder for a torrent that was added for its preview. Files that
    /// are there already move along; false once a file is finished (or the task is gone).
    @discardableResult
    public func place(_ taskID: UUID, _ placement: TaskPlacement) -> Bool {
        guard let task = store.task(taskID), task.entries.allSatisfy({ $0.savedPath == nil }) else { return false }
        if task.entries.contains(where: Self.isPlaceholder) {
            let waiting = Self.selectionPending(task)
            store.update(taskID) { Self.prepare(&$0, selectFiles: waiting, placement: placement) }
            return true
        }
        guard let r = running[taskID] else { return false }
        let from = root(of: task)
        var moved = task
        moved.directory = placement.cleanDirectory
        let isFolder = task.kind == .folder
        let current = (isFolder ? task.folderName : task.entries.first?.name) ?? task.title
        let base = placement.cleanName ?? current
        let to = root(of: moved)
        let name = base == current && to.standardizedFileURL == from.standardizedFileURL
            ? current : uniqueTopLevelName(base, isFolder: isFolder, in: moved.directory, excluding: taskID)
        moved.place(name: name == current ? nil : name, title: placement.cleanTitle ?? placement.cleanName)
        if name != current {
            for entry in moved.entries {
                guard let index = Self.fileIndex(entry) else { continue }
                session.renameFile(r.torrent, index: index, to: relativePath(of: entry, in: moved))
            }
        }
        if to.standardizedFileURL != from.standardizedFileURL { move(r, to: to) }
        store.update(taskID) { $0 = moved }
        requestResumeData(r.torrent)
        refresh(r)
        return true
    }

    /// Where the task's folder (or file) goes: the downloads root, or the folder the user picked in it.
    private func root(of task: DownloadTask) -> URL { layout.directory(task.directory) }

    private func move(_ r: Running, to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        r.placed = false
        r.moves += 1
        session.moveStorage(r.torrent, to: folder.path)
    }

    // MARK: Choosing files

    /// Whether the task waits for the user to pick its files.
    public func isAwaitingSelection(_ taskID: UUID) -> Bool {
        running[taskID]?.awaitingSelection ?? (Self.selectionPending(store.task(taskID)))
    }

    static func selectionPending(_ task: DownloadTask?) -> Bool {
        if case .object(let state)? = task?.engineState, case .bool(true)? = state[selectKey] { return true }
        return false
    }

    /// Downloads only the files with these libtorrent indices (`TaskEntry` label `bt.file`, see
    /// `fileIndex(of:)`); the others are skipped and leave the task. Works while the task waits
    /// for a selection; false if there is no file list yet or nothing was picked.
    @discardableResult
    public func selectFiles(_ taskID: UUID, indices: Set<Int>) -> Bool {
        guard let r = running[taskID], !indices.isEmpty, let files = session.files(r.torrent),
              let task = store.task(taskID), !task.entries.contains(where: Self.isPlaceholder) else { return false }
        let priorities = files.map { indices.contains($0.index) ? UInt8(4) : 0 }
        guard session.prioritizeFiles(r.torrent, priorities) else { return false }
        r.awaitingSelection = false
        r.lastDone = -1
        store.update(taskID) { t in
            t.entries.removeAll { entry in Self.fileIndex(entry).map { !indices.contains($0) } ?? false }
            if case .object(var state)? = t.engineState {
                state[Self.selectKey] = nil
                t.engineState = state.isEmpty ? nil : .object(state)
            }
        }
        if !r.userPaused { session.resume(r.torrent) }
        requestResumeData(r.torrent) // the priorities are kept in the resume data
        refresh(r)
        return true
    }

    /// The libtorrent file index of a task entry (nil for the placeholder).
    public static func fileIndex(of entry: TaskEntry) -> Int? { fileIndex(entry) }

    /// Re-adds unfinished and seeding libtorrent tasks from the store. Call once after launch.
    public func restore() {
        guard !isShutDown else { return }
        let ours = store.tasks.filter { $0.engine.id == ref.id }
        for task in ours where running[task.id] == nil && task.state != .completed {
            do {
                try attach(task, paused: task.state == .paused)
            } catch {
                store.update(task.id) { t in
                    for i in t.entries.indices where t.entries[i].state != .completed {
                        t.entries[i].state = .failed
                        t.entries[i].error = error.localizedDescription
                    }
                }
            }
        }
        removeOrphanedState(known: Set(ours.map(\.id)))
        refreshAll()
    }

    // MARK: DownloadEngine

    /// Resumes a paused, failed or waiting task. A task that is not in the session (restore failed,
    /// or it was never restored) is added again. Completed tasks are left alone: see `startSeeding`.
    public func start(_ taskID: UUID) {
        if let r = running[taskID] {
            r.userPaused = false
            if r.awaitingSelection { refresh(r); return }
            if r.failure != nil, !r.placed {
                r.failure = nil
                if let task = store.task(taskID) { move(r, to: root(of: task)) }
            }
            r.failure = nil
            session.resume(r.torrent)
            refresh(r)
            return
        }
        guard let task = store.task(taskID), task.engine.id == ref.id, task.state != .completed else { return }
        do {
            try attach(task, paused: false)
        } catch {
            markFailed(taskID, error.localizedDescription)
        }
    }

    public func pause(_ taskID: UUID) {
        guard let r = running[taskID] else {
            store.update(taskID) { t in
                for i in t.entries.indices where [.queued, .downloading, .needsForeground].contains(t.entries[i].state) {
                    t.entries[i].state = .paused
                }
            }
            return
        }
        r.userPaused = true
        session.pause(r.torrent)
        requestResumeData(r.torrent)
        refresh(r)
    }

    /// Removes the task. With `deleteFiles`, its folder (or file) is deleted from the downloads root.
    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        let task = store.task(taskID)
        var cleanup = [incomingDir(taskID)]
        if deleteFiles, let task { cleanup += downloadedItems(of: task) }
        if let r = running[taskID] {
            unregister(r)
            removeAfterResumeData.remove(r.torrent)
            pendingCleanup[r.torrent] = Cleanup(paths: cleanup, afterDelete: deleteFiles)
            session.remove(r.torrent, deleteFiles: deleteFiles)
        } else {
            cleanup.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        leaving[taskID] = nil
        seedWhenGone.remove(taskID)
        try? FileManager.default.removeItem(at: resumeFileURL(taskID))
        try? FileManager.default.removeItem(at: torrentFileURL(taskID))
        store.remove(taskID)
    }

    // MARK: Seeding

    /// Stops uploading a finished torrent: it leaves the session, the files stay, the task is `.completed`.
    public func stopSeeding(_ taskID: UUID) {
        guard let r = running[taskID], let status = session.status(r.torrent), status.isFinished, r.placed else { return }
        unregister(r)
        markCompleted(taskID)
        leaving[taskID] = r.torrent
        pendingCleanup[r.torrent] = Cleanup(paths: [incomingDir(taskID)], afterDelete: false)
        // Keep up-to-date resume data for startSeeding; the torrent leaves once it is written.
        if session.saveResumeData(r.torrent) {
            awaitingResumeData[r.torrent] = taskID
            removeAfterResumeData.insert(r.torrent)
        } else {
            session.remove(r.torrent)
        }
    }

    /// Seeds a completed task again (its files must still be in place; libtorrent checks them).
    public func startSeeding(_ taskID: UUID) {
        guard running[taskID] == nil, let task = store.task(taskID), task.engine.id == ref.id,
              task.state == .completed else { return }
        if let torrent = leaving[taskID] {
            // Stopped a moment ago and not out of the session yet.
            if removeAfterResumeData.remove(torrent) != nil {
                // Still waiting for its resume data: keep it in the session.
                leaving[taskID] = nil
                pendingCleanup[torrent] = nil
                let r = register(taskID: taskID, torrent: torrent, placed: true, userPaused: false, finishHandled: true)
                r.forceSeed = true
                applyTaskOptions(r)
                refresh(r)
            } else {
                // Being removed: libtorrent would call it a duplicate. Add it again once it is gone.
                seedWhenGone.insert(taskID)
            }
            return
        }
        do {
            try attach(task, paused: false, forceSeed: true)
        } catch {
            markFailed(taskID, error.localizedDescription)
        }
    }

    // MARK: Foreground / background

    /// Saves resume data, pauses the session and marks running entries `.needsForeground`.
    /// Blocks for at most about two seconds while libtorrent hands back resume data.
    public func enterBackground() {
        guard !isInBackground, !isShutDown else { return }
        isInBackground = true
        stopTicker()
        let requested = Set(running.values.compactMap { requestResumeData($0.torrent) ? $0.torrent : nil })
        session.pause()
        pumpAlerts(until: requested, upTo: 2)
        refreshAll()
        stats = [:]
        store.saveNow()
    }

    /// Resumes the session; entries go back to downloading or seeding.
    public func enterForeground() {
        guard isInBackground, !isShutDown else { return }
        isInBackground = false
        session.resume()
        pumpAlerts()
        refreshAll()
        startTicker()
    }

    /// Saves resume data and stops libtorrent. The engine cannot be used afterwards.
    public func shutdown() {
        guard !isShutDown else { return }
        stopTicker()
        let requested = Set(running.values.compactMap { requestResumeData($0.torrent) ? $0.torrent : nil })
        pumpAlerts(until: requested, upTo: 3)
        store.saveNow()
        isShutDown = true
        pump.engine = nil
        session.setAlertNotify(nil)
        session.shutdown()
        for cleanup in pendingCleanup.values { cleanup.paths.forEach { try? FileManager.default.removeItem(at: $0) } }
        pendingCleanup = [:]
        removeAfterResumeData = []
        running = [:]
        taskByTorrent = [:]
        stats = [:]
    }

    // MARK: Peers

    /// Connects a task's torrent to a peer directly (LAN peers, tests).
    @discardableResult
    public func connectPeer(_ taskID: UUID, host: String, port: Int) -> Bool {
        guard let r = running[taskID] else { return false }
        return session.connectPeer(r.torrent, host: host, port: port)
    }

    /// True while the task's torrent is in the libtorrent session.
    public func isInSession(_ taskID: UUID) -> Bool { running[taskID] != nil }

    /// libtorrent's own view of the task's torrent (checking, metadata, ...), nil when not in the session.
    public func torrentStatus(for taskID: UUID) -> TorrentStatus? {
        running[taskID].flatMap { session.status($0.torrent) }
    }

    /// A magnet link for the task's torrent while it is in the session.
    public func magnetLink(for taskID: UUID) -> String? {
        running[taskID].flatMap { session.magnetLink($0.torrent) }
    }

    // MARK: - Internals: bookkeeping

    private func checkOpen() throws {
        if isShutDown { throw TorrentError.sessionClosed }
    }

    private func mapDuplicate(_ error: Error) -> Error {
        if case TorrentError.duplicate(let torrent) = error, let taskID = taskByTorrent[torrent] {
            return TorrentError.alreadyAdded(taskID)
        }
        return error
    }

    @discardableResult
    private func register(taskID: UUID, torrent: TorrentID, placed: Bool, userPaused: Bool,
                          finishHandled: Bool) -> Running {
        let r = Running(taskID: taskID, torrent: torrent, placed: placed, userPaused: userPaused,
                        finishHandled: finishHandled)
        running[taskID] = r
        taskByTorrent[torrent] = taskID
        return r
    }

    private func unregister(_ r: Running) {
        running[r.taskID] = nil
        taskByTorrent[r.torrent] = nil
        stats[r.taskID] = nil
    }

    /// Adds a task that already exists in the store back into the session.
    private func attach(_ task: DownloadTask, paused: Bool, forceSeed: Bool = false) throws {
        let fm = FileManager.default
        let placeholder = task.entries.contains(where: Self.isPlaceholder)
        let savePath = placeholder ? incomingDir(task.id) : root(of: task)
        try? fm.createDirectory(at: savePath, withIntermediateDirectories: true)
        let magnet = task.entries.lazy.map(\.request.url).first { $0.scheme?.lowercased() == "magnet" }?.absoluteString
        var renames: [Int: String] = [:]
        if !placeholder {
            // Pin every file to the path the task shows, whatever the resume data says.
            for entry in task.entries {
                guard let index = Self.fileIndex(entry) else { continue }
                renames[index] = relativePath(of: entry, in: task)
            }
        }
        let params = TorrentAddParams(magnet: magnet, torrentData: try? Data(contentsOf: torrentFileURL(task.id)),
                                      resumeData: try? Data(contentsOf: resumeFileURL(task.id)),
                                      savePath: savePath.path, paused: paused, renamedFiles: renames)
        let torrent: TorrentID
        do {
            torrent = try session.add(params)
        } catch {
            throw mapDuplicate(error)
        }
        let finished = !placeholder && !task.entries.isEmpty
            && task.entries.allSatisfy { [.seeding, .completed].contains($0.state) }
        let r = register(taskID: task.id, torrent: torrent, placed: !placeholder, userPaused: paused,
                         finishHandled: finished)
        r.awaitingSelection = Self.selectionPending(task)
        r.forceSeed = forceSeed
        applyTaskOptions(r)
        if r.awaitingSelection { session.pause(torrent) }
        if placeholder, let status = session.status(torrent), status.hasMetadata { applyMetadata(r) }
        refresh(r)
    }

    // MARK: Metadata and file layout

    /// Turns the placeholder into real entries once the file list is known, picks a free folder
    /// (or file) name in the downloads root, renames libtorrent's files to match and moves them
    /// out of Incoming/. Until the move is confirmed nothing is reported as saved.
    private func applyMetadata(_ r: Running) {
        guard let task = store.task(r.taskID), task.entries.contains(where: Self.isPlaceholder),
              let files = session.files(r.torrent) else { return }
        let infoHash = session.infoHash(r.torrent) ?? ""
        let url = session.magnetLink(r.torrent).flatMap { URL(string: $0) } ?? task.entries[0].request.url
        let torrentName = session.name(r.torrent) ?? task.title
        let real = files.filter { !$0.isPad }
        var entries: [TaskEntry] = []
        var renames: [(Int, String)] = []
        let kind: TaskKind
        let folderName: String?
        let title: String
        var state: [String: JSONValue] = [:]
        if case .object(let saved)? = task.engineState { state = saved }
        // What the user named it in the new-task window.
        let wantedName = state.removeValue(forKey: Self.nameKey)?.stringValue
        let wantedTitle = state.removeValue(forKey: Self.titleKey)?.stringValue

        if real.count == 1, !real[0].path.contains("/") {
            let file = real[0]
            let name = uniqueTopLevelName(FileNames.sanitize(wantedName ?? file.path, fallback: "download"), isFolder: false,
                                          in: task.directory, excluding: task.id)
            if name != file.path { renames.append((file.index, name)) }
            entries.append(Self.entry(name: name, path: "", file: file, url: url, infoHash: infoHash))
            kind = .file
            folderName = nil
            title = wantedTitle ?? name
        } else {
            let base = FileNames.sanitize(wantedName ?? torrentName, fallback: "torrent")
            let folder = uniqueTopLevelName(base, isFolder: true, in: task.directory, excluding: task.id)
            var used = Set<String>()
            for file in real {
                var components = file.path.split(separator: "/").map(String.init)
                if components.count > 1 { components.removeFirst() } // the torrent's own root folder
                let leaf = FileNames.sanitize(components.removeLast(), fallback: "file")
                let sub = FileNames.sanitizePath(components.joined(separator: "/"))
                var name = leaf
                var n = 1
                while used.contains(Self.join(sub, name).lowercased()) {
                    name = Self.numbered(leaf, n, isFolder: false)
                    n += 1
                }
                used.insert(Self.join(sub, name).lowercased())
                let target = folder + "/" + Self.join(sub, name)
                if target != file.path { renames.append((file.index, target)) }
                entries.append(Self.entry(name: name, path: sub, file: file, url: url, infoHash: infoHash))
            }
            kind = .folder
            folderName = folder
            title = wantedTitle ?? base
        }

        if r.awaitingSelection {
            // Nothing is wanted until the user picks; stopped so no piece is even requested.
            session.prioritizeFiles(r.torrent, [UInt8](repeating: 0, count: files.count))
            session.pause(r.torrent)
        }
        for (index, path) in renames { session.renameFile(r.torrent, index: index, to: path) }
        r.fileCount = files.count
        let root = root(of: task)
        if let current = session.savePath(r.torrent),
           URL(fileURLWithPath: current).standardizedFileURL.path == root.standardizedFileURL.path {
            r.placed = true
        } else {
            move(r, to: root)
        }
        store.update(task.id) {
            $0.kind = kind
            $0.folderName = folderName
            $0.title = title
            $0.entries = entries
            $0.engineState = state.isEmpty ? nil : .object(state)
        }
        requestResumeData(r.torrent) // persists the metadata and the renames
    }

    /// A name that is free in `directory` (the downloads root for nil) and not claimed by another task.
    private func uniqueTopLevelName(_ base: String, isFolder: Bool, in directory: String?, excluding taskID: UUID) -> String {
        var taken = Set<String>()
        let place = FileNames.sanitizePath(directory ?? "").lowercased()
        for task in store.tasks where task.id != taskID
            && FileNames.sanitizePath(task.directory ?? "").lowercased() == place {
            if let folder = task.folderName { taken.insert(folder.lowercased()) }
            if task.kind == .file {
                for entry in task.entries {
                    if let saved = entry.savedPath {
                        let inside = place.isEmpty ? saved[...] : saved.dropFirst(place.count + 1)
                        taken.insert(String(inside.split(separator: "/").first ?? "").lowercased())
                    } else if !entry.name.isEmpty {
                        taken.insert(entry.name.lowercased())
                    }
                }
            }
        }
        let fm = FileManager.default
        var candidate = base
        var n = 1
        while taken.contains(candidate.lowercased())
            || fm.fileExists(atPath: layout.directory(directory).appendingPathComponent(candidate).path) {
            candidate = Self.numbered(base, n, isFolder: isFolder)
            n += 1
        }
        return candidate
    }

    /// "name (n).ext" for files, "name (n)" for folders.
    private static func numbered(_ name: String, _ n: Int, isFolder: Bool) -> String {
        let ext = (name as NSString).pathExtension
        if isFolder || ext.isEmpty || ext == name { return "\(name) (\(n))" }
        return "\((name as NSString).deletingPathExtension) (\(n)).\(ext)"
    }

    private static func join(_ dir: String, _ name: String) -> String { dir.isEmpty ? name : dir + "/" + name }

    /// Where an entry's file is, relative to the task's folder (`root(of:)`): libtorrent's path for it.
    private func relativePath(of entry: TaskEntry, in task: DownloadTask) -> String {
        let inner = Self.join(FileNames.sanitizePath(entry.path), FileNames.sanitize(entry.name))
        if task.kind == .folder, let folder = task.folderName { return folder + "/" + inner }
        return inner
    }

    /// What `cancel(deleteFiles: true)` removes from the downloads root.
    private func downloadedItems(of task: DownloadTask) -> [URL] {
        if task.entries.contains(where: Self.isPlaceholder) { return [] }
        if task.kind == .folder, let folder = task.folderName {
            return [root(of: task).appendingPathComponent(folder, isDirectory: true)]
        }
        return task.entries.map { root(of: task).appendingPathComponent(relativePath(of: $0, in: task)) }
    }

    // MARK: Entries

    private static let fileLabel = "bt.file"
    private static let placeholderLabel = "bt.placeholder"
    private static let infoHashLabel = "bt.infohash"

    private static func placeholder(url: URL, infoHash: String) -> TaskEntry {
        var entry = TaskEntry(name: placeholderName, request: TaskRequest(
            url: url, labels: [placeholderLabel: "1", infoHashLabel: infoHash]))
        entry.state = .downloading
        return entry
    }

    private static func entry(name: String, path: String, file: TorrentFile, url: URL, infoHash: String) -> TaskEntry {
        var entry = TaskEntry(name: name, path: path, request: TaskRequest(
            url: url, labels: [fileLabel: String(file.index), infoHashLabel: infoHash]), expectedBytes: file.size)
        entry.state = .downloading
        return entry
    }

    static func isPlaceholder(_ entry: TaskEntry) -> Bool { entry.request.labels[placeholderLabel] != nil }

    static func fileIndex(_ entry: TaskEntry) -> Int? { entry.request.labels[fileLabel].flatMap { Int($0) } }

    // MARK: Progress

    private func startTicker() {
        guard ticker == nil, !isShutDown else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    private func tick() {
        guard !isShutDown, !isInBackground else { return }
        pumpAlerts()
        refreshAll()
        if Date().timeIntervalSince(lastResumeSweep) >= options.resumeSaveInterval {
            lastResumeSweep = Date()
            for r in running.values { session.saveResumeData(r.torrent, onlyIfModified: true) }
        }
    }

    private func refreshAll() {
        guard !isShutDown else { return }
        for status in session.statuses() {
            guard let taskID = taskByTorrent[status.torrent], let r = running[taskID] else { continue }
            refresh(r, status)
        }
    }

    private func refresh(_ r: Running) {
        guard !isShutDown, let status = session.status(r.torrent) else { return }
        refresh(r, status)
    }

    /// Brings the task's entries (progress, state, saved path) and stats in line with libtorrent.
    private func refresh(_ r: Running, _ st: TorrentStatus) {
        guard let task = store.task(r.taskID) else {
            // The app dropped the task without cancel(): let go of the torrent, keep the files.
            unregister(r)
            pendingCleanup[r.torrent] = Cleanup(paths: [incomingDir(r.taskID)], afterDelete: false)
            session.remove(r.torrent)
            return
        }
        if st.hasMetadata, task.entries.contains(where: Self.isPlaceholder) {
            applyMetadata(r)
            return
        }
        var progress: [Int64]?
        if st.hasMetadata, r.placed, !st.isChecking, st.totalWantedDone != r.lastDone || r.lastDone < 0 {
            progress = session.fileProgress(r.torrent, expectedCount: max(r.fileCount, 1))
            if let progress { r.lastDone = st.totalWantedDone; r.fileCount = progress.count }
        }
        // With every file skipped libtorrent calls the torrent finished: not before a selection.
        let finished = st.isFinished && st.hasMetadata && r.placed && !st.isChecking && !r.awaitingSelection

        var entries = task.entries
        for i in entries.indices {
            var e = entries[i]
            if let index = Self.fileIndex(e), let progress, index < progress.count { e.receivedBytes = progress[index] }
            if finished, let size = e.expectedBytes { e.receivedBytes = size }
            let complete = !Self.isPlaceholder(e) && r.placed && (e.expectedBytes.map { e.receivedBytes >= $0 } ?? false)
            if complete, e.savedPath == nil {
                e.savedPath = Self.join(FileNames.sanitizePath(task.directory ?? ""), relativePath(of: e, in: task))
            }
            if st.isChecking && !isInBackground && !r.userPaused && st.error == nil {
                // Keep what the entry showed before (e.g. seeding) while libtorrent re-checks.
            } else {
                e.state = state(complete: complete, finished: finished, status: st, r)
            }
            e.error = e.state == .failed ? (r.failure ?? st.error ?? e.error)
                : e.state == .needsUser && r.awaitingSelection ? Self.selectFilesMessage : nil
            entries[i] = e
        }
        if entries != task.entries { store.update(task.id) { $0.entries = entries } }

        let ratio = st.totalWanted > 0 ? Double(st.allTimeUpload) / Double(st.totalWanted) : 0
        if !isInBackground {
            let s = TorrentStats(downloadRate: st.downloadRate, uploadRate: st.uploadRate, peers: st.peers,
                                 seeds: st.seeds, downloadedBytes: st.allTimeDownload,
                                 uploadedBytes: st.allTimeUpload, shareRatio: ratio)
            if stats[r.taskID] != s { stats[r.taskID] = s }
        }

        let seeding = seeds(r)
        if finished, !r.finishHandled {
            r.finishHandled = true
            requestResumeData(r.torrent)
            if !seeding { stopSeeding(r.taskID) }
        } else if finished, !r.userPaused, !seeding
                    || (!r.forceSeed && options.shareRatioLimit.map { ratio >= $0 } ?? false) {
            // Seeding was turned off, or the share ratio reached the limit.
            stopSeeding(r.taskID)
        }
    }

    private func state(complete: Bool, finished: Bool, status st: TorrentStatus, _ r: Running) -> TaskState {
        if r.awaitingSelection { return st.hasMetadata ? .needsUser : .downloading }
        if r.userPaused { return finished || !complete ? .paused : .completed }
        if r.failure != nil || st.error != nil { return complete && !finished ? .completed : .failed }
        if isInBackground { return complete && !finished ? .completed : .needsForeground }
        if finished { return seeds(r) ? .seeding : .completed }
        if complete { return .completed }
        if st.isPaused, st.isAutoManaged { return .queued } // waiting in libtorrent's queue
        return .downloading
    }

    private func markCompleted(_ taskID: UUID) {
        store.update(taskID) { t in
            for i in t.entries.indices {
                if let size = t.entries[i].expectedBytes { t.entries[i].receivedBytes = size }
                t.entries[i].state = .completed
                t.entries[i].error = nil
            }
        }
    }

    private func markFailed(_ taskID: UUID, _ message: String) {
        store.update(taskID) { t in
            for i in t.entries.indices where t.entries[i].state != .completed {
                t.entries[i].state = .failed
                t.entries[i].error = message
            }
        }
    }

    // MARK: Alerts

    fileprivate func pumpAlerts() {
        guard !isShutDown else { return }
        for alert in session.popAlerts() { handle(alert) }
    }

    /// Handles alerts until the resume data of `torrents` has come back or `seconds` have passed.
    private func pumpAlerts(until torrents: Set<TorrentID>, upTo seconds: TimeInterval) {
        pumpAlerts()
        let deadline = Date().addingTimeInterval(seconds)
        while !torrents.isDisjoint(with: awaitingResumeData.keys), Date() < deadline {
            if session.waitForAlert(timeout: min(0.1, max(0.01, deadline.timeIntervalSinceNow))) { pumpAlerts() }
        }
    }

    private func handle(_ alert: TorrentAlert) {
        let r = taskByTorrent[alert.torrent].flatMap { running[$0] }
        switch alert.kind {
        case .listenSucceeded:
            let port = session.listenPort
            if port != 0, port != listenPort { listenPort = port }
        case .listenFailed:
            NSLog("TorrentEngine: listen failed on \(alert.path ?? "?"):\(alert.port): \(alert.error ?? "")")
        case .metadataReceived:
            if let r { applyMetadata(r) }
        case .storageMoved:
            if let r {
                r.moves = max(r.moves - 1, 0)
                guard r.moves == 0 else { break }
                r.placed = true
                r.lastDone = -1
                try? FileManager.default.removeItem(at: incomingDir(r.taskID))
                refresh(r)
            }
        case .storageMoveFailed:
            if let r {
                r.moves = max(r.moves - 1, 0)
                r.failure = "無法把檔案移到下載資料夾：\(alert.error ?? "")"
                session.pause(r.torrent)
                refresh(r)
            }
        case .resumeData, .resumeDataFailed:
            let taskID = awaitingResumeData.removeValue(forKey: alert.torrent) ?? taskByTorrent[alert.torrent]
            if alert.kind == .resumeData, let taskID, store.task(taskID) != nil, let data = alert.data {
                writeResumeData(data, for: taskID)
            }
            if removeAfterResumeData.remove(alert.torrent) != nil { session.remove(alert.torrent) }
        case .finished, .fileCompleted, .checked, .stateChanged, .paused, .resumed, .torrentError, .fileError:
            if let r { refresh(r) }
        case .removed:
            if !removeAfterResumeData.contains(alert.torrent) { awaitingResumeData[alert.torrent] = nil }
            // Without delete_files libtorrent is done with the torrent here.
            if let cleanup = pendingCleanup[alert.torrent], !cleanup.afterDelete {
                pendingCleanup[alert.torrent] = nil
                cleanup.paths.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            if let taskID = leaving.first(where: { $0.value == alert.torrent })?.key {
                leaving[taskID] = nil
                if seedWhenGone.remove(taskID) != nil { startSeeding(taskID) }
            }
        case .deleted, .deleteFailed:
            if let cleanup = pendingCleanup.removeValue(forKey: alert.torrent) {
                cleanup.paths.forEach { try? FileManager.default.removeItem(at: $0) }
            }
        default:
            break
        }
    }

    @discardableResult
    private func requestResumeData(_ torrent: TorrentID) -> Bool {
        guard let taskID = taskByTorrent[torrent], session.saveResumeData(torrent) else { return false }
        awaitingResumeData[torrent] = taskID
        return true
    }

    // MARK: Files

    private var torrentsDir: URL { layout.supportRoot.appendingPathComponent("Torrents", isDirectory: true) }
    private func resumeFileURL(_ taskID: UUID) -> URL { torrentsDir.appendingPathComponent(taskID.uuidString + ".resume") }
    private func torrentFileURL(_ taskID: UUID) -> URL { torrentsDir.appendingPathComponent(taskID.uuidString + ".torrent") }
    /// A magnet's save path until its file names are settled. Never holds more than a few blocks.
    private func incomingDir(_ taskID: UUID) -> URL {
        torrentsDir.appendingPathComponent("Incoming", isDirectory: true)
            .appendingPathComponent(taskID.uuidString, isDirectory: true)
    }

    private func writeResumeData(_ data: Data, for taskID: UUID) {
        do {
            try FileManager.default.createDirectory(at: torrentsDir, withIntermediateDirectories: true)
            try data.write(to: resumeFileURL(taskID), options: .atomic)
        } catch {
            NSLog("TorrentEngine: saving resume data failed: \(error)")
        }
    }

    /// Deletes resume data, .torrent copies and Incoming/ folders of tasks that no longer exist.
    private func removeOrphanedState(known: Set<UUID>) {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: torrentsDir, includingPropertiesForKeys: nil) {
            for item in items where ["resume", "torrent"].contains(item.pathExtension) {
                if let id = UUID(uuidString: item.deletingPathExtension().lastPathComponent), !known.contains(id) {
                    try? fm.removeItem(at: item)
                }
            }
        }
        let incoming = torrentsDir.appendingPathComponent("Incoming", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil) {
            for item in items {
                guard let id = UUID(uuidString: item.lastPathComponent) else { continue }
                let stillNeeded = running[id].map { !$0.placed } ?? false
                if !stillNeeded { try? fm.removeItem(at: item) }
            }
        }
    }
}

/// Coalesces libtorrent's alert notifications (from its own thread) into one main-actor pump.
private final class AlertPump: @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled = false
    weak var engine: TorrentEngine?

    func signal() {
        lock.lock()
        defer { lock.unlock() }
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [self] in
            lock.lock()
            scheduled = false
            lock.unlock()
            MainActor.assumeIsolated { engine?.pumpAlerts() }
        }
    }
}
