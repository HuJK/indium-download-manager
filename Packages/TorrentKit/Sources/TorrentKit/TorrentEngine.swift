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
/// What a torrent consists of is known before it starts: `add` finds out, and the user chooses from it.
///
/// The app calls, all on the main actor:
/// - `restore()` once after launch, to re-add unfinished and seeding torrents from the store;
/// - `add` / `start` / `pause` / `cancel` (DownloadEngine), `stopSeeding` for seeding tasks;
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
        /// How long nothing comes and nobody is left before all are asked once more. Twice as long each time.
        public var askAgainAfter: TimeInterval

        public init(session: TorrentSettings = .default, seedingEnabled: Bool = true,
                    shareRatioLimit: Double? = nil, resumeSaveInterval: TimeInterval = 60, askAgainAfter: TimeInterval = 15) {
            self.session = session
            self.seedingEnabled = seedingEnabled
            self.shareRatioLimit = shareRatioLimit
            self.resumeSaveInterval = resumeSaveInterval
            self.askAgainAfter = askAgainAfter
        }

        /// Local-only session (127.0.0.1, no DHT/LSD/UPnP/NAT-PMP), for tests.
        public static func localOnly(host: String = "127.0.0.1", port: Int = 0) -> Options {
            Options(session: .localOnly(host: host, port: port))
        }
    }

    /// `engineState`: how many files the torrent has, with those the user did not take.
    private static let countKey = "files"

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
    /// What of a task's files is played (`priority`).
    @ObservationIgnored private var wanted: [UUID: [WantedFile]] = [:]
    /// Finished torrents on their way out of the session (stopSeeding): task -> torrent, until REMOVED.
    @ObservationIgnored private var leaving: [UUID: TorrentID] = [:]
    /// Tasks to seed again as soon as their old torrent has left the session.
    @ObservationIgnored private var seedWhenGone: Set<UUID> = []
    /// The same for unfinished ones.
    @ObservationIgnored private var startWhenGone: Set<UUID> = []
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastResumeSweep = Date()
    @ObservationIgnored private var isShutDown = false
    @ObservationIgnored private let pump = AlertPump()
    /// Torrents that are only asked for their files, and what others consist of that no task has yet.
    @ObservationIgnored private var lookups: [TorrentID: Lookup] = [:]
    @ObservationIgnored private var known: [Contents] = []
    /// Tasks whose torrent is not known yet.
    @ObservationIgnored private var listing: [UUID: Task<Void, Never>] = [:]
    /// Fetches a .torrent file from its address, under the task's rules.
    @ObservationIgnored public var fetchTorrent: ((TaskRequest, NetworkPolicy) async throws -> Data)?

    private struct Cleanup {
        var paths: [URL]
        /// Removed with delete_files: wait for libtorrent's DELETED alert, not REMOVED.
        var afterDelete: Bool
    }

    /// Since when there is nobody to ask, and how often all were asked once more since a piece came that is right.
    private struct Alone {
        var since: Date?
        var tries = 0
        var pieces = 0
        /// Whether a wrong piece came since the last time, and how often one did.
        var isWrong = false
        var wrongTries = 0
    }

    /// Per-task runtime state for a torrent that is in the session.
    private final class Running {
        let taskID: UUID
        let torrent: TorrentID
        var userPaused: Bool
        /// The finish (seed or complete) has been handled.
        var finishHandled: Bool
        var lastDone: Int64 = -1
        var fileCount = 0
        /// The user asked to seed (`startSeeding`): it seeds whatever the settings say, until stopped.
        var forceSeed = false
        /// Trackers from the task options already handed to libtorrent.
        var addedTrackers: Set<String> = []
        /// Why a write failed, how often it was tried again since something came, and when last.
        var writeError: String?
        var writeTries = 0
        var triedToWrite = Date.distantPast
        var alone = Alone()
        /// Why it has failed, when that was found here and not by libtorrent.
        var failure: String?

        init(taskID: UUID, torrent: TorrentID, userPaused: Bool, finishHandled: Bool) {
            self.taskID = taskID
            self.torrent = torrent
            self.userPaused = userPaused
            self.finishHandled = finishHandled
        }
    }

    public init(store: TaskStore, layout: StorageLayout, options: Options = Options()) throws {
        self.store = store
        self.layout = layout
        self.options = options
        for folder in [layout.downloadsRoot, layout.stagingDir, layout.supportRoot] { TorrentSession.allow(folder: folder) }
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
        switch message {
        case .options(let changed):
            let choice = changed["seeding"] == nil ? nil : taskOptions(taskID).seeding
            guard let r = running[taskID] else {
                // It is done, and the user wants it to seed after all.
                if let choice, choice == .on || choice == .global && options.seedingEnabled { startSeeding(taskID) }
                return
            }
            if let choice { r.forceSeed = choice == .on }
            applyTaskOptions(r)
            refresh(r)
        case .descriptor(let descriptor): running[taskID].map { session.setRules($0.torrent, descriptor.firewall ?? []) }
        case .again: running[taskID].map(lookAgain)
        case .action, .leftOut, .renamed: break
        }
    }

    /// Files are gone that libtorrent believes to have (`filesAgain`): it looks, and gets them.
    private func lookAgain(_ r: Running) {
        guard store.task(r.taskID)?.filesAgain != nil else { return }
        store.update(r.taskID) { $0.filesAgain = nil }
        (r.finishHandled, r.lastDone, r.userPaused) = (false, -1, false)
        session.forceRecheck(r.torrent)
        session.resume(r.torrent)
        requestResumeData(r.torrent)
    }

    public func endSeeding(_ taskID: UUID) {
        // Its page says so, too.
        store.update(taskID) { task in
            var descriptor = task.effectiveDescriptor
            descriptor.options["seeding"] = .string(TorrentTaskOptions.Seeding.off.rawValue)
            task.descriptor = descriptor
        }
        stopSeeding(taskID)
    }

    // MARK: Playing, and the user's changes to the files

    /// The file that plays before everything, the bytes it needs next first; then the one that plays after it.
    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        let before = ranks(taskID)
        wanted[taskID] = files.isEmpty ? nil : files
        guard let r = running[taskID] else { return }
        if before != ranks(taskID) { applyPriorities(r) }
        hurry(r)
    }

    private func ranks(_ taskID: UUID) -> [UUID: Int] { Dictionary((wanted[taskID] ?? []).map { ($0.entry, $0.rank) }) { first, _ in first } }

    private func hurry(_ r: Running) {
        session.hurry(r.torrent, (wanted[r.taskID] ?? []).flatMap { file in
            index(of: file.entry, in: r.taskID).map { index in file.ranges.map { (index: index, bytes: $0) } } ?? []
        })
    }

    private func index(of entry: UUID, in taskID: UUID) -> Int? { store.task(taskID)?.entries.first { $0.id == entry }.flatMap { Self.fileIndex($0) } }

    /// The task's files are wanted, those that are played more, but less than the parts a player needs next (`hurry`: 7, the most there
    /// is); the files that are not the task's are not.
    private func priorities(of task: DownloadTask, count: Int) -> [UInt8] {
        var priorities = [UInt8](repeating: 0, count: count)
        let ranks = ranks(task.id)
        for entry in task.entries {
            guard let index = Self.fileIndex(entry), index < count else { continue }
            priorities[index] = ranks[entry.id].map { $0 == 1 ? 6 : 5 } ?? 4
        }
        return priorities
    }

    private func applyPriorities(_ r: Running) {
        guard let task = store.task(r.taskID), let count = session.files(r.torrent)?.count else { return }
        session.prioritizeFiles(r.torrent, priorities(of: task, count: count))
    }

    public var playsUnfinished: Bool { true }

    public func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart? {
        guard let r = running[taskID], let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }),
              let index = Self.fileIndex(entry) else { return nil }
        let ready = session.readyBytes(r.torrent, index: index, from: offset)
        return ready > 0 ? ReadablePart(file: root(of: task).appendingPathComponent(relativePath(of: entry, in: task)), bytes: ready) : nil
    }

    public var handles: Set<EngineAbility> { [.leaveOut, .rename, .again] }

    /// libtorrent moves the file, and keeps on serving it.
    public func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange {
        guard let r = running[taskID], let task = store.task(taskID), let index = index(of: entryID, in: taskID) else { return .refused }
        let inside = task.kind == .folder ? task.folderName.map { $0 + "/" + path } ?? path : path
        guard session.renameFile(r.torrent, index: index, to: inside) else { return .refused }
        requestResumeData(r.torrent)
        return .done
    }

    public func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange {
        guard let r = running[taskID], let task = store.task(taskID) else { return .refused }
        let going = task.entries.filter { entryIDs.contains($0.id) }
        guard var priorities = session.filePriorities(r.torrent) else { return .refused }
        for case let index? in going.map({ Self.fileIndex($0) }) where index < priorities.count { priorities[index] = 0 }
        session.prioritizeFiles(r.torrent, priorities)
        for entry in going { try? FileManager.default.removeItem(at: root(of: task).appendingPathComponent(relativePath(of: entry, in: task))) }
        // It believes it has them, and would fail on serving them.
        if going.contains(where: { $0.receivedBytes > 0 }) { session.forceRecheck(r.torrent) }
        r.lastDone = -1
        requestResumeData(r.torrent)
        return .done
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

    // MARK: What a torrent consists of

    /// A torrent's files, and what libtorrent needs to begin with them at once.
    private struct Contents {
        var infoHash: String
        var magnet: URL
        var name: String
        /// Without the padding between them.
        var files: [TorrentFile]
        /// With it.
        var count: Int
        /// The .torrent file, or resume data: what peers said, and who they are.
        var data: Data
        var isFile: Bool
    }

    /// A torrent that is in the session for its list of files: it belongs to no task, and downloads nothing.
    private final class Lookup {
        let torrent: TorrentID
        let folder: URL
        /// How many wait for it.
        var askers = 1
        var contents: Contents?
        var error: String?
        var isLeaving = false
        var alone = Alone()

        init(_ torrent: TorrentID, _ folder: URL) {
            self.torrent = torrent
            self.folder = folder
        }
    }

    /// A magnet link, the address of a .torrent file, or the file itself: the files in it.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        let contents = try await contents(of: offer.request, offer.file, rules: [], trackers: TorrentTaskOptions(offer.options).trackers)
        known.removeAll { $0.infoHash == contents.infoHash }
        known = known.suffix(15) + [contents]
        return Self.answer(contents, offer.request)
    }

    private static func answer(_ contents: Contents, _ request: TaskRequest) -> EngineAnswer {
        let isOne = contents.files.count == 1 && !contents.files[0].path.contains("/")
        return EngineAnswer(name: isOne ? nil : contents.name, files: contents.files.map { file in
            var place = file.path.split(separator: "/").map(String.init)
            if place.count > 1 { place.removeFirst() } // the torrent's own root folder
            var request = request
            request.labels[fileLabel] = String(file.index)
            request.labels[infoHashLabel] = contents.infoHash
            return ResolvedFile(name: FileNames.sanitize(place.popLast() ?? "", fallback: "file"), path: FileNames.sanitizePath(place.joined(separator: "/")),
                                size: file.size, request: request)
        })
    }

    private func contents(of request: TaskRequest, _ file: PickedFile?, rules: [FirewallRules], trackers: [String]) async throws -> Contents {
        if let hash = request.labels[Self.infoHashLabel], let contents = known.first(where: { $0.infoHash == hash }) { return contents }
        // However many files there are, none is downloaded.
        var params = TorrentAddParams(savePath: "", filePriorities: [UInt8](repeating: 0, count: 1 << 17))
        params.rules = rules
        if let file {
            params.torrentData = try file.read(0, Int(min(file.size, Int64(PickedFile.largestPiece))))
        } else if request.url.scheme?.lowercased() == "magnet" {
            params.magnet = request.url.absoluteString
        } else {
            guard let fetchTorrent else { throw TorrentError.invalidTorrent(L("Couldn't download the torrent file")) }
            params.torrentData = try await fetchTorrent(request, NetworkPolicy(layers: rules))
        }
        params.paused = params.torrentData != nil
        var mine: Lookup?
        defer {
            if let mine, lookups[mine.torrent] === mine {
                mine.askers -= 1
                if mine.askers == 0 { drop(mine) }
            }
        }
        // It has left the session once this returns: the task can add it.
        while true {
            try Task.checkCancellation()
            try checkOpen()
            if let lookup = mine, lookups[lookup.torrent] !== lookup {
                if let contents = lookup.contents { return contents }
                mine = nil // somebody who has the .torrent file took its place
            }
            if mine == nil { mine = try look(params, trackers) }
            if let error = mine?.error { throw TorrentError.invalidTorrent(error) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Nil: another one of the same torrent is about to leave the session.
    private func look(_ params: TorrentAddParams, _ trackers: [String]) throws -> Lookup? {
        let folder = incomingDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var params = params
        params.savePath = folder.path
        do {
            let lookup = Lookup(try session.add(params), folder)
            lookups[lookup.torrent] = lookup
            if !trackers.isEmpty { session.addTrackers(lookup.torrent, trackers) }
            if let data = params.torrentData { found(lookup, data, isFile: true) }
            return lookup
        } catch {
            try? FileManager.default.removeItem(at: folder)
            guard case TorrentError.duplicate(let torrent) = error else { throw error }
            if let other = lookups[torrent], !other.isLeaving {
                if params.torrentData == nil {
                    other.askers += 1
                    return other
                }
                drop(other)
            } else if let taskID = taskByTorrent[torrent] {
                // The link may know peers: useful when no tracker or DHT finds them again.
                for case let peer? in params.magnet.flatMap({ URLComponents(string: $0)?.queryItems })?.filter({ $0.name == "x.pe" }).map(\.value) ?? [] {
                    guard let colon = peer.lastIndex(of: ":"), let port = Int(peer[peer.index(after: colon)...]) else { continue }
                    connectPeer(taskID, host: peer[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: port)
                }
                throw UserFacingError(L("This torrent is already in the download list: \(store.task(taskID)?.title ?? "")"))
            }
            return nil
        }
    }

    private func found(_ lookup: Lookup, _ data: Data, isFile: Bool) {
        if let files = session.files(lookup.torrent), let hash = session.infoHash(lookup.torrent) {
            lookup.contents = Contents(infoHash: hash, magnet: session.magnetLink(lookup.torrent).flatMap { URL(string: $0) } ?? URL(string: "magnet:?xt=urn:btih:\(hash)")!,
                                       name: FileNames.sanitize(session.name(lookup.torrent) ?? "", fallback: "torrent"),
                                       files: files.filter { !$0.isPad }, count: files.count, data: data, isFile: isFile)
        }
        drop(lookup)
    }

    private func drop(_ lookup: Lookup) {
        guard !lookup.isLeaving else { return }
        lookup.isLeaving = true
        pendingCleanup[lookup.torrent] = Cleanup(paths: [lookup.folder], afterDelete: false)
        session.remove(lookup.torrent)
    }

    /// The torrent's files are the task's: what libtorrent needs is kept with it, and it begins.
    private func fill(_ taskID: UUID, _ contents: Contents) {
        guard var task = store.task(taskID), let first = task.entries.first else { return }
        do {
            try FileManager.default.createDirectory(at: torrentsDir, withIntermediateDirectories: true)
            try contents.data.write(whole: contents.isFile ? torrentFileURL(taskID) : resumeFileURL(taskID))
            if task.entries.contains(where: { Self.fileIndex($0) == nil }) {
                // Made with a link only (a subtask): all files.
                let made = try NewTask([(EnginePlan(ref, EngineOffer(first.request), Self.answer(contents, first.request)), nil)], source: task.source).task
                (task.kind, task.entries) = (made.kind, made.entries)
                if made.kind == .folder {
                    task.folderName = freeName(first.name.isEmpty ? made.folderName ?? contents.name : first.name, isFolder: true, for: task)
                    if !task.hasOwnTitle { task.title = task.folderName! }
                } else if !first.name.isEmpty {
                    task.entries[0].name = first.name
                }
            } else if first.request.labels[Self.infoHashLabel] != contents.infoHash {
                throw UserFacingError(L("There is another torrent at this address now. Add it again"))
            }
        } catch { return markFailed(taskID, error.localizedDescription) }
        if task.kind == .file, task.entries.count == 1 {
            // It is written where it stays.
            let name = freeName(task.entries[0].name, isFolder: false, for: task)
            if !task.hasOwnTitle { task.title = name }
            task.entries[0].name = name
        }
        for i in task.entries.indices {
            task.entries[i].request = TaskRequest(url: contents.magnet, labels: task.entries[i].request.labels)
            task.entries[i].state = .downloading
            task.entries[i].error = nil
        }
        task.engineState = .object([Self.countKey: .number(Double(contents.count))])
        store.update(taskID) { $0 = task }
        known.removeAll { $0.infoHash == contents.infoHash }
        attachNow(task)
    }

    /// Where the task's folder (or file) goes: the downloads root, or the folder the user picked in it.
    private func root(of task: DownloadTask) -> URL {
        let root = layout.directory(for: task)
        if task.outside != nil { TorrentSession.allow(folder: layout.root(for: task)) }
        return root
    }

    /// Whether the disk a task saves to is connected.
    private func hasDisk(_ task: DownloadTask) -> Bool { task.outside.map { layout.places.url($0) != nil } ?? true }

    /// The disk is gone, and with it all libtorrent has open there. The torrent leaves the session; what is unfinished is added
    /// anew when the disk is back (the coordinator starts it), and checked then. What only seeded is complete.
    private func lostDisk(_ r: Running, _ task: DownloadTask) {
        unregister(r)
        leaving[task.id] = r.torrent
        session.remove(r.torrent)
        endWithoutDisk(task)
    }

    private func endWithoutDisk(_ task: DownloadTask) {
        if !task.entries.isEmpty, task.entries.allSatisfy({ [.seeding, .completed].contains($0.state) }) { return markCompleted(task.id) }
        if task.state != .paused { markFailed(task.id, layout.obstacle(task)?.message ?? "") }
    }

    /// Re-adds the libtorrent tasks that seed, and the paused ones, which stay so. All others wait to be started. Call once after launch.
    /// - Parameter held: tasks that stay out of the session until the user resumes them: one of them may have ended the app.
    public func restore(without held: Set<UUID> = []) {
        guard !isShutDown else { return }
        let ours = store.allTasks.filter { $0.engine.id == ref.id }
        for task in ours where !held.contains(task.id) && running[task.id] == nil && task.runsOnEngine
            && !task.isWaitingInQueue && [.seeding, .paused].contains(task.state) {
            guard hasDisk(task) else {
                endWithoutDisk(task)
                continue
            }
            guard hasTorrent(task) else { continue }
            do {
                try attach(task, paused: task.state == .paused)
            } catch {
                markFailed(task.id, error.localizedDescription)
            }
        }
        removeOrphanedState(known: Set(ours.map(\.id)))
        refreshAll()
    }

    // MARK: DownloadEngine

    public func start(_ message: EngineStart) { start(message.taskID, message.file) }

    public func start(_ taskID: UUID) { start(taskID, nil) }

    /// Resumes a paused, failed or waiting task. A task that is not in the session (it is new, or restoring it failed) is
    /// added. Completed tasks are left alone: see `startSeeding`.
    private func start(_ taskID: UUID, _ file: PickedFile?) {
        if let r = running[taskID] {
            r.userPaused = false
            r.writeTries = 0
            r.failure = nil
            session.resume(r.torrent)
            if r.alone.tries > 0 { session.tryPeersAgain(r.torrent) }
            r.alone = Alone()
            refresh(r)
            return
        }
        if listing[taskID] != nil {
            return store.update(taskID) { task in
                for i in task.entries.indices where task.entries[i].state == .queued { task.entries[i].state = isInBackground ? .needsForeground : .downloading }
            }
        }
        guard let task = store.task(taskID), task.engine.id == ref.id, task.state != .completed, let request = task.entries.first?.request else { return }
        if leaving[taskID] != nil {
            startWhenGone.insert(taskID)
            return
        }
        if hasTorrent(task) { return attachNow(task) }
        if let hash = request.labels[Self.infoHashLabel], let contents = known.first(where: { $0.infoHash == hash }) { return fill(taskID, contents) }
        store.update(taskID) { task in
            for i in task.entries.indices where task.entries[i].state != .completed {
                task.entries[i].state = isInBackground ? .needsForeground : .downloading
                task.entries[i].error = nil
            }
        }
        store.setLiveProgress(taskID, EngineProgress(receivedBytes: 0, phase: L("Getting torrent info...")))
        let rules = task.descriptor?.firewall ?? [], trackers = taskOptions(taskID).trackers
        listing[taskID] = Task { @MainActor [weak self] in
            let result: Result<Contents, Error>
            do {
                guard let found = try await self?.contents(of: request, file, rules: rules, trackers: trackers) else { return }
                result = .success(found)
            } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.stopListing(taskID)
            switch result {
            case .success(let contents): self.fill(taskID, contents)
            case .failure(let error): self.markFailed(taskID, error.localizedDescription)
            }
        }
    }

    private func stopListing(_ taskID: UUID) {
        guard let work = listing.removeValue(forKey: taskID) else { return }
        work.cancel()
        store.setLiveProgress(taskID, nil)
    }

    /// Whether libtorrent's own data for the task is here.
    private func hasTorrent(_ task: DownloadTask) -> Bool {
        task.entries.allSatisfy { Self.fileIndex($0) != nil }
            && [resumeFileURL(task.id), torrentFileURL(task.id)].contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func attachNow(_ task: DownloadTask) {
        do {
            try attach(task, paused: false)
        } catch {
            markFailed(task.id, error.localizedDescription)
        }
    }

    public func pause(_ taskID: UUID) {
        stopListing(taskID)
        guard let r = running[taskID] else {
            store.update(taskID) { t in
                for i in t.entries.indices where [.queued, .downloading, .needsForeground].contains(t.entries[i].state) {
                    t.entries[i].state = .paused
                }
            }
            return
        }
        if let task = store.task(taskID), !hasDisk(task) { return lostDisk(r, task) }
        r.userPaused = true
        session.pause(r.torrent)
        requestResumeData(r.torrent)
        refresh(r)
    }

    /// Removes the task. With `deleteFiles`, its folder (or file) is deleted from the downloads root.
    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        let task = store.task(taskID)
        stopListing(taskID)
        let cleanup = deleteFiles ? task.map(downloadedItems) ?? [] : []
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
        startWhenGone.remove(taskID)
        Records.shared.remove(resumeFileURL(taskID))
        try? FileManager.default.removeItem(at: torrentFileURL(taskID))
        store.remove(taskID)
        wanted[taskID] = nil
    }

    // MARK: Seeding

    /// Stops uploading a finished torrent: it leaves the session, the files stay, the task is `.completed`.
    public func stopSeeding(_ taskID: UUID) {
        guard let r = running[taskID], let status = session.status(r.torrent), status.isFinished else { return }
        unregister(r)
        if store.task(taskID)?.subtask == nil { markCompleted(taskID) }
        leaving[taskID] = r.torrent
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
                let r = register(taskID: taskID, torrent: torrent, userPaused: false, finishHandled: true)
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
        setListing(from: .downloading, to: .needsForeground)
        stats = [:]
        store.saveNow()
    }

    /// Resumes the session; entries go back to downloading or seeding.
    public func enterForeground() {
        guard isInBackground, !isShutDown else { return }
        isInBackground = false
        // Those that wait for a slot now (`TaskCoordinator`) go on when they are started.
        func waits(_ id: UUID) -> Bool { store.task(id)?.isWaitingInQueue == true }
        for r in running.values where !r.userPaused && waits(r.taskID) {
            r.userPaused = true
            session.pause(r.torrent)
        }
        // What is being looked up goes on where it was if its task is started right away, as it mostly is.
        Task { @MainActor [weak self] in
            guard let self, !self.isInBackground else { return }
            Array(self.listing.keys).filter { self.store.task($0)?.isWaitingInQueue == true }.forEach(self.stopListing)
        }
        session.resume()
        pumpAlerts()
        refreshAll()
        setListing(from: .needsForeground, to: .downloading)
        startTicker()
    }

    private func setListing(from old: TaskState, to new: TaskState) {
        for taskID in listing.keys {
            store.update(taskID) { task in
                for i in task.entries.indices where task.entries[i].state == old { task.entries[i].state = new }
            }
        }
    }

    /// Saves resume data and stops libtorrent. The engine cannot be used afterwards.
    public func shutdown() {
        guard !isShutDown else { return }
        stopTicker()
        Array(listing.keys).forEach(stopListing)
        let requested = Set(running.values.compactMap { requestResumeData($0.torrent) ? $0.torrent : nil })
        pumpAlerts(until: requested, upTo: 3)
        store.saveNow()
        isShutDown = true
        pump.engine = nil
        session.setAlertNotify(nil)
        session.shutdown()
        for cleanup in pendingCleanup.values { cleanup.paths.forEach { try? FileManager.default.removeItem(at: $0) } }
        (pendingCleanup, lookups) = ([:], [:])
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

    /// The same for torrents that are only asked for their files.
    func connectLookups(host: String, port: Int) {
        for torrent in lookups.keys { session.connectPeer(torrent, host: host, port: port) }
    }

    /// What each question waits for, for a test that waits too long.
    var openQuestions: [String] {
        lookups.values.map { "asked by \($0.askers), \($0.isLeaving ? "leaving" : "waiting"), \($0.error ?? "no error"), \(session.status($0.torrent).map { "\($0)" } ?? "not in the session")" }
    }

    /// True while the task's torrent is in the libtorrent session.
    public func isInSession(_ taskID: UUID) -> Bool { running[taskID] != nil }

    /// libtorrent's own view of the task's torrent (checking, metadata, ...), nil when not in the session.
    public func torrentStatus(for taskID: UUID) -> TorrentStatus? {
        running[taskID].flatMap { session.status($0.torrent) }
    }

    /// A magnet link for the task's torrent while it is in the session.
    func magnetLink(for taskID: UUID) -> String? {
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
    private func register(taskID: UUID, torrent: TorrentID, userPaused: Bool, finishHandled: Bool) -> Running {
        let r = Running(taskID: taskID, torrent: torrent, userPaused: userPaused, finishHandled: finishHandled)
        running[taskID] = r
        taskByTorrent[torrent] = taskID
        return r
    }

    private func unregister(_ r: Running) {
        running[r.taskID] = nil
        taskByTorrent[r.torrent] = nil
        stats[r.taskID] = nil
        store.setLiveProgress(r.taskID, nil)
    }

    /// Adds a task that already exists in the store back into the session.
    private func attach(_ task: DownloadTask, paused: Bool, forceSeed: Bool = false) throws {
        let folder = root(of: task)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Pin every file to the path the task shows, and skip those it has not, whatever the resume data says.
        var renames: [Int: String] = [:]
        for entry in task.entries {
            if let index = Self.fileIndex(entry) { renames[index] = relativePath(of: entry, in: task) }
        }
        let count = task.engineState?[Self.countKey]?.numberValue.map { Int($0) } ?? 0
        var params = TorrentAddParams(magnet: task.entries.first?.request.url.absoluteString, torrentData: try? Data(contentsOf: torrentFileURL(task.id)),
                                      resumeData: try? Data(contentsOf: resumeFileURL(task.id)),
                                      savePath: folder.path, paused: paused, renamedFiles: renames, filePriorities: priorities(of: task, count: count))
        params.rules = task.descriptor?.firewall ?? []
        let torrent: TorrentID
        do {
            torrent = try session.add(params)
        } catch {
            throw mapDuplicate(error)
        }
        let finished = !task.entries.isEmpty && task.entries.allSatisfy { [.seeding, .completed].contains($0.state) }
        let r = register(taskID: task.id, torrent: torrent, userPaused: paused, finishHandled: finished)
        r.forceSeed = forceSeed
        applyTaskOptions(r)
        refresh(r)
        requestResumeData(torrent)
        lookAgain(r)
    }

    // MARK: File layout

    /// A name that is free where the task goes and not claimed by another task.
    private func freeName(_ base: String, isFolder: Bool, for task: DownloadTask) -> String {
        // A subtask works in a folder of its own.
        if task.subtask != nil { return base }
        var taken = Set<String>()
        let place = FileNames.sanitizePath(task.directory ?? "").lowercased()
        for other in store.tasks where other.id != task.id && other.outside == task.outside && FileNames.sanitizePath(other.directory ?? "").lowercased() == place {
            if let folder = other.folderName { taken.insert(folder.lowercased()) }
            if other.kind == .file {
                for entry in other.entries {
                    if let saved = entry.savedPath {
                        let inside = place.isEmpty ? saved[...] : saved.dropFirst(place.count + 1)
                        taken.insert(String(inside.split(separator: "/").first ?? "").lowercased())
                    } else if !entry.name.isEmpty {
                        taken.insert(entry.name.lowercased())
                    }
                }
            }
        }
        var candidate = base
        var n = 1
        while taken.contains(candidate.lowercased())
            || FileManager.default.fileExists(atPath: layout.directory(for: task).appendingPathComponent(candidate).path) {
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
        // What never began has written nothing; there may be a file of that name.
        guard task.engineState?[Self.countKey] != nil else { return [] }
        if task.kind == .folder, let folder = task.folderName {
            return [root(of: task).appendingPathComponent(folder, isDirectory: true)]
        }
        return task.entries.map { root(of: task).appendingPathComponent(relativePath(of: $0, in: task)) }
    }

    // MARK: Entries

    private static let fileLabel = "bt.file"
    private static let infoHashLabel = "bt.infohash"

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
            if let lookup = lookups[status.torrent], !lookup.isLeaving { askAgain(status, &lookup.alone) }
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
            session.remove(r.torrent)
            return
        }
        guard hasDisk(task) else { return lostDisk(r, task) }
        var progress: [Int64]?
        if st.hasMetadata, !st.isChecking, st.totalWantedDone != r.lastDone || r.lastDone < 0 {
            progress = session.fileProgress(r.torrent, expectedCount: max(r.fileCount, 1))
            if let progress {
                if st.totalWantedDone > r.lastDone {
                    if !st.hasStoppedWriting { r.writeTries = 0 }
                    r.alone.since = nil
                }
                r.lastDone = st.totalWantedDone; r.fileCount = progress.count
            }
        }
        if st.error == nil, r.failure == nil {
            r.failure = writeFailure(r, st)
            if r.failure == nil, !askAgain(st, &r.alone, isWanted: !r.userPaused) { r.failure = L("The remaining sources only send damaged data") }
            // It does not go on by itself, whoever comes: another task may have its place by then.
            if r.failure != nil { session.pause(r.torrent) }
        }
        let error = st.error ?? r.failure
        func came(_ e: TaskEntry) -> Int64 {
            guard let index = Self.fileIndex(e), let progress, index < progress.count else { return e.receivedBytes }
            return progress[index]
        }
        // What came may still have to be looked at, and with mapped files (Windows) to be written when it is known to be right; the next tick looks again.
        // (Asked once of each: it may become true in between.)
        let isLate = options.session.diskIO == .mmap
        let isRight = task.entries.map { e in
            guard isLate || !st.isFinished, e.savedPath == nil, let index = Self.fileIndex(e), let size = e.expectedBytes else { return true }
            return (st.isFinished || came(e) >= size) && session.readyBytes(r.torrent, index: index, from: 0) >= size
        }
        let finished = st.isFinished && st.hasMetadata && !st.isChecking && (r.finishHandled || !isRight.contains(false))

        var entries = task.entries
        for i in entries.indices { entries[i].receivedBytes = finished ? entries[i].expectedBytes ?? came(entries[i]) : came(entries[i]) }
        let isDone = zip(entries, isRight).map { e, isRight in (e.expectedBytes.map { e.receivedBytes >= $0 } ?? false) && (finished || isRight) }
        // With its last file the task is done, which it is when the torrent is: `st` may be a little older than what came.
        let isEarly = !finished && !isDone.contains(false)
        for i in entries.indices {
            var e = entries[i]
            let complete = isDone[i] && (!isEarly || [.completed, .seeding].contains(e.state))
            if complete, e.savedPath == nil {
                e.savedPath = Self.join(FileNames.sanitizePath(task.directory ?? ""), relativePath(of: e, in: task))
            }
            if task.isWaitingInQueue || (st.isChecking && !isInBackground && !r.userPaused && error == nil) {
                // It is to go on when there is a place, and is still stopped here until `start`. Or libtorrent re-checks: the entry keeps what it
                // showed before (e.g. seeding).
            } else {
                e.state = state(complete: complete, finished: finished, status: st, error: error, r)
                // A subtask's files are taken away once it is done: not before libtorrent has let go of them.
                if task.subtask != nil, [.completed, .seeding].contains(e.state) { e.state = .downloading }
            }
            e.error = e.state == .failed ? error ?? e.error : nil
            entries[i] = e
        }
        if entries != task.entries { store.update(task.id) { $0.entries = entries } }

        let ratio = st.totalWanted > 0 ? Double(st.allTimeUpload) / Double(st.totalWanted) : 0
        if !isInBackground {
            let s = TorrentStats(downloadRate: st.downloadRate, uploadRate: st.uploadRate, peers: st.peers,
                                 seeds: st.seeds, downloadedBytes: st.allTimeDownload,
                                 uploadedBytes: st.allTimeUpload, shareRatio: ratio)
            if stats[r.taskID] != s { stats[r.taskID] = s }
            store.setLiveProgress(r.taskID, EngineProgress(receivedBytes: store.task(r.taskID)?.receivedBytes, expectedBytes: task.expectedBytes, downloadRate: Int64(st.downloadRate),
                                                           uploadRate: Int64(st.uploadRate), info: info(st, s)))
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

    /// The values of the plug-in's `taskInfo` (App/BuiltinPlugins/libtorrent/plugin.json).
    private func info(_ status: TorrentStatus, _ stats: TorrentStats) -> [String: JSONValue] {
        let state = switch status.state {
        case .checkingFiles, .checkingResumeData: L("Checking files")
        case .downloadingMetadata: L("Getting torrent info")
        case .downloading: L("Downloading")
        case .finished: L("Selected files finished")
        case .seeding: L("Seeding")
        }
        return ["state": .string(status.isPaused ? L("\(state) (paused)") : state), "error": .string(status.error ?? ""),
                "peers": .string(L("Peers: \(stats.peers) (seeds: \(stats.seeds))")), "uploaded": .number(Double(stats.uploadedBytes)), "ratio": .number(stats.shareRatio),
                "magnet": .string(session.magnetLink(status.torrent) ?? "")]
    }

    /// Who does not answer three times is never asked again by libtorrent, nor is who sent a wrong piece, and that may be everybody who has it:
    /// when the network was gone for a minute, or the only one was busy, or one block came to harm on its way. All are asked once more when
    /// nothing comes from those that are left, and later and later as long as no piece comes that is right.
    /// False: a wrong piece came each time, and it is enough.
    @discardableResult
    private func askAgain(_ st: TorrentStatus, _ alone: inout Alone, isWanted: Bool = true) -> Bool {
        if st.pieces > alone.pieces { alone = Alone() }
        alone.pieces = st.pieces
        guard isWanted, st.seeds == 0, st.connectCandidates == 0, !st.isFinished, !st.isPaused, !st.isChecking, !isInBackground else {
            alone.since = nil
            return true
        }
        if alone.isWrong, alone.wrongTries >= 4 { return false }
        let since = alone.since ?? Date()
        alone.since = since
        guard Date().timeIntervalSince(since) >= min(options.askAgainAfter * pow(2, Double(alone.tries)), 300) else { return true }
        alone.since = nil
        alone.tries += 1
        if alone.isWrong { alone.wrongTries += 1 }
        alone.isWrong = false
        session.tryPeersAgain(st.torrent)
        return true
    }

    /// When a block cannot be written libtorrent stops asking for more and does not call that an error. It may be for a moment only (on Windows
    /// whoever has the file open can be in the way): it is tried again a few times, and then the task has failed. libtorrent itself tries
    /// once more every ten minutes.
    private func writeFailure(_ r: Running, _ st: TorrentStatus) -> String? {
        guard st.hasStoppedWriting, !st.isFinished, !r.userPaused, !isInBackground else { return nil }
        if r.writeTries >= 5 { return r.writeError ?? "error" }
        if Date().timeIntervalSince(r.triedToWrite) >= 2 {
            r.triedToWrite = Date()
            r.writeTries += 1
            session.writeAgain(r.torrent)
        }
        return nil
    }

    private func state(complete: Bool, finished: Bool, status st: TorrentStatus, error: String?, _ r: Running) -> TaskState {
        if r.userPaused { return finished || !complete ? .paused : .completed }
        if error != nil { return complete && !finished ? .completed : .failed }
        // (Also while the app is away and nothing of it goes on: it is done, and holds no slot when the app is back.)
        if finished { return seeds(r) ? .seeding : .completed }
        if isInBackground { return complete ? .completed : .needsForeground }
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
            if lookups[alert.torrent] != nil { session.saveResumeData(alert.torrent) }
        case .resumeData, .resumeDataFailed:
            if let lookup = lookups[alert.torrent] {
                // That nothing was wanted is only so for the question.
                if let data = alert.data.flatMap({ Bencoded.dictionary($0, without: ["file_priority", "piece_priority"]) }) {
                    found(lookup, data, isFile: false)
                } else {
                    lookup.error = alert.error ?? "resume data"
                }
                break
            }
            let taskID = awaitingResumeData.removeValue(forKey: alert.torrent) ?? taskByTorrent[alert.torrent]
            if alert.kind == .resumeData, let taskID, store.task(taskID) != nil, let data = alert.data {
                writeResumeData(data, for: taskID)
            }
            if removeAfterResumeData.remove(alert.torrent) != nil { session.remove(alert.torrent) }
        case .filesPrioritized:
            if let r, wanted[r.taskID] != nil { hurry(r) }
        case .finished, .fileCompleted, .checked, .stateChanged, .paused, .resumed, .torrentError:
            if let r { refresh(r) }
        case .pieceFailed:
            r?.alone.isWrong = true
        case .fileError:
            if let r {
                r.writeError = alert.error
                refresh(r)
            }
        case .removed:
            lookups[alert.torrent] = nil
            if !removeAfterResumeData.contains(alert.torrent) { awaitingResumeData[alert.torrent] = nil }
            // Without delete_files libtorrent is done with the torrent here.
            if let cleanup = pendingCleanup[alert.torrent], !cleanup.afterDelete {
                pendingCleanup[alert.torrent] = nil
                cleanup.paths.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            if let taskID = leaving.first(where: { $0.value == alert.torrent })?.key {
                leaving[taskID] = nil
                if store.task(taskID)?.subtask != nil { markCompleted(taskID) }
                if seedWhenGone.remove(taskID) != nil { startSeeding(taskID) }
                if startWhenGone.remove(taskID) != nil { start(taskID) }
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
    /// Where torrents would put their files that are only asked for them.
    private var incomingDir: URL { torrentsDir.appendingPathComponent("Incoming", isDirectory: true) }

    private func writeResumeData(_ data: Data, for taskID: UUID) {
        Records.shared.keep(data: data, in: resumeFileURL(taskID))
    }

    /// Deletes resume data and .torrent copies of tasks that no longer exist, and what lookups left.
    private func removeOrphanedState(known: Set<UUID>) {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: torrentsDir, includingPropertiesForKeys: nil) {
            for item in items where ["resume", "torrent"].contains(item.pathExtension) {
                if let id = UUID(uuidString: item.deletingPathExtension().lastPathComponent), !known.contains(id) {
                    try? fm.removeItem(at: item)
                }
            }
        }
        let used = Set(lookups.values.map(\.folder.lastPathComponent))
        for name in (try? fm.contentsOfDirectory(atPath: incomingDir.path)) ?? [] where !used.contains(name) {
            try? fm.removeItem(at: incomingDir.appendingPathComponent(name))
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
