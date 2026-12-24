import DMCore
import Foundation

/// `builtin/gopeed`: the Task every converted Gopeed extension shares (docs/architecture-next.md, how Gopeed extensions map to the areas).
/// The app has one. An address goes through `onResolve` of every extension that matches (`add`), and each file of a task
/// through the event scripts of every extension it matches, in the order they were installed, each in a runtime of its
/// own with its own permissions and storage; the file itself is a subtask's.
///
/// ```
/// address -> onResolve of each -> the files
/// file    -> onStart of each (may change the request)
///         -> a subtask downloads it, on the engine that fits, or on builtin/webobj for a blob
/// subtask failed -> onError of each; when one calls continue(), from the start again
/// subtask done   -> onDone of each -> completed
/// ```
///
/// Which scripts run is `match.urls` (against the original address) and `match.labels`; an extension that was turned
/// off or removed has no say any more, and the task goes on without it.
///
/// Only the scripts need the app in front. While a subtask runs there is no runtime, and a download by the
/// system goes on in the background.
@MainActor
public final class GopeedEngine: ForegroundOnlyEngine {
    public nonisolated let ref = EngineRef.gopeed
    public weak var coordinator: TaskCoordinator?
    /// Where a page the user is to see waits for its turn.
    public weak var desk: ProgramDesk?
    /// How many times in a row onError may start one file again.
    public static let maxRetries = 5
    /// What one event of one extension may take.
    public var timeout: TimeInterval = 60

    private let store: TaskStore
    private let blobs: GopeedBlobRegistry?
    /// The extensions that are turned on, in the order they were installed, with their settings as they are now.
    private let extensions: @MainActor () -> [GopeedExtensionHost]
    private var isForeground = true

    /// One file that is under way.
    private struct Run {
        let token = UUID()
        /// Its scripts.
        var work: Task<Void, Never>?
        /// The subtask that downloads it.
        var child: UUID?
        var retries = 0
    }
    /// A task that is under way.
    private struct Running {
        var files: [UUID: Run] = [:]
        /// Those that have not begun: there are enough at once.
        var waiting: Set<UUID> = []
        var ranks: [UUID: Int] = [:]
        var rate = RateMeter()
    }
    private var running: [UUID: Running] = [:]
    private var filesAtOnce = 0
    /// The content each task was given or its scripts made, released with the task.
    private var contents: [UUID: Set<URL>] = [:]

    /// - Parameter blobs: where `gopeed.runtime.blob` URLs live; nil leaves blob results failing.
    public init(store: TaskStore, blobs: GopeedBlobRegistry?, extensions: @escaping @MainActor () -> [GopeedExtensionHost]) {
        self.store = store
        self.blobs = blobs
        self.extensions = extensions
    }

    private var host: EngineHost? { coordinator }

    // MARK: Asked about an address

    /// `onResolve` as Gopeed runs it: every extension that matches, in the order they were installed, on one request.
    /// Each sees what the ones before made of it, and the last to give a result has the say. Without a result, a
    /// changed request is the file. An extension that breaks is passed over; its message to the user is not.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        let request = offer.request, extensions = extensions()
        var current = request, found: (GopeedExtensionHost, ResolvedResource)?, last: GopeedExtensionHost?
        var message: Error?, failure: EngineAddError?
        for host in extensions {
            do {
                guard let made = try await host.onResolve(current, timeout: timeout) else { continue }
                message = nil
                if made.request != current {
                    last = host
                    current = made.request
                    if current.rawURL == nil, current.url != request.url { current.rawURL = request.rawURL ?? request.url }
                }
                if let resource = made.resource, !resource.files.isEmpty { found = (host, resource) }
            } catch let error as UserFacingError {
                message = error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                host.logger(.error, "onResolve failed: \(error.localizedDescription)")
                failure = failure ?? EngineAddError(host.plugin?.manifest.name ?? host.manifest.title ?? host.manifest.name, error)
            }
        }
        if let message, found == nil { throw message }
        if found == nil, let last {
            found = (last, ResolvedResource(files: [ResolvedFile(name: FileNames.name(from: current.url) ?? "", request: current)]))
        }
        guard let (host, resource) = found else {
            if let failure { throw failure }
            // Extensions that only change tasks (a proxy for every address) see a link nobody works out, too: in Gopeed
            // any link is a task they hear of.
            guard request.url.pathExtension.lowercased() != "torrent",
                  let host = extensions.first(where: { host in GopeedCompat.taskEvents.contains { host.handles(event: $0, request: request) } }) else { return nil }
            var answer = EngineAnswer()
            answer.plugin = host.plugin?.id
            return answer
        }
        var answer = EngineAnswer(name: resource.name, files: resource.files)
        answer.plugin = host.plugin?.id
        for (i, file) in resource.files.enumerated() where file.request.isBlob {
            guard let handle = blobs?.handle(for: file.request, name: file.name) else { throw UserFacingError(L("The file this plug-in made can't be opened here")) }
            answer.handles[i] = handle
        }
        return answer
    }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        let id = message.taskID
        guard let task = store.task(id) else { return }
        for case let content as ContentHandle in [message.handle].compactMap({ $0 }) + message.handles.values {
            content.take()
            contents[id, default: []].insert(content.request.url)
        }
        guard !task.entries.allSatisfy({ $0.state == .completed }) else { return complete(id) }
        let ranks = Dictionary(message.wanted.map { ($0.entry, $0.rank) }) { $1 }
        running[id, default: Running()].ranks = ranks
        begin(id, task.entries.filter { $0.state != .completed })
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID), let coordinator else { return }
        start(coordinator.startMessage(for: task))
    }

    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        // More files.
        guard case .descriptor = message, running[taskID] != nil, let task = store.task(taskID) else { return }
        begin(taskID, task.entries.filter { $0.state == .queued })
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        guard running[taskID] != nil else { return }
        running[taskID]?.ranks = Dictionary(files.map { ($0.entry, $0.rank) }) { $1 }
        pump(taskID)
    }

    public func limit(files: Int) {
        filesAtOnce = files
        Array(running.keys).forEach(pump)
    }

    public func pause(_ taskID: UUID) { stop(taskID, reason: .pause, deadline: Date()) }

    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        stop(taskID, reason: .cancel(deleteFiles: deleteFiles), deadline: Date())
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let files = running.removeValue(forKey: taskID)?.files ?? [:]
        files.values.forEach { $0.work?.cancel() }
        switch reason {
        case .pause:
            // Going on begins with onStart, which says whether this download is still the one.
            for case let child? in files.values.map(\.child) { try? host?.engine(taskID, subtask: child, .pause) }
            setEntries(taskID, .paused)
        case .background:
            setEntries(taskID, .needsForeground)
        case .cancel(let deleteFiles):
            release(taskID)
            if let task = store.task(taskID), let coordinator {
                if deleteFiles || task.worksApart { try? FileManager.default.removeItem(at: coordinator.folder(for: task)) }
                if deleteFiles, let layout = coordinator.layout {
                    for case let saved? in task.entries.map(\.savedPath) {
                        try? FileManager.default.removeItem(at: layout.root(for: task).appendingPathComponent(saved))
                    }
                }
            }
            store.remove(taskID)
        }
    }

    public func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) {
        let child = event.subtask
        guard let entry = running[taskID]?.files.first(where: { $0.value.child == child.id })?.key else { return }
        switch event.kind {
        case .progress:
            store.updateEntry(task: taskID, entry: entry) { entry in
                (entry.state, entry.error, entry.receivedBytes) = (.downloading, nil, child.received)
                if let size = child.expected { entry.expectedBytes = size }
            }
            guard let task = store.task(taskID) else { return }
            let rate = running[taskID]?.rate.add(task.receivedBytes)
            host?.engine(taskID, progress: EngineProgress(receivedBytes: task.receivedBytes, expectedBytes: task.expectedBytes, downloadRate: rate))
        case .finished:
            finish(taskID, entry, child.id)
        case .failed:
            running[taskID]?.files[entry]?.child = nil
            try? host?.engine(taskID, subtask: child.id, .remove)
            failed(taskID, entry, child.error ?? L("Download Failed"))
        case .state:
            // What the download waits for is what its file waits for.
            guard [.needsForeground, .needsUser, .downloading].contains(child.state) else { return }
            store.updateEntry(task: taskID, entry: entry) { ($0.state, $0.error) = (child.state, child.error) }
        }
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        // The scripts stop until the app is back; a subtask sees to itself.
        for (id, task) in running {
            for (entry, run) in task.files where run.child == nil {
                run.work?.cancel()
                end(id, entry, .needsForeground)
            }
            pump(id)
        }
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && !task.isWaitingInQueue && task.bySubtasks != true {
            let entries = task.entries.filter { $0.state == .needsForeground && running[task.id]?.files[$0.id] == nil }
            if !entries.isEmpty { begin(task.id, entries) }
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool {
        running[taskID].map { !$0.waiting.isEmpty || $0.files.values.contains { $0.child == nil } } ?? true
    }

    // MARK: Files

    /// These files are to be fetched; those whose subtasks went on, or came to an end, while this was not running are under way.
    private func begin(_ taskID: UUID, _ entries: [TaskEntry]) {
        let children = store.subtasks(of: taskID)
        for entry in entries where running[taskID]?.files[entry.id] == nil {
            let child = children.last { $0.subtask?.entry == entry.id }
            switch child?.state {
            case .completed?:
                running[taskID, default: Running()].files[entry.id] = Run(child: child?.id)
                finish(taskID, entry.id, child!.id)
            case nil, .paused?, .failed?:
                running[taskID, default: Running()].waiting.insert(entry.id)
                store.updateEntry(task: taskID, entry: entry.id) { ($0.state, $0.error) = (.queued, nil) }
            default:
                running[taskID, default: Running()].files[entry.id] = Run(child: child?.id)
                store.updateEntry(task: taskID, entry: entry.id) { ($0.state, $0.error) = (.downloading, nil) }
            }
        }
        pump(taskID)
    }

    /// Begins with files that wait while there is room: the one that plays, whatever goes on; then the next one; then as listed.
    private func pump(_ taskID: UUID) {
        guard let task = store.task(taskID), let now = running[taskID], !now.waiting.isEmpty else { return }
        let waiting = task.entries.enumerated().filter { now.waiting.contains($0.element.id) }
            .map { (rank: now.ranks[$0.element.id] ?? .max, place: $0.offset, entry: $0.element) }.sorted { ($0.rank, $0.place) < ($1.rank, $1.place) }
        for (rank, _, entry) in waiting {
            guard isForeground else {
                // Without scripts it is the system's to do, and nobody starts the next one later.
                if hears("onStart", entry.request) { end(taskID, entry.id, .needsForeground) } else { fetch(taskID, entry) }
                continue
            }
            guard rank == 1 || filesAtOnce <= 0 || (running[taskID]?.files.count ?? 0) < filesAtOnce else { return }
            fetch(taskID, entry)
        }
    }

    private func hears(_ event: String, _ request: TaskRequest) -> Bool { extensions().contains { $0.handles(event: event, request: request) } }

    private func fetch(_ taskID: UUID, _ entry: TaskEntry, retries: Int = 0) {
        running[taskID]?.waiting.remove(entry.id)
        var run = Run(retries: retries)
        let token = run.token
        store.updateEntry(task: taskID, entry: entry.id) { ($0.state, $0.error) = (.downloading, nil) }
        if hears("onStart", entry.request) {
            run.work = Task { [weak self] in await self?.prepare(taskID, entry, token: token) }
            running[taskID]?.files[entry.id] = run
        } else {
            running[taskID]?.files[entry.id] = run
            do { try download(taskID, entry, entry.request) } catch { failed(taskID, entry.id, error.localizedDescription) }
        }
    }

    /// The file is not under way any more.
    private func end(_ taskID: UUID, _ entryID: UUID, _ state: TaskState, _ error: String? = nil) {
        running[taskID]?.files[entryID] = nil
        running[taskID]?.waiting.remove(entryID)
        store.updateEntry(task: taskID, entry: entryID) { ($0.state, $0.error) = (state, error) }
        if let now = running[taskID], now.files.isEmpty, now.waiting.isEmpty { running[taskID] = nil } else if isForeground { pump(taskID) }
    }

    private func current(_ taskID: UUID, _ entryID: UUID, _ token: UUID) -> Bool { !Task.isCancelled && running[taskID]?.files[entryID]?.token == token }

    // MARK: Events

    /// Runs one event of every extension that matches, each on the request as the one before left it. An extension
    /// that breaks is passed over (its log says why); its message to the user ends the round.
    private func relay(_ event: String, _ taskID: UUID, _ entry: TaskEntry, status: String, error: String? = nil,
                       token: UUID) async throws -> (request: TaskRequest, continued: Bool) {
        var request = entry.request, continued = false
        for extensionHost in extensions() where extensionHost.handles(event: event, request: request) {
            guard let task = store.task(taskID) else { throw CancellationError() }
            let seat = extensionHost.plugin.flatMap { plugin in
                desk?.seat(.file(entry.id, of: taskID), plugin: plugin, area: PluginArea(env: "js")) { _, done in done() }
            }
            defer { seat?.end() }
            var turn: GopeedExtensionHost.Turn?
            if let seat { turn = { title in try await seat.waitForTurn(title.isEmpty ? L("\"\(seat.plugin.manifest.name)\" wants to open a page") : title) } }
            do {
                let result = try await extensionHost.runTaskEvent(event, task: Self.snapshot(task, entry, request: request, status: status), error: error, turn: turn)
                guard current(taskID, entry.id, token) else { throw CancellationError() }
                if let result {
                    if result.request.url != request.url { drop(request, of: taskID, for: result.request) }
                    request = result.request
                    continued = continued || result.continued
                }
            } catch let message as UserFacingError {
                throw message
            } catch {
                guard current(taskID, entry.id, token) else { throw CancellationError() }
                if case JSRuntimeError.timeout = error { throw UserFacingError(L("The plug-in's \(event) took too long")) }
                extensionHost.logger(.error, "\(event) failed: \(error.localizedDescription)")
            }
        }
        if request.isBlob { contents[taskID, default: []].insert(request.url) }
        if request != entry.request { store.updateEntry(task: taskID, entry: entry.id) { $0.request = request } }
        return (request, continued)
    }

    /// The request has another address now: content behind the old one is not needed any more.
    private func drop(_ old: TaskRequest, of taskID: UUID, for new: TaskRequest) {
        guard old.isBlob, old.url != new.url else { return }
        blobs?.release(old.url)
        contents[taskID]?.remove(old.url)
    }

    /// onStart, then the download.
    private func prepare(_ taskID: UUID, _ entry: TaskEntry, token: UUID) async {
        do {
            let request = try await relay("onStart", taskID, entry, status: "running", token: token).request
            guard current(taskID, entry.id, token) else { return }
            running[taskID]?.files[entry.id]?.work = nil
            try download(taskID, entry, request)
        } catch {
            guard current(taskID, entry.id, token) else { return }
            failed(taskID, entry.id, error.localizedDescription)
        }
    }

    private func download(_ taskID: UUID, _ entry: TaskEntry, _ request: TaskRequest) throws {
        guard let coordinator else { return }
        let old = store.subtasks(of: taskID).last { $0.subtask?.entry == entry.id }
        // The same download as before it was paused goes on where it was.
        if let old, old.state == .paused, request == entry.request {
            running[taskID]?.files[entry.id]?.child = old.id
            return try coordinator.engine(taskID, subtask: old.id, .resume)
        }
        if let old { try coordinator.engine(taskID, subtask: old.id, .remove) }
        var handle: GopeedBlobHandle?
        if request.isBlob {
            handle = blobs?.handle(for: request, name: entry.name, lent: true)
            guard handle != nil else { throw UserFacingError(L("The stream the plug-in made is no longer valid. Add this download again")) }
        }
        let file = ResolvedFile(name: entry.name, path: entry.path, size: entry.expectedBytes, request: request)
        running[taskID]?.files[entry.id]?.child = try coordinator.makeSubtask(of: taskID, SubtaskOrder(files: [file], engine: TaskDescriptor.auto), handle: handle, for: entry.id)
    }

    /// onDone, then completed. Whatever the scripts do then, the file is there.
    private func finish(_ taskID: UUID, _ entryID: UUID, _ child: UUID) {
        guard running[taskID]?.files[entryID]?.work == nil, let entry = store.task(taskID)?.entries.first(where: { $0.id == entryID }) else { return }
        guard hears("onDone", entry.request) else { return finished(taskID, entryID, child) }
        let run = Run()
        running[taskID]?.files[entryID] = run
        running[taskID]?.files[entryID]?.work = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.relay("onDone", taskID, entry, status: "done", token: run.token)
            } catch let message as UserFacingError {
                NSLog("[gopeed] onDone: \(message.message)")
            } catch {}
            guard self.current(taskID, entryID, run.token) else { return }
            self.finished(taskID, entryID, child)
        }
    }

    private func finished(_ taskID: UUID, _ entryID: UUID, _ child: UUID) {
        if let made = store.task(child) { coordinator?.putInPlace(made) }
        if store.task(taskID)?.entries.allSatisfy({ $0.state == .completed }) == true { complete(taskID) } else { end(taskID, entryID, .completed) }
    }

    private func complete(_ taskID: UUID) {
        running[taskID] = nil
        release(taskID)
        host?.engine(taskID, state: .completed)
    }

    /// onError; continue() starts the file again, otherwise it fails with the message.
    private func failed(_ taskID: UUID, _ entryID: UUID, _ message: String) {
        guard let entry = store.task(taskID)?.entries.first(where: { $0.id == entryID }) else { return }
        let used = running[taskID]?.files[entryID]?.retries ?? 0
        guard used < Self.maxRetries, hears("onError", entry.request) else { return end(taskID, entryID, .failed, message) }
        let run = Run(retries: used)
        running[taskID]?.files[entryID] = run
        running[taskID]?.files[entryID]?.work = Task { [weak self] in
            guard let self else { return }
            let decision = try? await self.relay("onError", taskID, entry, status: "error", error: message, token: run.token)
            guard self.current(taskID, entryID, run.token) else { return }
            guard decision?.continued == true, let entry = self.store.task(taskID)?.entries.first(where: { $0.id == entryID }) else {
                return self.end(taskID, entryID, .failed, message)
            }
            guard self.isForeground || !self.hears("onStart", entry.request) else { return self.end(taskID, entryID, .needsForeground) }
            self.fetch(taskID, entry, retries: used + 1)
        }
    }

    // MARK: Helpers

    private func release(_ taskID: UUID) {
        for url in contents.removeValue(forKey: taskID) ?? [] { blobs?.release(url) }
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }

    static func snapshot(_ task: DownloadTask, _ entry: TaskEntry, request: TaskRequest, status: String) -> GopeedTaskSnapshot {
        GopeedTaskSnapshot(id: entry.id.uuidString.lowercased(), name: entry.name.isEmpty ? task.title : entry.name,
                           status: status, request: request, size: entry.expectedBytes,
                           downloaded: entry.receivedBytes, createdAt: task.createdAt)
    }
}

/// Download rate over the last few seconds, from cumulative byte counts.
struct RateMeter {
    private var samples: [(time: Date, bytes: Int64)] = []

    mutating func add(_ bytes: Int64, now: Date = Date()) -> Int64? {
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.time) > 3 }
        guard let first = samples.first, now.timeIntervalSince(first.time) > 0.3 else { return nil }
        return max(0, Int64(Double(bytes - first.bytes) / now.timeIntervalSince(first.time)))
    }
}
