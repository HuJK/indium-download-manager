import Foundation

/// Keeps foreground-only engines running after the app leaves the foreground: iOS 26's continued
/// processing task (the plan's background permit, section 12). The coordinator asks for one when the user starts
/// such a task; the provider shows the system's progress and ends the permit once nothing downloads any more (`permitWork`).
@MainActor
public protocol BackgroundPermitProvider: AnyObject {
    /// True while the app goes on running in the background: a permit is held, or something else keeps it running
    /// (the full edition's Picture in Picture window).
    var isActive: Bool { get }
    /// Asks for a permit (only works while the app is in the foreground). Holding one already is fine.
    func requestPermit()
}

/// An engine that only runs while the app is in the foreground. The coordinator stops it when the
/// app leaves the foreground and lets it pick up again when the app returns.
@MainActor
public protocol ForegroundOnlyEngine: DownloadEngine {
    /// Stops running work; its entries become `.needsForeground`.
    func enterBackground()
    /// It may work again. What `enterBackground()` stopped gets another `start` from the coordinator, as far as there is room; what only
    /// seeds goes on by itself.
    func enterForeground()
    /// Whether this task's current work stops with the app (what a background permit is for). A
    /// plugin engine waiting for a delegated transfer needs no app.
    func needsForeground(_ taskID: UUID) -> Bool
}

extension ForegroundOnlyEngine {
    public func needsForeground(_ taskID: UUID) -> Bool { true }
}

/// The single owner of the task list (plan section 8): it picks engines, keeps the queue, starts and
/// stops engines with the contract's messages, routes delegated transfers, and tells foreground-only
/// engines when the app leaves or returns to the foreground. Engines report progress by updating the
/// store directly (built-in engines) or through `EngineHost` (the contract); either way the store is
/// the progress cache the UI reads.
@MainActor
public final class TaskCoordinator: EngineHost {
    public let store: TaskStore
    public private(set) var selector: EngineSelector
    /// Engines that could not start, and why.
    private(set) var failures: [String: Error] = [:]
    private var engines: [String: DownloadEngine] = [:]
    /// Engine for tasks whose engine id nobody registered (an engine that failed to start, or a
    /// task saved by a newer version). Matches the old behaviour: they went to the HTTP engine.
    private let fallbackID: String
    public private(set) var isInForeground = true
    public let layout: StorageLayout?
    /// How many tasks may download at once; 0 means no limit. Tasks over the limit wait as "Queued".
    public var maxConcurrent: Int {
        didSet { scheduleQueuePump() }
    }
    /// How many files of one task download at once, whether its engine gets them or its subtasks do; 0 means no limit.
    public var filesPerTask = 16 {
        didSet { if filesPerTask != oldValue { limitFiles() } }
    }
    /// Fetches delegated transfers; nil where the platform has none (then `transfer` fails).
    public var transfers: TransferService? {
        didSet {
            transfers?.onEvent = { [weak self] task, event in self?.transferReported(task, event) }
            transfers?.resolveDestination = { [weak self] job in
                guard let self, let task = self.store.task(job.taskID) else { return nil }
                return self.folder(for: task).appendingPathComponent(job.file)
            }
            transfers?.resolvePolicy = { [weak self] in self?.store.task($0.taskID)?.policy }
        }
    }
    /// iOS 26's background permit; nil where there is none (iOS 17, 18, other platforms).
    public weak var backgroundPermits: BackgroundPermitProvider?
    /// A plugin's login data (plan section 9), for requests that say `cookies: "jar"`; nil when the
    /// plugin may not use it (`cookies: none`).
    public var cookieJar: (@MainActor (_ pluginID: String) -> CookieJar?)?
    /// How long an engine gets to stop before it is ended (the `stop` message's deadline).
    public var stopGracePeriod: TimeInterval = 5
    private var queuePumpScheduled = false
    /// How often it is looked whether disks are there and have room.
    public static var diskInterval: TimeInterval = 3
    private var diskWatch: Task<Void, Never>?
    /// Tasks on other disks that just failed: writing fails a moment before the system says that a disk is gone.
    private var failedOutside: [UUID: Date] = [:]
    /// The app left the foreground, and nothing keeps it running: engines that need it have stopped.
    private var isAway = false
    /// Tasks that began with something a page had begun (`TaskHandle`), and have not stopped since. They can't always stop and
    /// go on, so the app never takes their slot away.
    private var begunByHandle: Set<UUID> = []
    /// Tasks that seed may have no engine at work on them: after a launch, when the app is back, and when an engine was replaced.
    private var seedsAnew = true
    /// Tasks whose engine has got what they were made with (`DownloadTask.given`), or heard that it is gone, since the app began.
    private var handedOver: Set<UUID> = []
    /// Called after a task changed or was removed.
    public var onTaskChange: ((UUID) -> Void)?
    /// A task that waits for an answer goes on with that, not by starting again; true: the user is being asked.
    public var answering: ((UUID) -> Bool)?
    /// Files added to a running task (`addFiles`) since its engine was last started: an engine that
    /// reports the task complete before it saw the update has not done them (plan section 7).
    private var addedWhileRunning: [UUID: Set<UUID>] = [:]
    /// What a task's plugin may reach (its firewall as it is now): its subtasks are held to that too.
    public var pluginRules: (@MainActor (DownloadTask) -> [FirewallRules])?
    var subtaskReports = SubtaskReports()
    /// What new tasks brought for their engine's first start, for the task and for its files.
    private var handles: [UUID: any TaskHandle] = [:]
    var entryHandles: [UUID: [UUID: any TaskHandle]] = [:]
    /// Open offers that were being asked about when their tasks were made, and tasks whose files are being listed
    /// (NewTasks.swift).
    var answers: [UUID: Task<EnginePlan, Error>] = [:]
    var listing: [UUID: Listing] = [:]
    /// Lets the user choose from files (`prompt.files`): the places in the list, nil when they closed it. The second
    /// argument is the plug-in, or the built-in engine, that asks.
    public var chooseFiles: (@MainActor (UUID, String, [OfferedFile]) async throws -> [Int]?)?
    /// What plays and what plays next, by task (WantedFiles.swift).
    var wanted: [UUID: [WantedFile]] = [:]
    /// Where the file that plays is read, the newest place first.
    var reading: [ReadingPlace] = []
    /// What of their unfinished files engines said can be read (`EngineFileInfo.ready`), by task and path.
    var readyParts: [UUID: [String: [Range<Int64>]]] = [:]
    /// Where engines say the rest of their unfinished files can be read (`EngineFileInfo.origin`), and what reads it there.
    var origins: [UUID: [String: TaskRequest]] = [:]
    public var originTransport: (any HTTPTransport)?
    /// The same of what they are in seconds (`EngineFileInfo.film`).
    var films: [UUID: [String: FilmTimes]] = [:]
    /// The file that plays, when it is played by time, and what engines heard of it last.
    var playedByTime: (entry: UUID, times: [Range<Double>])?

    public init(store: TaskStore, layout: StorageLayout? = nil,
                declarations: [EngineDeclaration] = EngineDeclaration.builtins, fallback: EngineRef = .http,
                maxConcurrent: Int = 0) {
        self.store = store
        self.layout = layout
        self.selector = EngineSelector(declarations: declarations)
        declarations.compactMap(\.links).forEach(LinkText.learn)
        self.fallbackID = fallback.id
        self.maxConcurrent = maxConcurrent
        queueWhatWasAtWork()
        store.onTaskChange = { [weak self] id in
            self?.forgetHandle(id)
            self?.scheduleQueuePump()
            self?.diskMayBeGone(id)
            self?.subtaskChanged(id)
            self?.dropPickedFile(id)
            self?.onTaskChange?(id)
        }
        // Left by tasks that are no more.
        for name in layout.flatMap({ try? FileManager.default.contentsOfDirectory(atPath: $0.pickedDir.path) }) ?? [] {
            if let id = UUID(uuidString: name), store.task(id)?.madeOfFile != true { removePickedFile(id) }
        }
        for id in layout?.tasksWithKept ?? [] where store.task(id)?.entries.contains(where: { $0.keptName != nil }) != true { layout?.dropKept(of: id) }
    }

    /// A task that is done, or gone, needs the file it was made of no more.
    private func dropPickedFile(_ id: UUID) {
        guard let task = store.task(id) else {
            layout?.dropKept(of: id)
            return removePickedFile(id)
        }
        guard task.madeOfFile == true, task.state == .completed else { return }
        removePickedFile(id)
        store.update(id) { $0.madeOfFile = nil }
    }

    private func removePickedFile(_ id: UUID) {
        guard let folder = layout?.pickedFolder(of: id) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Engines

    /// Makes an engine available. Its declaration comes from the selector's list (by id); an engine
    /// without one can still run its tasks but is never chosen for new work.
    public func register(_ engine: DownloadEngine) {
        engines[engine.ref.id] = engine
        engine.limit(files: filesAtOnce(engine))
        if isAway { (engine as? ForegroundOnlyEngine)?.enterBackground() }
        scheduleQueuePump()
    }

    /// The app has the engine, but it could not start. What it is for is refused with the reason, and not left to one that
    /// knows less of it (which would save the file its link leads to as it is).
    public func register(_ ref: EngineRef, failed why: Error) { failures[ref.id] = why }

    /// The same declaration as another one made it (`EngineDeclaration.gopeed`: the extensions changed).
    public func declare(_ declaration: EngineDeclaration) {
        guard let index = selector.declarations.firstIndex(where: { $0.ref.id == declaration.ref.id }) else { return }
        selector.declarations[index] = declaration
    }

    /// While the app is away nobody starts the next file: an engine whose downloads the system does gets all at once.
    private func filesAtOnce(_ engine: DownloadEngine) -> Int { !isAway || engine is ForegroundOnlyEngine ? filesPerTask : 0 }

    private func limitFiles() {
        for engine in engines.values { engine.limit(files: filesAtOnce(engine)) }
        for parent in Set(store.subtasks.filter(\.isWaitingInQueue).compactMap(\.parent)) { pumpSubtasks(of: parent) }
    }

    /// Makes a plugin's engine available, with its declaration (replacing an older one).
    public func register(_ engine: DownloadEngine, declaration: EngineDeclaration) {
        register(engine)
        selector.declarations.removeAll { $0.ref.id == declaration.ref.id }
        selector.declarations.append(declaration)
        declaration.links.map(LinkText.learn)
    }

    /// Another engine has taken the place of the one that worked on these (its plug-in was updated): they are next in the queue.
    public func restartRunning(engine id: String) {
        for (place, task) in store.tasks.reversed().filter({ $0.engine.id == id && $0.isAtWork }).enumerated() { queueFirst(task.id, place) }
        seedsAnew = true
        scheduleQueuePump()
    }

    /// Removes a plugin's engine (uninstalled or turned off). Its tasks wait until it is back.
    public func unregister(_ id: String) {
        engines[id] = nil
        selector.declarations.removeAll { $0.ref.id == id }
    }

    /// Ids of the registered engines.
    public var registeredEngineIDs: Set<String> { Set(engines.keys) }

    /// The registered engine for a task's engine. A missing built-in engine falls back to the HTTP
    /// engine; a plugin's engine has no stand-in (downloading a page in place of what its plugin
    /// makes would give the user the wrong file).
    public func engine(for ref: EngineRef) -> DownloadEngine? {
        if let engine = engines[ref.id] { return engine }
        return ref.id.hasPrefix("builtin/") ? engines[fallbackID] : nil
    }

    /// Whether an engine with this id is registered (no fallback).
    public func isRegistered(_ ref: EngineRef) -> Bool { engines[ref.id] != nil }

    // MARK: Choosing engines

    /// The engines the app has: those that are there, and those that could not start.
    var present: EngineSelector { EngineSelector(declarations: selector.declarations.filter { engines[$0.ref.id] != nil || failures[$0.ref.id] != nil }) }

    /// Whether an engine the app has wants the request for itself.
    public func isForOneAlone(_ request: TaskRequest) -> Bool { present.isForOneAlone(request) }

    /// The engines that are there.
    public var available: EngineSelector { EngineSelector(declarations: selector.declarations.filter { engines[$0.ref.id] != nil }) }

    /// Links a browser cannot open, which some engine takes.
    public func takesLinks(like url: URL) -> Bool {
        !["http", "https", "about", "blob", "data", "javascript"].contains(url.scheme?.lowercased() ?? "") && available.takesAddresses(like: url)
    }

    /// Picks the engine for new work. Engines that are declared but not registered (one that
    /// failed to start) are not offered.
    public func select(_ choice: EngineChoice, for requests: [TaskRequest], handle: TaskHandleKind? = nil) throws -> EngineSelection {
        return try available.select(choice, for: requests, handle: handle)
    }

    // MARK: Tasks

    /// The folder picked for a task must not be another task's, nor inside it (plan section 0). The
    /// windows ask before they add, so the user can pick again.
    public func checkFolder(_ directory: String?, in place: UUID? = nil) throws {
        if let place, let layout, layout.places.url(place) == nil { throw UserFacingError(DiskObstacle.gone(layout.places.name(place)).message) }
        guard let folder = TaskPlacement(directory: directory).cleanDirectory else { return }
        if let owner = store.ownedFolders.owner(of: folder, in: place) { throw FolderOwnedError(folder: folder, owner: owner) }
    }

    /// For what is added without asking first: the downloads root in place of a folder that is a task's.
    public func freeDirectory(_ directory: String?, in place: UUID? = nil) -> String? {
        store.ownedFolders.owner(of: directory, in: place) == nil ? directory : nil
    }

    /// Adds a task and starts it, or queues it when the limit is reached. With a handle it starts at once:
    /// a page, or a response, does not wait.
    public func add(_ task: DownloadTask, handle: (any TaskHandle)? = nil) {
        var task = task
        task.directory = freeDirectory(task.directory, in: task.outside)
        // With a handle the system has begun already, and the file goes there at the end.
        if handle == nil, entryHandles[task.id] == nil { task.engine = engine(task.engine, outside: task.outside) }
        // A folder task gets a folder of its own (the same link twice, two subscriptions of one name): deleting one
        // with its files never touches another's.
        if task.kind == .folder, let name = task.folderName { task.folderName = freeFolderName(name, in: task.directory, of: task.outside) }
        if let handle { keep(handle, for: &task) }
        store.add(task)
        startOrQueue(task.id)
    }

    /// The system keeps what it downloads on its own disk until a file is whole. For another disk the app downloads itself, right
    /// to where the file goes.
    public func engine(_ ref: EngineRef, outside place: UUID?) -> EngineRef {
        place != nil && ref == .http && isRegistered(.libcurl) ? .libcurl : ref
    }

    /// Its engine gets it with the first `start`.
    private func keep(_ handle: any TaskHandle, for task: inout DownloadTask) {
        handles[task.id] = handle
        task.given = GivenHandle(handle)
        handedOver.insert(task.id)
    }

    /// Adds what a new-task window made.
    public func add(_ new: NewTask) throws {
        var task = new.task
        if let file = new.file {
            guard let layout else { throw UserFacingError(L("The file is no longer there. Pick it again")) }
            try file.move(to: layout.pickedFolder(of: task.id))
            task.madeOfFile = true
        }
        if !new.handles.isEmpty { entryHandles[task.id] = new.handles }
        answers[task.id] = new.answer
        add(task, handle: new.handle)
    }

    public func pause(_ id: UUID) {
        guard let task = store.task(id) else { return }
        begunByHandle.remove(id)
        if task.waitsForDisk == true { store.update(id) { $0.waitsForDisk = nil } }
        if task.isWaitingInQueue || task.openOffer != nil || task.bySubtasks == true {
            // Never started, or not by an engine: nothing for one to stop.
            stopListing(id)
            store.update(id) { task in
                task.queuedAt = nil
                task.prompts = nil
                for i in task.entries.indices where ![.completed, .failed].contains(task.entries[i].state) {
                    task.entries[i].state = .paused
                    task.entries[i].error = nil
                }
            }
            return pauseSubtasks(of: id)
        }
        // What it asked is off with it.
        if task.prompts != nil {
            store.update(id) { task in
                task.prompts = nil
                for i in task.entries.indices where task.entries[i].state == .needsUser {
                    task.entries[i].state = .downloading
                    task.entries[i].error = nil
                }
            }
        }
        engine(for: task.engine)?.stop(id, reason: .pause, deadline: deadline)
        pauseSubtasks(of: id)
    }

    public func resume(_ id: UUID) {
        guard store.task(id) != nil, answering?(id) != true else { return }
        store.update(id) { ($0.needsLogin, $0.signedInAgain, $0.waitsForDisk) = (nil, nil, nil) }
        startOrQueue(id)
    }

    /// The user signed in to a plugin's account: its tasks that waited for it go on. Returns how many.
    /// `account` nil means every account of the plugin. Where a task's subtasks got stuck, only those start again; what
    /// goes on was not touched.
    @discardableResult
    public func resumeAfterLogin(pluginID: String, account: String?) -> Int {
        let waiting = store.tasks.filter { task in
            guard let needed = task.needsLogin, task.loginPlugin == pluginID else { return false }
            return account == nil || needed.isEmpty || needed == account
        }
        for task in waiting {
            let stuck = store.subtasks(of: task.id).filter { $0.needsLogin != nil }
            if stuck.isEmpty {
                resume(task.id)
            } else {
                store.update(task.id) { task in
                    task.needsLogin = nil
                    for i in task.entries.indices where task.entries[i].state == .needsUser {
                        task.entries[i].state = task.bySubtasks == true ? .queued : .downloading
                        task.entries[i].error = nil
                    }
                }
                for child in stuck {
                    store.update(child.id) { ($0.needsLogin, $0.signedInAgain) = (nil, true) }
                    begin(child.id)
                }
            }
            store.update(task.id) { $0.signedInAgain = true }
        }
        return waiting.count
    }

    /// Sends a task changed options or a new descriptor (`update`). Both are kept in the task's descriptor.
    public func update(_ id: UUID, _ message: EngineUpdate) {
        guard let task = store.task(id) else { return }
        switch message {
        case .descriptor(let descriptor):
            store.update(id) { $0.descriptor = descriptor }
        case .options(let options):
            // An engine that is not running gets them with its next start, or is started for them once the task is done
            // (`EngineStart.idle`). Tasks made before
            // descriptors existed (and the torrent engine's own) get one here to keep them in.
            store.update(id) { task in
                var descriptor = task.effectiveDescriptor
                descriptor.options.merge(options) { _, new in new }
                task.descriptor = descriptor
            }
        case .action, .leftOut, .renamed, .again: break
        }
        engine(for: task.engine)?.update(id, message)
    }

    /// Fetches files of a task once more, finished ones and those that failed: what there is of them goes away first.
    public func fetchAgain(_ entryIDs: Set<UUID>, of taskID: UUID) {
        guard canFetchAgain(entryIDs, of: taskID), let task = store.task(taskID) else { return }
        let files = task.entries.filter { entryIDs.contains($0.id) }
        if let layout {
            for file in files { try? FileManager.default.removeItem(at: file.savedPath.map(layout.root(for: task).appendingPathComponent) ?? folder(for: task).appendingPathComponent(file.innerPath)) }
        }
        store.update(taskID) { task in
            for i in task.entries.indices where entryIDs.contains(task.entries[i].id) {
                (task.entries[i].state, task.entries[i].receivedBytes, task.entries[i].savedPath, task.entries[i].error, task.entries[i].keptName) = (.queued, 0, nil, nil, nil)
            }
            (task.completedAt, task.stageProgress) = (nil, nil)
            task.filesAgain = (task.filesAgain ?? []) + files.map(\.innerPath)
        }
        // One that runs hears it now, the others with their `start`.
        if task.isActive, task.bySubtasks != true { engine(for: task.engine)?.update(taskID, .again(files.map(\.innerPath))) } else { startOrQueue(taskID) }
    }

    /// Ends the seeding of a task, whichever engine it is on: it is done.
    public func stopSeeding(_ id: UUID) {
        guard let task = store.task(id), task.state == .seeding else { return }
        store.keepInfo(id)
        engine(for: task.engine)?.endSeeding(id)
        setEntries(id, where: { $0 == .seeding }) { $0.state = .completed }
    }

    /// Whether the user may ask for that: of a whole task when it is over, or where its engine can do it file by file.
    public func canFetchAgain(_ entryIDs: Set<UUID>, of taskID: UUID) -> Bool {
        guard let task = store.task(taskID), task.openOffer == nil, !entryIDs.isEmpty else { return false }
        let files = task.entries.filter { entryIDs.contains($0.id) }
        guard files.count == entryIDs.count, files.allSatisfy({ [.completed, .seeding, .failed].contains($0.state) }) else { return false }
        return task.bySubtasks == true || engine(for: task.engine)?.handles.contains(.again) == true
    }

    /// Files the user wants before the others, or not any more.
    public func setFirst(_ entryIDs: Set<UUID>, _ isFirst: Bool, of taskID: UUID) {
        store.update(taskID) { task in
            let others = (task.filesFirst ?? []).filter { !entryIDs.contains($0) }
            let now = isFirst ? others + task.entries.map(\.id).filter(entryIDs.contains) : others
            task.filesFirst = now.isEmpty ? nil : now
        }
        pumpSubtasks(of: taskID)
        tellWanted(taskID)
    }

    private var deadline: Date { Date().addingTimeInterval(stopGracePeriod) }

    // MARK: Updating a task (plan section 7, new tasks always go through the user)

    /// The new-task window's two fields, changed later from the task's page: the title any time; the
    /// file's name and folder while nothing of it was placed yet (`canMove`). Throws, changing
    /// nothing, when the folder is another task's.
    public func edit(_ id: UUID, _ placement: TaskPlacement) throws {
        guard let task = store.task(id) else { return }
        let moves = task.canMove && (placement.cleanDirectory != task.directory || placement.outside != task.outside)
        if moves { try checkFolder(placement.directory, in: placement.outside) }
        if moves, placement.outside != task.outside {
            // What there is of it is on the other disk.
            guard task.receivedBytes == 0, !task.isActive || task.isWaitingInQueue else { throw UserFacingError(L("A download that has begun can't move to another disk")) }
            try? FileManager.default.removeItem(at: folder(for: task))
        }
        store.update(id) { task in
            if let title = placement.cleanTitle { task.title = title }
            guard task.canMove else { return }
            if let name = placement.cleanName { task.place(name: name, title: placement.cleanTitle ?? task.title, running: true) }
            task.directory = placement.cleanDirectory
            if placement.outside != task.outside {
                task.outside = placement.outside
                task.engine = engine(task.engine, outside: task.outside)
                task.waitsForDisk = nil
            }
        }
        if task.canMove, placement.cleanName != nil, let descriptor = store.task(id)?.descriptor {
            engine(for: task.engine)?.update(id, .descriptor(descriptor))
        }
    }

    /// More files for a folder task (one subscription that keeps getting files): only folder tasks
    /// take them, and their sub-folders stay inside the task's folder. The engine gets the changed
    /// descriptor (`update`); a task that had finished goes on with the new files, a paused one
    /// waits for the user. Works in the background too: it makes no new task. Returns the files' ids.
    @discardableResult
    public func addFiles(_ files: [ResolvedFile], to id: UUID) throws -> [UUID] {
        guard let before = store.task(id) else { throw TaskUpdateError.noTask }
        guard before.kind == .folder else { throw TaskUpdateError.notFolder }
        guard !files.isEmpty else { return [] }
        // A name the task already has gets a number ("a (2).txt"): an add never overwrites a file.
        var names = FreeNames(before.entries)
        let entries = files.map { file in
            let path = FileNames.sanitizePath(file.path)
            let name = FileNames.sanitize(file.name.isEmpty ? (FileNames.name(from: file.request.url) ?? "download") : file.name, fallback: "download")
            return TaskEntry(name: names.take(name, in: path), path: path, request: file.request, expectedBytes: file.size)
        }
        var descriptor = before.effectiveDescriptor
        descriptor.requests += entries.map { .request($0.request) }
        store.update(id) { task in
            task.entries += entries
            task.descriptor = descriptor
            task.completedAt = nil
        }
        engine(for: before.engine)?.update(id, .descriptor(descriptor))
        switch before.state {
        case .completed, .seeding, .failed:
            if !before.isWaitingInQueue { startOrQueue(id) }
        case .downloading where before.bySubtasks == true:
            fetchBySubtasks(id)
        case .downloading:
            // The engine gets them with the update; until it starts again, they are not known done.
            addedWhileRunning[id, default: []].formUnion(entries.map(\.id))
        default:
            break // paused or waiting: they go with the rest
        }
        return entries.map(\.id)
    }

    /// The user took a daemon's handles back, or the plugin was turned off or removed (plan section
    /// 7): its tasks stay, it can no longer change them.
    public func releaseHandles(of pluginID: String) {
        for task in store.tasks where task.managedBy == pluginID { store.update(task.id) { $0.managedBy = nil } }
    }

    // MARK: Queue

    /// Tasks that hold a slot: started (not waiting) and not finished, paused or seeding.
    public var runningCount: Int { running(except: nil) }

    /// Those that stopped when the app went away give their slot up until it is back.
    private func running(except id: UUID?) -> Int {
        store.tasks.filter { task in
            guard task.id != id, !task.isWaitingInQueue else { return false }
            return [.queued, .downloading].contains(task.state) || task.state == .needsForeground && !isAway && engine(for: task.engine) != nil
        }.count
    }

    /// After a launch nothing is at work, whatever a task says. What was when the app ended is next in the queue: first what went on while the
    /// app was away, then what had stopped. Subtasks wait for the task they work for.
    private func queueWhatWasAtWork() {
        for child in store.subtasks where child.isAtWork { queue(child.id, at: Date()) }
        let tasks = store.tasks.reversed().filter(\.isAtWork)
        for (place, task) in (tasks.filter { $0.state != .needsForeground } + tasks.filter { $0.state == .needsForeground }).enumerated() { queueFirst(task.id, place) }
    }

    /// The app is back. What stopped with it is next in the queue; what others hold a slot for, or a page has begun, goes on at once.
    private func startWhatStopped(_ come: () -> Void) {
        for child in store.subtasks where child.isAtWork && child.entries.contains(where: { $0.state == .needsForeground }) { queue(child.id, at: Date()) }
        let stopped = store.tasks.reversed().filter { task in !task.isWaitingInQueue && task.entries.contains { $0.state == .needsForeground } }
        let goOn = stopped.filter { $0.state != .needsForeground || begunByHandle.contains($0.id) }.map(\.id)
        for (place, task) in stopped.filter({ !goOn.contains($0.id) }).enumerated() { queueFirst(task.id, place) }
        come()
        seedsAnew = true
        // (The engine may have seen to it: a page that goes on being recorded was never stopped.)
        for id in goOn where store.task(id)?.entries.contains(where: { $0.state == .needsForeground }) == true { send(start: id) }
        pumpQueue()
        for parent in Set(store.subtasks.filter(\.isWaitingInQueue).compactMap(\.parent)) { pumpSubtasks(of: parent) }
    }

    /// What only seeds holds no slot, so it does not wait for one: it gets another `start`, unless its engine is at it.
    private func seedAgain() {
        guard seedsAnew, runsForegroundOnlyWork else { return }
        seedsAnew = false
        for task in store.tasks where task.state == .seeding {
            guard let engine = engine(for: task.engine) as? ForegroundOnlyEngine, !engine.needsForeground(task.id) else { continue }
            send(start: task.id)
        }
    }

    /// Before all that wait.
    private func queueFirst(_ id: UUID, _ place: Int) { queue(id, at: Date(timeIntervalSince1970: TimeInterval(place))) }

    private func queue(_ id: UUID, at date: Date) {
        store.update(id) { task in
            task.queuedAt = date
            for i in task.entries.indices where [.paused, .downloading, .needsForeground].contains(task.entries[i].state) {
                (task.entries[i].state, task.entries[i].error) = (.queued, nil)
            }
        }
    }

    /// Stops a task and puts it before all that wait.
    func giveSlotUp(_ id: UUID) {
        pause(id)
        queueFirst(id, 0)
    }

    /// Whether the app may stop it for another one.
    func canGiveSlotUp(_ task: DownloadTask) -> Bool { !task.isWaitingInQueue && [.queued, .downloading].contains(task.state) && !begunByHandle.contains(task.id) }

    private func forgetHandle(_ id: UUID) {
        guard begunByHandle.contains(id) else { return }
        if let task = store.task(id), [.queued, .downloading, .needsForeground, .needsUser].contains(task.state) { return }
        begunByHandle.remove(id)
    }

    /// Whether a task may start now; the task itself does not count against the limit.
    private func hasFreeSlot(for id: UUID?) -> Bool { maxConcurrent <= 0 || running(except: id) < maxConcurrent }

    func startOrQueue(_ id: UUID) {
        // What can't wait goes on, though there may be one more than the limit then (user decision 2026-12-30).
        let isBegun = handles[id].map { !$0.canWait } ?? false || entryHandles[id]?.values.contains { !$0.canWait } ?? false
        let begins = isBegun || hasFreeSlot(for: id)
        store.update(id) { task in
            task.queuedAt = begins ? nil : task.queuedAt ?? Date()
            task.goOn()
        }
        if isBegun { begunByHandle.insert(id) }
        if begins { send(start: id) }
    }

    private func scheduleQueuePump() {
        guard !queuePumpScheduled else { return }
        queuePumpScheduled = true
        Task { @MainActor [weak self] in
            self?.queuePumpScheduled = false
            self?.pumpQueue()
        }
    }

    /// Starts waiting tasks, oldest first, while there are free slots. While the app is in the
    /// background, tasks whose engine only runs in the foreground keep waiting, unless a permit keeps the app running.
    public func pumpQueue() {
        func place(_ task: DownloadTask) -> (Int, Date) { (wanted[task.id]?.map(\.rank).min() ?? .max, task.queuedAt ?? .distantPast) }
        seedAgain()
        // (An engine, or the system, may have seen to it meanwhile: it is done, or has failed.)
        for task in store.tasks where task.isWaitingInQueue && task.state != .queued { store.update(task.id) { $0.queuedAt = nil } }
        let waiting = store.tasks.filter(\.isWaitingInQueue).sorted { place($0) < place($1) }
        for task in waiting {
            guard hasFreeSlot(for: task.id) else { return }
            if !runsForegroundOnlyWork, engine(for: task.engine) is ForegroundOnlyEngine { continue }
            store.update(task.id) { $0.queuedAt = nil }
            send(start: task.id)
        }
    }

    // MARK: Messages

    /// A subtask: it has no slot of its own to wait for, but room among the files of the task it works for.
    func begin(_ id: UUID, with handle: (any TaskHandle)? = nil) {
        if let handle { store.update(id) { keep(handle, for: &$0) } }
        store.update(id) { task in
            task.queuedAt = task.queuedAt ?? Date()
            for i in task.entries.indices where ![.completed, .downloading].contains(task.entries[i].state) {
                task.entries[i].state = .queued
                task.entries[i].error = nil
            }
        }
        if let parent = store.task(id)?.parent { pumpSubtasks(of: parent) }
    }

    /// Starts subtasks that wait, those whose files somebody plays first, then in the order they were made.
    func pumpSubtasks(of parentID: UUID) {
        guard let parent = store.task(parentID), !parent.isWaitingInQueue else { return }
        let children = store.subtasks(of: parentID)
        let files = wantedFiles(of: parent)
        func rank(_ child: DownloadTask) -> Int { files.filter { Self.fetched($0.entry, of: parent, by: child) != nil }.map(\.rank).min() ?? .max }
        var busy = children.filter { !$0.isWaitingInQueue && [.queued, .downloading].contains($0.state) }.count
        let waiting = children.enumerated().filter { $0.element.isWaitingInQueue && $0.element.state == .queued }
            .map { (rank: rank($0.element), place: $0.offset, task: $0.element) }.sorted { ($0.rank, $0.place) < ($1.rank, $1.place) }
        for (rank, _, child) in waiting {
            let engine = engine(for: child.engine), away = isAway
            if away, engine is ForegroundOnlyEngine { continue }
            guard rank == 1 || away || filesPerTask <= 0 || busy < filesPerTask else { return }
            // The user signs in first.
            if parent.needsLogin != nil, child.entries.contains(where: \.request.usesCookieJar) { continue }
            store.update(child.id) { $0.queuedAt = nil }
            busy += 1
            send(start: child.id)
        }
        if !files.isEmpty { tellWanted(parentID) }
    }

    private func send(start id: UUID) {
        guard let task = store.task(id) else { return }
        if let open = task.openOffer { return engine(for: task.engine) == nil ? waitForEngine(id) : list(id, open) }
        let handle = handles.removeValue(forKey: id) ?? lostHandle(task)
        // Nothing, once the engine took it.
        defer { handle?.discard() }
        if task.bySubtasks == true { return fetchBySubtasks(id) }
        let entryHandles = entryHandles.removeValue(forKey: id) ?? [:]
        defer { entryHandles.values.forEach { $0.discard() } }
        defer {
            resumeSubtasks(of: id)
            pumpSubtasks(of: id)
        }
        addedWhileRunning[id] = nil
        if let obstacle = obstacle(task) { return stop(id, for: obstacle) }
        if let layout, task.entries.contains(where: { $0.keptName != nil }) {
            // Its files are here, and need no engine to get to their place.
            if let why = store.placeKept(id, layout: layout) {
                return setEntries(id, where: { [.queued, .downloading, .needsForeground, .needsUser, .paused].contains($0) }) { ($0.state, $0.error) = (.failed, why) }
            }
            layout.dropKept(of: id)
            guard let now = store.task(id), now.state != .completed else { return }
            return send(start: id)
        }
        if let layout, task.subtask?.delivered == false, !task.entries.isEmpty, task.entries.allSatisfy({ entry in
            entry.savedPath.map { FileManager.default.fileExists(atPath: layout.root(for: task).appendingPathComponent($0).path) } == true
        }) {
            // The same of a subtask, whose files could not get to the task it works for (`deliver`).
            return setEntries(id, where: { _ in true }) { ($0.state, $0.error) = (.completed, nil) }
        }
        guard let engine = engine(for: task.engine) else { return waitForEngine(id) }
        transfers?.resume(taskID: id)
        // Starting work that stops with the app: ask for a permit to keep it going (plan section 12).
        if engine is ForegroundOnlyEngine, isInForeground, task.state != .seeding { backgroundPermits?.requestPermit() }
        func message(_ task: DownloadTask) -> EngineStart {
            var message = startMessage(for: task)
            (message.handle, message.handles) = (handle, entryHandles)
            return message
        }
        // (With one that is lost it asks the site again, as without.)
        if handle != nil && !(handle is LostHandle) || !entryHandles.isEmpty { return engine.start(message(task)) }
        let jarEntries = task.entries.filter { $0.request.usesCookieJar && $0.state != .completed }
        guard !jarEntries.isEmpty, let pluginID = task.loginPlugin, let jar = cookieJar?(pluginID) else {
            return engine.start(message(task))
        }
        // The login cookies are read now, each time the task starts (plan section 9).
        Task { @MainActor [weak self] in
            var headers: [UUID: String] = [:]
            for entry in jarEntries {
                headers[entry.id] = await jar.cookieHeader(for: entry.request.url)
            }
            guard let self, let current = self.store.task(id), current.engine == task.engine,
                  current.entries.contains(where: { [.queued, .downloading, .paused, .failed, .needsForeground, .needsUser].contains($0.state) })
            else { return }
            var message = message(current)
            message.cookieHeaders = headers
            engine.start(message)
        }
    }

    /// A plugin's engine that is gone or turned off: the task waits for it, and says why.
    private func waitForEngine(_ id: UUID) {
        store.update(id) { task in
            for i in task.entries.indices where task.entries[i].state != .completed {
                task.entries[i].state = .needsUser
                task.entries[i].error = L("\"\(task.engine.displayName)\" has been removed or disabled")
            }
        }
    }

    /// The task was made with something that ended with the app, and its engine has not heard of that yet.
    private func lostHandle(_ task: DownloadTask) -> (any TaskHandle)? {
        guard let given = task.given, handedOver.insert(task.id).inserted else { return nil }
        return LostHandle(given, task.engine)
    }

    /// Tasks whose engine only runs in the foreground and that are still downloading: what a background
    /// permit is for. Seeding alone does not keep one.
    public var foregroundOnlyWork: [DownloadTask] {
        store.allTasks.filter { task in
            guard !task.isWaitingInQueue, [.queued, .downloading].contains(task.state), task.bySubtasks != true, task.goesOnElsewhere != true else { return false }
            if transfers?.needsForeground(taskID: task.id) == true { return true }
            guard let engine = engine(for: task.engine) as? ForegroundOnlyEngine else { return false }
            return engine.needsForeground(task.id)
        }
    }

    /// What the system's progress for the permit is about, and how long it is held: every download going on, not only
    /// those that need it. The app shows no Live Activity of its own meanwhile, and could not start one in the background.
    public var permitWork: [DownloadTask] {
        let running = RunningDownloads(store).tasks
        return running.isEmpty ? foregroundOnlyWork : running
    }

    /// The `start` message for a task.
    public func startMessage(for task: DownloadTask) -> EngineStart {
        var message = EngineStart(taskID: task.id, descriptor: task.effectiveDescriptor, savedState: task.engineState,
                                  transfers: transfers?.statuses(taskID: task.id) ?? [], folder: folder(for: task))
        if task.subtask == nil { message.subtasks = statuses(of: task) }
        message.wanted = wantedFiles(of: task)
        message.file = file(of: task)
        message.choose = task.choose == true
        message.again = task.filesAgain ?? []
        return message
    }

    /// The task's folder, the only place its engine may write: a folder task's own folder, or a working folder for a file task, whose finished files then move into place.
    public func folder(for task: DownloadTask) -> URL {
        let root = layout?.downloadsRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("Indium-downloads")
        if task.kind == .folder, let name = task.folderName {
            let place = layout ?? StorageLayout(downloadsRoot: root, supportRoot: root)
            return place.directory(for: task).appendingPathComponent(FileNames.sanitize(name, fallback: "download"), isDirectory: true)
        }
        let staging = layout?.staging(for: task) ?? FileManager.default.temporaryDirectory.appendingPathComponent("Indium-staging")
        return staging.appendingPathComponent("tasks", isDirectory: true).appendingPathComponent(task.id.uuidString, isDirectory: true)
    }

    /// Removes a task; its engine stops it first. Without an engine the record just goes away.
    public func delete(_ id: UUID, deleteFiles: Bool) {
        guard let task = store.task(id) else { return }
        stopListing(id)
        answers.removeValue(forKey: id)?.cancel()
        handles.removeValue(forKey: id)?.release()
        entryHandles.removeValue(forKey: id)?.values.forEach { $0.release() }
        (readyParts[id], films[id], origins[id]) = (nil, nil, nil)
        removeSubtasks(of: id)
        transfers?.cancelAll(taskID: id)
        if let engine = engine(for: task.engine) {
            engine.stop(id, reason: .cancel(deleteFiles: deleteFiles), deadline: deadline)
        } else {
            store.remove(id)
        }
        if !task.worksApart { try? FileManager.default.removeItem(at: workingFolder(id, task)) }
    }

    // MARK: Folders

    /// The folders that folder tasks use, as paths under the downloads root.
    private var usedFolderNames: Set<String> {
        Set(store.tasks.filter { $0.kind == .folder }.compactMap { task in task.folderName.map { Self.folderKey($0, in: task.directory, of: task.outside) } })
    }

    private static func folderKey(_ name: String, in directory: String?, of place: UUID?) -> String {
        let dir = FileNames.sanitizePath(directory ?? ""), root = place.map { $0.uuidString + ":" } ?? ""
        return root + (dir.isEmpty ? name : dir + "/" + name)
    }

    func freeFolderName(_ name: String, in directory: String?, of place: UUID?) -> String {
        let used = usedFolderNames
        func taken(_ candidate: String) -> Bool {
            if used.contains(Self.folderKey(candidate, in: directory, of: place)) { return true }
            guard let url = layout?.folder(named: candidate, in: directory, of: place) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
        guard taken(name) else { return name }
        for i in 1... where !taken("\(name) (\(i))") { return "\(name) (\(i))" }
        return name
    }

    // MARK: Disks

    /// Only what the user sees has a disk of its own: a subtask is on its task's.
    private func obstacle(_ task: DownloadTask) -> DiskObstacle? { task.subtask == nil ? layout?.obstacle(task) : nil }

    /// The task waits for the user, and for its disk if that is gone.
    private func stop(_ id: UUID, for obstacle: DiskObstacle) {
        guard let task = store.task(id) else { return }
        if task.isActive, !task.isWaitingInQueue { pause(id) }
        store.update(id) { task in
            task.queuedAt = nil
            // It is there again, or something else was deleted: then the task goes on. A file does not become smaller.
            if case .tooLarge = obstacle {} else { task.waitsForDisk = true }
            for i in task.entries.indices where task.entries[i].state != .completed {
                task.entries[i].state = .needsUser
                task.entries[i].error = obstacle.message
            }
        }
        watchDisks()
    }

    /// An engine may find out first, and calls it a failure of its own.
    private func diskMayBeGone(_ id: UUID) {
        guard let task = store.task(id) else { return }
        if let place = task.outside {
            if task.state == .failed, task.waitsForDisk != true, failedOutside[id] == nil {
                failedOutside[id] = Date()
                watchDisks()
                // At once, too: a loose plug is back before the next look, and the task would stay as it is.
                Task { @MainActor [weak self] in _ = self?.lookAtDisks() }
            } else if task.state != .failed { failedOutside[id] = nil }
            if task.state == .completed { tidy(place) }
        }
        if task.isActive, task.subtask == nil { watchDisks() }
    }

    private func tidy(_ place: UUID) {
        let ids = store.allTasks.flatMap { task in [task.id] + task.entries.map(\.id) + (transfers?.statuses(taskID: task.id).map(\.id) ?? []) }
        layout?.tidy(place, known: Set(ids.map(\.uuidString)))
    }

    /// Nobody tells the app that a disk was unplugged, connected again, or is full: it looks, while there is something to look for.
    private func watchDisks() {
        guard diskWatch == nil, layout != nil else { return }
        diskWatch = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: UInt64(Self.diskInterval * 1_000_000_000))
                guard let self else { return }
                guard self.lookAtDisks() else { return self.diskWatch = nil }
            }
        }
    }

    /// Whether there is anything left to look at.
    private func lookAtDisks() -> Bool {
        var goesOn = false
        for (id, date) in failedOutside {
            goesOn = true
            if let task = store.task(id), task.state == .failed, case .gone(let name)? = obstacle(task) { stop(id, for: .gone(name)) }
            if Date().timeIntervalSince(date) > 10 { failedOutside[id] = nil }
        }
        for task in store.tasks {
            if task.waitsForDisk == true {
                goesOn = true
                // (After a launch a plug-in's engine may come later than the disk.)
                guard !isAway, engine(for: task.engine) != nil, obstacle(task) == nil else { continue }
                resume(task.id)
            } else if [.queued, .downloading].contains(task.state), !task.isWaitingInQueue {
                goesOn = true
                if let obstacle = obstacle(task) { stop(task.id, for: obstacle) }
            }
        }
        return goesOn
    }

    // MARK: Foreground and background

    /// Every call is passed on, even a repeated one: engines ignore what does not apply to them.
    public func appDidEnterBackground() {
        isInForeground = false
        // With a background permit the engines keep running; they stop when it ends.
        if backgroundPermits?.isActive == true { return }
        goAway()
    }

    /// The device slept while the app ran: what lost its connection by that asks again now.
    public func reconnect() {
        for engine in engines.values { (engine as? HTTPDownloadEngine)?.reconnect() }
        transfers?.reconnect()
    }

    private func goAway() {
        isAway = true
        for engine in foregroundOnlyEngines { engine.enterBackground() }
        transfers?.enterBackground()
        limitFiles()
    }

    private func comeBack() {
        isAway = false
        limitFiles()
        startWhatStopped {
            transfers?.enterForeground()
            for engine in foregroundOnlyEngines { engine.enterForeground() }
        }
    }

    /// The permit ended (its work is done, the system took it back, or the user cancelled it from the
    /// system's progress UI). In the background, foreground-only engines stop now, as without a permit; not while
    /// something else keeps the app running.
    public func backgroundPermitEnded() {
        guard !runsForegroundOnlyWork else { return }
        goAway()
    }

    /// One came only after the app had left the foreground (a Picture in Picture window opens on the way out): what
    /// stopped meanwhile goes on.
    public func backgroundPermitBegan() {
        guard !isInForeground, runsForegroundOnlyWork else { return }
        comeBack()
        scheduleQueuePump()
    }

    private var runsForegroundOnlyWork: Bool { isInForeground || backgroundPermits?.isActive == true }

    public func appWillEnterForeground() {
        isInForeground = true
        layout?.places.all.forEach { tidy($0.id) }
        comeBack()
        // Some have waited for their disk since before the app was launched.
        if store.tasks.contains(where: { $0.waitsForDisk == true }) { watchDisks() }
        scheduleQueuePump()
        // Work that picked up again (or was restored at launch) is covered by a permit too.
        Task { @MainActor [weak self] in
            guard let self, self.isInForeground, !self.foregroundOnlyWork.isEmpty else { return }
            self.backgroundPermits?.requestPermit()
        }
    }

    /// In registration-id order, so the calls are deterministic.
    private var foregroundOnlyEngines: [ForegroundOnlyEngine] {
        engines.keys.sorted().compactMap { engines[$0] as? ForegroundOnlyEngine }
    }
}

// MARK: - Engine reports (EngineHost)

extension TaskCoordinator {
    public func engine(_ taskID: UUID, stages: [TaskStage]) { store.update(taskID) { $0.plan(stages) } }

    public func engine(_ taskID: UUID, fields: [String: FieldChange]) { store.update(taskID) { $0.change(fields) } }

    public func engine(_ taskID: UUID, progress: EngineProgress) {
        guard let task = store.task(taskID) else { return }
        store.setLiveProgress(taskID, progress)
        if progress.fraction != nil || task.stages != nil || task.stageProgress != nil { store.update(taskID) { $0.report(progress) } }
        // A task with one file: the bytes are that file's. Several files report through `files`, and so does a task with stages.
        if task.entries.count == 1, let entry = task.entries.first, let received = progress.receivedBytes, store.task(taskID)?.stageProgress == nil {
            store.updateEntry(task: taskID, entry: entry.id) {
                $0.receivedBytes = received
                if let expected = progress.expectedBytes { ($0.expectedBytes, $0.isEstimate) = (expected, progress.isEstimate ? true : nil) }
            }
        }
    }

    public func engine(_ taskID: UUID, fileName: String) -> URL? {
        guard let task = store.task(taskID), task.chosenName == nil, task.worksApart, task.entries.allSatisfy({ $0.savedPath == nil }) else { return nil }
        let name = FileNames.sanitize(fileName, fallback: "")
        guard !name.isEmpty else { return nil }
        if task.kind == .folder { return try? giveFolder(taskID, name: name) }
        store.update(taskID) { task in
            task.engineName = name
            if !task.hasOwnTitle { task.title = name }
        }
        return nil
    }

    /// A folder task that had no name gets its folder under the downloads root, with what its engine
    /// made so far. Returns the folder. When it throws, all stays where it is, and it is asked again at the end.
    private func giveFolder(_ taskID: UUID, name: String) throws -> URL? {
        guard layout != nil, let task = store.task(taskID), task.kind == .folder, task.folderName == nil else { return nil }
        let working = folder(for: task), folder = freeFolderName(name, in: task.directory, of: task.outside)
        var named = task
        named.folderName = folder
        if !named.hasOwnTitle { named.title = folder }
        let place = self.folder(for: named), fm = FileManager.default
        try fm.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: working.path) { try working.move(to: place) } else {
            try fm.createDirectory(at: place, withIntermediateDirectories: true)
        }
        store.update(taskID) { $0.folderName = named.folderName; $0.title = named.title }
        return place
    }

    /// The files of an `unknown` task are known: one makes it a file task, more a folder task with a
    /// folder named like the file would have been. Files that all lie in one folder (an unpacked
    /// archive) bring theirs. Others it had been told of are gone.
    public func decideKind(_ taskID: UUID, made: Set<UUID>) {
        guard let task = store.task(taskID), task.kind == .unknown else { return }
        let several = made.count > 1
        let paths = task.entries.filter { made.contains($0.id) }.map { $0.path.split(separator: "/").first.map(String.init) ?? "" }
        let shared = several && Set(paths).count == 1 ? paths[0] : ""
        let wanted = task.chosenName ?? task.engineName ?? (shared.isEmpty ? task.title : shared)
        let folder = several ? freeFolderName(FileNames.sanitize(FileNames.stem(wanted), fallback: "download"), in: task.directory, of: task.outside) : nil
        store.update(taskID) { task in
            if !made.isEmpty { task.entries.removeAll { !made.contains($0.id) } }
            task.kind = several ? .folder : .file
            task.folderName = folder
            if let folder {
                if !task.hasOwnTitle || task.title == wanted { task.title = folder }
                if !shared.isEmpty {
                    for i in task.entries.indices { task.entries[i].path = task.entries[i].path.split(separator: "/").dropFirst().joined(separator: "/") }
                }
            } else if made.count == 1 {
                task.entries[0].path = "" // the only one: no folder for it
            }
        }
    }

    public func engine(_ taskID: UUID, files: [EngineFileInfo]) {
        guard let task = store.task(taskID) else { return }
        // Not those the user has taken away since.
        let files = task.leftOut.map { gone in files.filter { !gone.contains(FileNames.kept($0.path)) } } ?? files
        let ready = Dictionary(files.compactMap { file in file.ready.map { (FileNames.kept(file.path), $0) } }) { $1 }
        readyParts[taskID] = ready.isEmpty ? nil : ready
        let known = Dictionary(files.compactMap { file in file.film.map { (FileNames.kept(file.path), $0) } }) { $1 }
        films[taskID] = known.isEmpty ? nil : known
        let elsewhere = Dictionary(files.compactMap { file in file.origin.map { (FileNames.kept(file.path), $0) } }) { $1 }
        origins[taskID] = elsewhere.isEmpty ? nil : elsewhere
        let request = task.effectiveDescriptor.plainRequests.first ?? task.entries.first?.request
        var reported = files.compactMap { file -> (file: EngineFileInfo, name: String, dir: String)? in
            let parts = FileNames.kept(file.path).split(separator: "/").map(String.init)
            guard let name = parts.last else { return nil }
            return (file, name, parts.dropLast().joined(separator: "/"))
        }
        // A file task has one file: the one it already has, else the first.
        if task.kind == .file, reported.count > 1 {
            reported = [reported.first { file in task.entries.contains { $0.name == file.name && $0.path == file.dir } } ?? reported[0]]
        }
        store.update(taskID) { task in
            // The one entry the task was added with (named after the link) is a placeholder until the
            // engine names its files: when none of them is it, the first takes its place (an archive
            // that unpacks to other files, a server that names the file).
            var placeholder: Int? = nil
            if task.entries.count == 1, task.entries[0].savedPath == nil, task.entries[0].state != .completed,
               !reported.contains(where: { $0.name == task.entries[0].name && $0.dir == task.entries[0].path }) {
                placeholder = 0
            }
            // There may be thousands: found by their places, not one after another.
            var places = Dictionary(task.entries.enumerated().map { ([$1.path, $1.name], $0) }, uniquingKeysWith: { first, _ in first })
            for (file, name, dir) in reported {
                if let i = places[[dir, name]] ?? placeholder {
                    placeholder = nil
                    places[[dir, name]] = i
                    task.entries[i].name = name
                    task.entries[i].path = dir
                    task.entries[i].receivedBytes = file.receivedBytes
                    if let size = file.size { (task.entries[i].expectedBytes, task.entries[i].isEstimate) = (size, nil) }
                } else if let request {
                    var entry = TaskEntry(name: name, path: dir, request: request, expectedBytes: file.size)
                    entry.receivedBytes = file.receivedBytes
                    entry.state = .downloading
                    places[[dir, name]] = task.entries.count
                    task.entries.append(entry)
                }
            }
        }
    }

    public func engine(_ taskID: UUID, state: EngineReportedState) {
        guard let task = store.task(taskID) else { return }
        if state != .running, state != .elsewhere { store.keepInfo(taskID) }
        switch state {
        case .running, .elsewhere:
            store.update(taskID) { ($0.needsLogin, $0.goesOnElsewhere) = (nil, state == .elsewhere ? true : nil) }
            // Work on a task that was done (`EngineStart.idle`) is work on all of it.
            let wasDone = task.state == .completed
            setEntries(taskID, where: { wasDone || $0 != .completed }) { $0.state = .downloading; $0.error = nil }
            if wasDone { store.update(taskID) { $0.completedAt = nil } }
        case .seeding:
            placeSeeded(task)
            store.update(taskID) { ($0.stageProgress, $0.goesOnElsewhere) = (nil, nil) }
            setEntries(taskID, where: { _ in true }) { $0.state = .seeding }
        case .needsUser(let message):
            setEntries(taskID, where: { $0 != .completed }) { $0.state = .needsUser; $0.error = message }
        case .needsLogin(let account, let message):
            store.update(taskID) { $0.needsLogin = account ?? "" }
            setEntries(taskID, where: { $0 != .completed }) { $0.state = .needsUser; $0.error = message }
        case .failed(let message):
            setEntries(taskID, where: { $0 != .completed }) { $0.state = .failed; $0.error = message }
            pauseSubtasks(of: taskID)
        case .completed:
            let left = placeWorkingFiles(of: task)
            // Files added while it ran that the engine never reported: not done, the task starts again for them.
            let reported = Set(task.entries.filter { $0.receivedBytes > 0 || $0.savedPath != nil }.map(\.id))
            let late = (addedWhileRunning.removeValue(forKey: taskID) ?? []).subtracting(reported)
            store.update(taskID) { task in
                (task.stageProgress, task.goesOnElsewhere, task.filesAgain) = (nil, nil, nil)
                for i in task.entries.indices where !late.contains(task.entries[i].id) && !left.contains(task.entries[i].id) {
                    (task.entries[i].state, task.entries[i].error) = (.completed, nil)
                    if let size = task.entries[i].expectedBytes { task.entries[i].receivedBytes = size }
                }
            }
            (readyParts[taskID], films[taskID], origins[taskID]) = (nil, nil, nil)
            transfers?.forget(taskID: taskID)
            removeSubtasks(of: taskID)
            if !late.isEmpty { startOrQueue(taskID) }
        }
    }

    /// The files of a folder task lie where they stay: once they are finished the user can have them.
    private func notePlaces(_ taskID: UUID) {
        guard let task = store.task(taskID), !task.worksApart, layout != nil else { return }
        let inside = folder(for: task), above = [task.directory.map(FileNames.sanitizePath) ?? "", task.folderName ?? ""].filter { !$0.isEmpty }.joined(separator: "/")
        let there = Set(task.entries.filter { $0.savedPath == nil && FileManager.default.fileExists(atPath: inside.appendingPathComponent($0.innerPath).path) }.map(\.id))
        guard !there.isEmpty else { return }
        store.update(taskID) { task in
            for i in task.entries.indices where there.contains(task.entries[i].id) { task.entries[i].savedPath = above + "/" + task.entries[i].innerPath }
        }
    }

    /// All is here, and the engine still gives it to others from its working folder: the user has the same files in their place, as
    /// further names of them. Where a disk has no such thing they come when the engine is through.
    private func placeSeeded(_ task: DownloadTask) {
        guard task.worksApart, let layout, task.entries.contains(where: { $0.savedPath == nil }) else { return notePlaces(task.id) }
        let working = folder(for: task), names = working.appendingPathComponent(".names-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: names) }
        var made: [UUID: URL] = [:]
        do {
            try FileManager.default.createDirectory(at: names, withIntermediateDirectories: true)
            for entry in task.entries where entry.savedPath == nil {
                guard !entry.name.isEmpty, let file = try EngineFolder.file(entry.innerPath, in: working) else { continue }
                let name = names.appendingPathComponent(entry.id.uuidString)
                try FileManager.default.linkItem(at: file, to: name)
                made[entry.id] = name
            }
        } catch { return }
        decideKind(task.id, made: Set(made.keys))
        store.placeFinishedFiles(taskID: task.id, made, layout: layout)
    }

    /// Where an engine works that is not in the task's own folder.
    private func workingFolder(_ taskID: UUID, _ task: DownloadTask) -> URL {
        var apart = task
        (apart.kind, apart.folderName) = (.unknown, nil)
        return folder(for: apart)
    }

    public func engine(_ taskID: UUID, save: JSONValue) {
        // Saving null clears what the engine kept.
        store.update(taskID) { $0.engineState = save == .null ? nil : save }
    }

    public func engine(_ taskID: UUID, transfer order: TransferOrder) throws -> UUID {
        guard let task = store.task(taskID) else { throw EngineContractError.unknownTask }
        guard let transfers else { throw EngineContractError.noTransferService }
        let path = try EngineFolder.parts(order.file).joined(separator: "/")
        let request: TaskRequest
        switch order.request {
        case .request(let r): request = r
        // Web-page request references arrive with the local proxy (plan section 10, stage 6).
        case .ref(let ref): throw EngineContractError.requestReferenceUnavailable(ref)
        }
        var job = TransferJob(taskID: taskID, request: request, file: path,
                              destination: folder(for: task).appendingPathComponent(path))
        job.isUrgent = order.isUrgent
        guard request.usesCookieJar else {
            transfers.start(job)
            return job.id
        }
        // A `cookies: "jar"` request gets the login cookie now (plan section 9); without login data
        // (the plugin may not use it) it goes without.
        let jar = task.loginPlugin.flatMap { cookieJar?($0) }
        Task { @MainActor [weak self, job] in
            var job = job
            if let cookie = await jar?.cookieHeader(for: request.url) { job.runtimeHeaders["Cookie"] = cookie }
            guard let self, self.store.task(taskID) != nil else { return }
            self.transfers?.start(job)
        }
        return job.id
    }

    public func engine(_ taskID: UUID, cancelTransfer id: UUID) {
        transfers?.cancel(id)
    }

    private func transferReported(_ taskID: UUID, _ event: TransferEvent) {
        guard let task = store.task(taskID) else { return }
        engine(for: task.engine)?.transferEvent(taskID, event)
    }

    private func setEntries(_ taskID: UUID, where match: (TaskState) -> Bool, _ change: (inout TaskEntry) -> Void) {
        store.update(taskID) { task in
            for i in task.entries.indices where match(task.entries[i].state) { change(&task.entries[i]) }
        }
    }

    /// A file task's engine wrote into its working folder: move each finished file into place, as
    /// built-in engines do with `placeFinishedFile`.
    ///
    /// Only what the engine reported counts, and only if it is there: the rest was its own.
    /// - Returns: what could not get there. It has failed, and says why.
    private func placeWorkingFiles(of task: DownloadTask) -> Set<UUID> {
        guard task.worksApart, let layout else {
            notePlaces(task.id)
            // What it gave to others from there (`placeSeeded`).
            try? FileManager.default.removeItem(at: workingFolder(task.id, task))
            return []
        }
        if task.kind == .folder {
            do { _ = try giveFolder(task.id, name: FileNames.sanitize(task.title, fallback: "download")) } catch {
                setEntries(task.id, where: { _ in true }) { ($0.state, $0.error) = (.failed, error.told) }
                return Set(task.entries.map(\.id))
            }
            notePlaces(task.id)
            return []
        }
        let working = folder(for: task)
        var made: [(id: UUID, file: URL)] = []
        for entry in task.entries where entry.savedPath == nil {
            let path = entry.path.isEmpty ? entry.name : entry.path + "/" + entry.name
            guard !entry.name.isEmpty, let staged = try? EngineFolder.file(path, in: working) else { continue }
            made.append((entry.id, staged))
        }
        decideKind(task.id, made: Set(made.map(\.id)))
        store.placeFinishedFiles(taskID: task.id, Dictionary(uniqueKeysWithValues: made.map { ($0.id, $0.file) }), layout: layout)
        try? FileManager.default.removeItem(at: working)
        let tried = Set(made.map(\.id))
        return Set(store.task(task.id)?.entries.filter { tried.contains($0.id) && $0.savedPath == nil }.map(\.id) ?? [])
    }
}


/// Why a task could not be changed.
public enum TaskUpdateError: Error, LocalizedError, Equatable {
    case noTask
    /// Only folder tasks take more files or sub-folders.
    case notFolder

    public var errorDescription: String? {
        switch self {
        case .noTask: return L("Task not found")
        case .notFolder: return L("Files can only be added to folder tasks, not to single-file tasks")
        }
    }
}
