import Foundation

/// Keeps foreground-only engines running after the app leaves the foreground: iOS 26's continued
/// processing task (the plan's 背景許可, section 12). The coordinator asks for one when the user starts
/// such a task; the provider shows the system's progress and ends the permit once those tasks are done.
@MainActor
public protocol BackgroundPermitProvider: AnyObject {
    /// True while a permit is held.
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
    /// Restarts the entries that were stopped by `enterBackground()`.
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
    private var engines: [String: DownloadEngine] = [:]
    /// Engine for tasks whose engine id nobody registered (an engine that failed to start, or a
    /// task saved by a newer version). Matches the old behaviour: they went to the HTTP engine.
    private let fallbackID: String
    public private(set) var isInForeground = true
    /// Where group folders are; without it, deleting a group with its files leaves the folder.
    public let layout: StorageLayout?
    /// How many tasks may download at once; 0 means no limit. Tasks over the limit wait as 排隊中.
    public var maxConcurrent: Int {
        didSet { scheduleQueuePump() }
    }
    /// Fetches delegated transfers; nil where the platform has none (then `transfer` fails).
    public var transfers: TransferService? {
        didSet {
            transfers?.onEvent = { [weak self] task, event in self?.transferReported(task, event) }
            transfers?.resolveDestination = { [weak self] job in
                guard let self, let task = self.store.task(job.taskID) else { return nil }
                return self.folder(for: task).appendingPathComponent(job.file)
            }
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
    /// Called after a task changed or was removed.
    public var onTaskChange: ((UUID) -> Void)?
    /// Files added to a running task (`addFiles`) since its engine was last started: an engine that
    /// reports the task complete before it saw the update has not done them (plan section 7).
    private var addedWhileRunning: [UUID: Set<UUID>] = [:]

    public init(store: TaskStore, layout: StorageLayout? = nil,
                declarations: [EngineDeclaration] = EngineDeclaration.builtins, fallback: EngineRef = .http,
                maxConcurrent: Int = 0) {
        self.store = store
        self.layout = layout
        self.selector = EngineSelector(declarations: declarations)
        self.fallbackID = fallback.id
        self.maxConcurrent = maxConcurrent
        store.onTaskChange = { [weak self] id in
            self?.scheduleQueuePump()
            self?.onTaskChange?(id)
        }
    }

    // MARK: Engines

    /// Makes an engine available. Its declaration comes from the selector's list (by id); an engine
    /// without one can still run its tasks but is never chosen for new work.
    public func register(_ engine: DownloadEngine) {
        engines[engine.ref.id] = engine
    }

    /// Makes a plugin's engine available, with its declaration (replacing an older one).
    public func register(_ engine: DownloadEngine, declaration: EngineDeclaration) {
        engines[engine.ref.id] = engine
        selector.declarations.removeAll { $0.ref.id == declaration.ref.id }
        selector.declarations.append(declaration)
    }

    /// Sends `start` again for an engine's tasks that were running when the app last ended: a plugin
    /// engine registered at launch picks up where it was (its saved state and its transfers say how far).
    public func restartRunning(engine id: String) {
        guard let engine = engines[id] else { return }
        for task in store.tasks where task.engine.id == id && !task.isWaitingInQueue
            && task.entries.contains(where: { [.downloading, .queued].contains($0.state) }) {
            engine.start(startMessage(for: task))
        }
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

    /// Picks the engine for new work. Engines that are declared but not registered (libtorrent
    /// failed to start) are not offered.
    public func select(_ choice: EngineChoice, for requests: [TaskRequest]) throws -> EngineSelection {
        var available = selector
        available.declarations = selector.declarations.filter { engines[$0.ref.id] != nil }
        return try available.select(choice, for: requests)
    }

    // MARK: Tasks

    /// The folder picked for a task must not be another task's, nor inside it (plan section 0). The
    /// windows ask before they add, so the user can pick again.
    public func checkFolder(_ directory: String?) throws {
        guard let folder = TaskPlacement(directory: directory).cleanDirectory else { return }
        if let owner = store.ownedFolders.owner(of: folder) { throw FolderOwnedError(folder: folder, owner: owner) }
    }

    /// For what is added without asking first: the downloads root in place of a folder that is a task's.
    public func freeDirectory(_ directory: String?) -> String? {
        store.ownedFolders.owner(of: directory) == nil ? directory : nil
    }

    /// Adds a task and starts it, or queues it when the limit is reached.
    public func add(_ task: DownloadTask) {
        var task = task
        task.directory = freeDirectory(task.directory)
        // A folder task gets a folder of its own, like a group (two subscriptions of one name).
        if task.kind == .folder, task.groupID == nil, let name = task.folderName {
            task.folderName = freeFolderName(name, in: task.directory)
        }
        store.add(task)
        startOrQueue(task.id)
    }

    public func pause(_ id: UUID) {
        guard let task = store.task(id) else { return }
        if task.isWaitingInQueue {
            // Never started: nothing for an engine to stop.
            store.update(id) { task in
                task.queuedAt = nil
                for i in task.entries.indices where task.entries[i].state == .queued { task.entries[i].state = .paused }
            }
            return
        }
        engine(for: task.engine)?.stop(id, reason: .pause, deadline: deadline)
    }

    public func resume(_ id: UUID) {
        guard store.task(id) != nil else { return }
        store.update(id) { $0.needsLogin = nil }
        startOrQueue(id)
    }

    /// The user signed in to a plugin's account: its tasks that waited for it go on. Returns how many.
    /// `account` nil means every account of the plugin.
    @discardableResult
    public func resumeAfterLogin(pluginID: String, account: String?) -> Int {
        let waiting = store.tasks.filter { task in
            guard let needed = task.needsLogin, task.engine.id == pluginID || task.source.pluginID == pluginID else { return false }
            return account == nil || needed.isEmpty || needed == account
        }
        waiting.forEach { resume($0.id) }
        return waiting.count
    }

    /// Takes over a task an engine added and started by itself (libtorrent adds a torrent once it has
    /// parsed it): over the limit it is paused and waits in the queue like any other; otherwise a
    /// foreground-only engine's task asks for a background permit.
    public func adopt(_ id: UUID) {
        guard let task = store.task(id), let engine = engine(for: task.engine) else { return }
        if !hasFreeSlot(for: id), [.queued, .downloading].contains(task.state) {
            engine.stop(id, reason: .pause, deadline: deadline)
            store.update(id) { task in
                task.queuedAt = Date()
                for i in task.entries.indices where task.entries[i].state == .paused { task.entries[i].state = .queued }
            }
        } else if engine is ForegroundOnlyEngine, isInForeground {
            backgroundPermits?.requestPermit()
        }
    }

    /// Sends a task changed options or a new descriptor (`update`). Both are kept in the task's descriptor.
    public func update(_ id: UUID, _ message: EngineUpdate) {
        guard let task = store.task(id) else { return }
        switch message {
        case .descriptor(let descriptor):
            store.update(id) { $0.descriptor = descriptor }
        case .options(let options):
            // An engine that is not running gets them with its next start. Tasks made before
            // descriptors existed (and the torrent engine's own) get one here to keep them in.
            store.update(id) { task in
                var descriptor = task.effectiveDescriptor
                descriptor.options.merge(options) { _, new in new }
                task.descriptor = descriptor
            }
        }
        engine(for: task.engine)?.update(id, message)
    }

    private var deadline: Date { Date().addingTimeInterval(stopGracePeriod) }

    // MARK: Updating a task (plan section 7, 新任務一律經過使用者)

    /// The new-task window's two fields, changed later from the task's page: the title any time; the
    /// file's name and folder while nothing of it was placed yet (`canMove`). Throws, changing
    /// nothing, when the folder is another task's.
    public func edit(_ id: UUID, _ placement: TaskPlacement) throws {
        guard let task = store.task(id) else { return }
        if task.canMove, placement.cleanDirectory != task.directory { try checkFolder(placement.directory) }
        store.update(id) { task in
            if let title = placement.cleanTitle { task.title = title }
            guard task.canMove else { return }
            if let name = placement.cleanName { task.place(name: name, title: placement.cleanTitle ?? task.title, running: true) }
            task.directory = placement.cleanDirectory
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
        var taken = Set(before.entries.map { (($0.path.isEmpty ? "" : $0.path + "/") + $0.name).lowercased() })
        let entries = files.map { file in
            let path = FileNames.sanitizePath(file.path)
            let wanted = FileNames.sanitize(file.name.isEmpty ? (FileNames.name(from: file.request.url) ?? "download") : file.name,
                                            fallback: "download")
            var name = wanted
            var n = 2
            while taken.contains(((path.isEmpty ? "" : path + "/") + name).lowercased()) {
                let ext = (wanted as NSString).pathExtension
                let stem = (wanted as NSString).deletingPathExtension
                name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                n += 1
            }
            taken.insert(((path.isEmpty ? "" : path + "/") + name).lowercased())
            return TaskEntry(name: name, path: path, request: file.request, expectedBytes: file.size)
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

    private func running(except id: UUID?) -> Int {
        store.tasks.filter { $0.id != id && !$0.isWaitingInQueue && [.queued, .downloading].contains($0.state) }.count
    }

    /// Whether a task may start now; the task itself does not count against the limit.
    private func hasFreeSlot(for id: UUID?) -> Bool { maxConcurrent <= 0 || running(except: id) < maxConcurrent }

    private func startOrQueue(_ id: UUID) {
        if hasFreeSlot(for: id) {
            store.update(id) { $0.queuedAt = nil }
            send(start: id)
        } else {
            store.update(id) { task in
                task.queuedAt = task.queuedAt ?? Date()
                for i in task.entries.indices where [.paused, .failed, .needsForeground, .needsUser].contains(task.entries[i].state) {
                    task.entries[i].state = .queued
                    task.entries[i].error = nil
                }
            }
        }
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
    /// background, tasks whose engine only runs in the foreground keep waiting.
    public func pumpQueue() {
        let waiting = store.tasks.filter(\.isWaitingInQueue).sorted { ($0.queuedAt ?? .distantPast) < ($1.queuedAt ?? .distantPast) }
        for task in waiting {
            guard hasFreeSlot(for: task.id) else { return }
            if !isInForeground, engine(for: task.engine) is ForegroundOnlyEngine { continue }
            store.update(task.id) { $0.queuedAt = nil }
            send(start: task.id)
        }
    }

    // MARK: Messages

    private func send(start id: UUID) {
        guard let task = store.task(id) else { return }
        addedWhileRunning[id] = nil
        guard let engine = engine(for: task.engine) else {
            // A plugin's engine that is gone or turned off: the task waits for it, and says why.
            store.update(id) { task in
                for i in task.entries.indices where task.entries[i].state != .completed {
                    task.entries[i].state = .needsUser
                    task.entries[i].error = "「\(task.engine.displayName)」已移除或停用"
                }
            }
            return
        }
        // Starting work that stops with the app: ask for a permit to keep it going (plan section 12).
        if engine is ForegroundOnlyEngine, isInForeground { backgroundPermits?.requestPermit() }
        let jarEntries = task.entries.filter { $0.request.usesCookieJar && $0.state != .completed }
        guard !jarEntries.isEmpty, let pluginID = task.source.pluginID ?? (task.engine.id.hasPrefix("builtin/") ? nil : task.engine.id),
              let jar = cookieJar?(pluginID) else {
            engine.start(startMessage(for: task))
            return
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
            var message = self.startMessage(for: current)
            message.cookieHeaders = headers
            engine.start(message)
        }
    }

    /// Tasks whose engine only runs in the foreground and that are still downloading: what a background
    /// permit is for. Seeding alone does not keep one.
    public var foregroundOnlyWork: [DownloadTask] {
        store.tasks.filter { task in
            guard !task.isWaitingInQueue, [.queued, .downloading].contains(task.state),
                  let engine = engine(for: task.engine) as? ForegroundOnlyEngine else { return false }
            return engine.needsForeground(task.id)
        }
    }

    /// The `start` message for a task.
    public func startMessage(for task: DownloadTask) -> EngineStart {
        EngineStart(taskID: task.id, descriptor: task.effectiveDescriptor, savedState: task.engineState,
                    transfers: transfers?.statuses(taskID: task.id) ?? [], folder: folder(for: task))
    }

    /// The task's folder, the only place its engine may write: a folder task's own folder (inside its
    /// group's), or a working folder for a file task, whose finished files then move into place.
    public func folder(for task: DownloadTask) -> URL {
        let root = layout?.downloadsRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("Indium-downloads")
        if task.kind == .folder, let name = task.folderName {
            let place = layout ?? StorageLayout(downloadsRoot: root, supportRoot: root)
            let dir = place.base(for: task, group: task.groupID.flatMap { store.group($0) })
            return dir.appendingPathComponent(FileNames.sanitize(name, fallback: "download"), isDirectory: true)
        }
        let staging = layout?.stagingDir ?? FileManager.default.temporaryDirectory.appendingPathComponent("Indium-staging")
        return staging.appendingPathComponent("tasks", isDirectory: true).appendingPathComponent(task.id.uuidString, isDirectory: true)
    }

    /// Removes a task; its engine stops it first. Without an engine the record just goes away.
    /// The last task of a group takes the group with it (and its folder, when deleting files).
    public func delete(_ id: UUID, deleteFiles: Bool) {
        guard let task = store.task(id) else { return }
        if let groupID = task.groupID, store.tasks(inGroup: groupID).count == 1 {
            return deleteGroup(groupID, deleteFiles: deleteFiles)
        }
        transfers?.cancelAll(taskID: id)
        if let engine = engine(for: task.engine) {
            engine.stop(id, reason: .cancel(deleteFiles: deleteFiles), deadline: deadline)
        } else {
            store.remove(id)
        }
    }

    // MARK: Groups

    /// Adds a single task or a group of them, and starts each on its own engine. A group gets a
    /// folder of its own: when the name is taken (the same link resolved twice), " (1)" and so on
    /// is added, so deleting one group's files never touches another's.
    public func add(_ batch: TaskBatch) {
        var batch = batch
        for i in batch.tasks.indices { batch.tasks[i].directory = freeDirectory(batch.tasks[i].directory) }
        if var group = batch.group {
            group.directory = freeDirectory(group.directory)
            group.folderName = freeFolderName(group.folderName, in: group.directory)
            batch.group = group
        }
        store.add(batch)
        for task in batch.tasks { startOrQueue(task.id) }
    }

    /// The folders that groups and folder tasks use, as paths under the downloads root.
    private var usedFolderNames: Set<String> {
        Set(store.groups.map { Self.folderKey($0.folderName, in: $0.directory) })
            .union(store.tasks.filter { $0.groupID == nil && $0.kind == .folder }
                .compactMap { task in task.folderName.map { Self.folderKey($0, in: task.directory) } })
    }

    private static func folderKey(_ name: String, in directory: String?) -> String {
        let dir = FileNames.sanitizePath(directory ?? "")
        return dir.isEmpty ? name : dir + "/" + name
    }

    /// A name for a task's own folder that is free where it goes (a group's folder, for one of a group).
    private func freeFolderName(_ name: String, for task: DownloadTask) -> String {
        guard let layout, let group = task.groupID.flatMap({ store.group($0) }) else { return freeFolderName(name, in: task.directory) }
        return FileNames.unique(layout.base(for: task, group: group).appendingPathComponent(name, isDirectory: true)).lastPathComponent
    }

    private func freeFolderName(_ name: String, in directory: String?) -> String {
        let used = usedFolderNames
        func taken(_ candidate: String) -> Bool {
            if used.contains(Self.folderKey(candidate, in: directory)) { return true }
            guard let url = layout?.folder(named: candidate, in: directory) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
        guard taken(name) else { return name }
        for i in 1... where !taken("\(name) (\(i))") { return "\(name) (\(i))" }
        return name
    }

    /// Pauses the group's tasks that are running or waiting.
    public func pauseGroup(_ id: UUID) {
        for task in store.tasks(inGroup: id) where [.queued, .downloading].contains(task.state) { pause(task.id) }
    }

    /// Resumes the group's paused and failed tasks.
    public func resumeGroup(_ id: UUID) {
        for task in store.tasks(inGroup: id) where [.paused, .failed, .needsForeground].contains(task.state) {
            resume(task.id)
        }
    }

    /// Removes a group and its tasks. With `deleteFiles`, each task's files go, then the group's
    /// folder. A folder another group still uses (possible in data from before folders were kept
    /// apart) is removed only once it is empty.
    public func deleteGroup(_ id: UUID, deleteFiles: Bool) {
        let group = store.group(id)
        for task in store.tasks(inGroup: id) {
            transfers?.cancelAll(taskID: task.id)
            if let engine = engine(for: task.engine) {
                engine.stop(task.id, reason: .cancel(deleteFiles: deleteFiles), deadline: deadline)
            }
        }
        store.removeGroup(id)
        guard deleteFiles, let group, let folder = layout?.folder(named: group.folderName, in: group.directory) else { return }
        let fm = FileManager.default
        if usedFolderNames.contains(Self.folderKey(group.folderName, in: group.directory)) {
            if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? fm.removeItem(at: folder) }
        } else {
            try? fm.removeItem(at: folder)
        }
    }

    // MARK: Foreground and background

    /// Every call is passed on, even a repeated one: engines ignore what does not apply to them,
    /// and the first "foreground" after launch is what restarts entries a relaunch interrupted.
    public func appDidEnterBackground() {
        isInForeground = false
        // With a background permit the engines keep running; they stop when it ends.
        if backgroundPermits?.isActive == true { return }
        for engine in foregroundOnlyEngines { engine.enterBackground() }
    }

    /// The permit ended (its work is done, the system took it back, or the user cancelled it from the
    /// system's progress UI). In the background, foreground-only engines stop now, as without a permit.
    public func backgroundPermitEnded() {
        guard !isInForeground else { return }
        for engine in foregroundOnlyEngines { engine.enterBackground() }
    }

    public func appWillEnterForeground() {
        isInForeground = true
        for engine in foregroundOnlyEngines { engine.enterForeground() }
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
    public func engine(_ taskID: UUID, progress: EngineProgress) {
        guard let task = store.task(taskID) else { return }
        store.setLiveProgress(taskID, progress)
        // A task with one file: the bytes are that file's. Several files report through `files`.
        if task.entries.count == 1, let entry = task.entries.first {
            store.updateEntry(task: taskID, entry: entry.id) {
                $0.receivedBytes = progress.receivedBytes
                if let expected = progress.expectedBytes { $0.expectedBytes = expected }
            }
        }
    }

    public func engine(_ taskID: UUID, fileName: String) -> URL? {
        guard let task = store.task(taskID), task.chosenName == nil, task.worksApart, task.entries.allSatisfy({ $0.savedPath == nil }) else { return nil }
        let name = FileNames.sanitize(fileName, fallback: "")
        guard !name.isEmpty else { return nil }
        if task.kind == .folder { return giveFolder(taskID, name: name) }
        store.update(taskID) { task in
            task.engineName = name
            if task.titleChosen != true { task.title = name }
        }
        return nil
    }

    /// A folder task that had no name gets its folder under the downloads root, with what its engine
    /// made so far. Returns the folder.
    private func giveFolder(_ taskID: UUID, name: String) -> URL? {
        guard layout != nil, let task = store.task(taskID), task.kind == .folder, task.folderName == nil else { return nil }
        let working = folder(for: task), folder = freeFolderName(name, for: task)
        var named = task
        named.folderName = folder
        if named.titleChosen != true { named.title = folder }
        let place = self.folder(for: named), fm = FileManager.default
        do {
            try fm.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: working.path) { try fm.moveItem(at: working, to: place) } else {
                try fm.createDirectory(at: place, withIntermediateDirectories: true)
            }
        } catch { return nil } // stays where it is; asked again at the end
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
        let shared = several && task.groupID == nil && Set(paths).count == 1 ? paths[0] : ""
        let wanted = task.chosenName ?? task.engineName ?? (shared.isEmpty ? task.title : shared)
        let folder = several ? freeFolderName(FileNames.sanitize(FileNames.stem(wanted), fallback: "download"), for: task) : nil
        store.update(taskID) { task in
            if !made.isEmpty { task.entries.removeAll { !made.contains($0.id) } }
            task.kind = several ? .folder : .file
            task.folderName = folder
            if let folder {
                if task.titleChosen != true || task.title == wanted { task.title = folder }
                if !shared.isEmpty {
                    for i in task.entries.indices { task.entries[i].path = task.entries[i].path.split(separator: "/").dropFirst().joined(separator: "/") }
                }
            } else if task.groupID == nil, made.count == 1 {
                task.entries[0].path = "" // the only one: no folder for it
            }
        }
    }

    public func engine(_ taskID: UUID, files: [EngineFileInfo]) {
        guard let task = store.task(taskID) else { return }
        let request = task.effectiveDescriptor.plainRequests.first ?? task.entries.first?.request
        var reported = files.compactMap { file -> (file: EngineFileInfo, name: String, dir: String)? in
            let parts = FileNames.sanitizePath(file.path).split(separator: "/").map(String.init)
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
            for (file, name, dir) in reported {
                if let i = task.entries.firstIndex(where: { $0.name == name && $0.path == dir }) ?? placeholder {
                    placeholder = nil
                    task.entries[i].name = name
                    task.entries[i].path = dir
                    task.entries[i].receivedBytes = file.receivedBytes
                    if let size = file.size { task.entries[i].expectedBytes = size }
                } else if let request {
                    var entry = TaskEntry(name: name, path: dir, request: request, expectedBytes: file.size)
                    entry.receivedBytes = file.receivedBytes
                    entry.state = .downloading
                    task.entries.append(entry)
                }
            }
        }
    }

    public func engine(_ taskID: UUID, state: EngineReportedState) {
        guard let task = store.task(taskID) else { return }
        switch state {
        case .running:
            store.update(taskID) { $0.needsLogin = nil }
            setEntries(taskID, where: { $0 != .completed }) { $0.state = .downloading; $0.error = nil }
        case .seeding:
            setEntries(taskID, where: { _ in true }) { $0.state = .seeding }
        case .needsUser(let message):
            setEntries(taskID, where: { $0 != .completed }) { $0.state = .needsUser; $0.error = message }
        case .needsLogin(let account, let message):
            store.update(taskID) { $0.needsLogin = account ?? "" }
            setEntries(taskID, where: { $0 != .completed }) { $0.state = .needsUser; $0.error = message }
        case .failed(let message):
            setEntries(taskID, where: { $0 != .completed }) { $0.state = .failed; $0.error = message }
        case .completed:
            placeWorkingFiles(of: task)
            // Files added while it ran that the engine never reported: not done, the task starts again for them.
            let reported = Set(task.entries.filter { $0.receivedBytes > 0 || $0.savedPath != nil }.map(\.id))
            let late = (addedWhileRunning.removeValue(forKey: taskID) ?? []).subtracting(reported)
            store.update(taskID) { task in
                for i in task.entries.indices where !late.contains(task.entries[i].id) {
                    task.entries[i].state = .completed
                    if let size = task.entries[i].expectedBytes { task.entries[i].receivedBytes = size }
                }
            }
            transfers?.forget(taskID: taskID)
            if !late.isEmpty { startOrQueue(taskID) }
        }
    }

    public func engine(_ taskID: UUID, save: JSONValue) {
        // Saving null clears what the engine kept.
        store.update(taskID) { $0.engineState = save == .null ? nil : save }
    }

    public func engine(_ taskID: UUID, transfer order: TransferOrder) throws -> UUID {
        guard let task = store.task(taskID) else { throw EngineContractError.unknownTask }
        guard let transfers else { throw EngineContractError.noTransferService }
        let parts = order.file.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        let path = FileNames.sanitizePath(order.file)
        guard !path.isEmpty, !order.file.hasPrefix("/"), !parts.contains("..") else {
            throw EngineContractError.pathOutsideTaskFolder(order.file)
        }
        let request: TaskRequest
        switch order.request {
        case .request(let r): request = r
        // Web-page request references arrive with the local proxy (plan section 10, stage 6).
        case .ref(let ref): throw EngineContractError.requestReferenceUnavailable(ref)
        }
        let job = TransferJob(taskID: taskID, request: request, file: path,
                              destination: folder(for: task).appendingPathComponent(path))
        guard request.usesCookieJar else {
            transfers.start(job)
            return job.id
        }
        // A `cookies: "jar"` request gets the login cookie now (plan section 9); without login data
        // (the plugin may not use it) it goes without.
        let jar = (task.source.pluginID ?? (task.engine.id.hasPrefix("builtin/") ? nil : task.engine.id)).flatMap { cookieJar?($0) }
        Task { @MainActor [weak self] in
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
    private func placeWorkingFiles(of task: DownloadTask) {
        guard task.worksApart, let layout else { return }
        if task.kind == .folder {
            _ = giveFolder(task.id, name: FileNames.sanitize(task.title, fallback: "download"))
            return
        }
        let working = folder(for: task)
        var made: [(id: UUID, file: URL)] = []
        for entry in task.entries where entry.savedPath == nil {
            let path = entry.path.isEmpty ? entry.name : entry.path + "/" + entry.name
            guard !entry.name.isEmpty, let staged = try? EngineFolder.file(path, in: working) else { continue }
            made.append((entry.id, staged))
        }
        decideKind(task.id, made: Set(made.map(\.id)))
        for (id, file) in made { store.placeFinishedFile(taskID: task.id, entryID: id, staged: file, suggestedName: nil, layout: layout) }
        try? FileManager.default.removeItem(at: working)
    }
}


/// Why a task could not be changed.
public enum TaskUpdateError: Error, LocalizedError, Equatable {
    case noTask
    /// Only folder tasks take more files or sub-folders.
    case notFolder

    public var errorDescription: String? {
        switch self {
        case .noTask: return "找不到這個任務"
        case .notFolder: return "只有資料夾類型的任務能加檔案；單檔任務不行"
        }
    }
}
