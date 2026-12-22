import DMCore
import Foundation

/// A daemon plugin (`type: "daemon"`, `runtime.env: "js"`, plan sections 4 and 5 守護進程型): one
/// QuickJS runtime for the whole plugin. It takes the new-task window's lines (`add`), runs all the
/// plugin's tasks (the engine messages, each with its task id), and answers its pages' `/api/…`
/// requests. It sees its tasks' folders and its own data folder (`indium.fs`), which its tasks share.
///
/// It runs while one of its tasks runs, a page or the new-task window asks it something; with none
/// of those for `idleTimeout` it is ended. Like an engine area it may end at any time: started
/// again, it first gets `tasks` (the app keeps the records), then a `start` for each task it is to
/// continue. A task only waiting for delegated transfers does not keep it running in the background.
@MainActor
public final class DaemonEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    /// Gives the runtime `indium.tasks` (create, mine) when the plugin declared `permissions.tasks`.
    public weak var operations: OperationLogicHost?
    /// For loading the scripts and for each event's handler.
    public var timeout: TimeInterval = 60
    /// Ended after this long with no running task and no request.
    public var idleTimeout: TimeInterval = 30
    /// Wall-clock limit of one page request or `add`.
    public var requestTimeout: TimeInterval = 900
    public var maxBodySize = 8 << 20

    private let plugin: InstalledPlugin
    private let area: PluginArea
    private let store: TaskStore
    /// The plugin's own folder (`indium.fs`).
    public let dataFolder: URL
    private let context: @MainActor () -> PluginScriptContext
    private var isForeground = true

    private final class Runtime {
        let host: JSRuntimeHost
        var loaded = false
        var failed: Error?
        /// Scripts waiting for the runtime to load, in order.
        var queue: [(script: String, timeout: TimeInterval, done: @MainActor (Result<JSHostValue, Error>) -> Void)] = []
        var busy = 0
        var idle: Task<Void, Never>?
        init(host: JSRuntimeHost) { self.host = host }
    }
    private var runtime: Runtime?
    /// Tasks started on the runtime and not ended, with their delegated transfers.
    private var active: [UUID: Set<UUID>] = [:]
    /// Transfers of tasks whose runtime was ended while they ran.
    private var waiting: [UUID: Set<UUID>] = [:]
    /// Task folders, read on the JS thread by `indium.task(id).fs`.
    private let folders = FolderTable()

    public init(plugin: InstalledPlugin, ref: EngineRef, store: TaskStore, dataFolder: URL,
                context: @escaping @MainActor () -> PluginScriptContext) {
        self.plugin = plugin
        self.area = plugin.manifest.runtime ?? PluginArea(env: "js")
        self.ref = ref
        self.store = store
        self.dataFolder = dataFolder
        self.context = context
    }

    package var host: EngineHost? { coordinator }

    /// Whether the runtime is running now.
    public var isRunning: Bool { runtime != nil }

    // MARK: The daemon's own messages

    /// `add`: one line of the new-task window and its field values. Every file it answers goes to
    /// this daemon. Nil when the plugin has no onAdd handler or found nothing.
    public func add(_ request: TaskRequest, options: [String: JSONValue] = [:]) async throws -> PluginResolution? {
        let input = (request.rawURL ?? request.url).absoluteString
        let opts = JSHostValue.object(options.compactMapValues { JSHostValue(json: $0) })
        let value: JSHostValue
        do {
            value = try await call("__indium_add(\(JSHostValue.string(input).jsonString), \(opts.jsonString))", timeout: requestTimeout)
        } catch {
            throw PluginScripts.userFacing(error)
        }
        guard var resolution = try PluginOperations.resolution(from: value, plugin: plugin, base: request) else { return nil }
        resolution.engines = resolution.resource.files.map { _ in ref.id }
        return resolution
    }

    /// `request`: a page's `/api/…` request. Errors in the plugin become 500 responses.
    public func request(_ request: PluginHTTPRequest) async -> PluginHTTPResponse {
        if let body = request.body, body.count > maxBodySize { return .error(413, "request body too large") }
        do {
            let value = try await call("__indium_request(\(OperationLogicHost.requestValue(request).jsonString))", timeout: requestTimeout)
            return try OperationLogicHost.response(from: value)
        } catch {
            context().logger(.error, "request \(request.method) \(request.path) failed: \(error.localizedDescription)")
            return .error(500, error.localizedDescription)
        }
    }

    /// Ends the runtime (the plugin was turned off, removed or updated). Its running tasks are
    /// started again by the next engine registered for them.
    public func shutDown() {
        for id in Array(active.keys) { setEntries(id, .queued) }
        active = [:]
        closeRuntime()
    }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        guard isForeground else {
            setEntries(message.taskID, .needsForeground)
            return
        }
        host?.engine(message.taskID, state: .running)
        if active[message.taskID] == nil { active[message.taskID] = waiting.removeValue(forKey: message.taskID) ?? [] }
        folders.set(message.taskID, message.folder)
        let payload: JSHostValue = [
            "task": .string(message.taskID.uuidString),
            "descriptor": EngineOps.json(message.descriptor),
            "saved": message.savedState.flatMap(JSHostValue.init(json:)) ?? .null,
            "transfers": EngineOps.json(message.transfers),
            "options": .object(message.pendingOptions.compactMapValues { JSHostValue(json: $0) }),
            "files": EngineOps.files(of: store.task(message.taskID)),
        ]
        dispatch(message.taskID, "start", payload)
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID), let coordinator else { return }
        start(coordinator.startMessage(for: task))
    }

    public func pause(_ taskID: UUID) { stop(taskID, reason: .pause, deadline: Date().addingTimeInterval(5)) }

    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        stop(taskID, reason: .cancel(deleteFiles: deleteFiles), deadline: Date().addingTimeInterval(5))
    }

    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard active[taskID] != nil else { return }
        var payload: [String: JSHostValue] = ["task": .string(taskID.uuidString)]
        switch message {
        case .options(let values): payload["options"] = .object(values.compactMapValues { JSHostValue(json: $0) })
        case .descriptor(let descriptor):
            // With the task's files, so a daemon can go on with the longer list (a handle's add).
            payload["descriptor"] = EngineOps.json(descriptor)
            payload["files"] = EngineOps.files(of: store.task(taskID))
        }
        dispatch(taskID, "update", .object(payload))
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let name: String
        switch reason {
        case .pause: name = "pause"
        case .background: name = "background"
        case .cancel: name = "cancel"
        }
        if active.removeValue(forKey: taskID) != nil, runtime != nil {
            let payload: JSHostValue = ["task": .string(taskID.uuidString), "reason": .string(name)]
            send("__indium_dispatch('stop', \(payload.jsonString))", timeout: max(0.1, deadline.timeIntervalSinceNow)) { _ in }
        }
        for id in waiting.removeValue(forKey: taskID) ?? [] { host?.engine(taskID, cancelTransfer: id) }
        switch reason {
        case .pause: setEntries(taskID, .paused)
        case .background: setEntries(taskID, .needsForeground)
        case .cancel(let deleteFiles):
            if let task = store.task(taskID), let coordinator, deleteFiles || task.kind == .file {
                try? FileManager.default.removeItem(at: coordinator.folder(for: task))
                if deleteFiles, let root = coordinator.layout?.downloadsRoot {
                    for case let saved? in task.entries.map(\.savedPath) {
                        try? FileManager.default.removeItem(at: root.appendingPathComponent(saved))
                    }
                }
            }
            folders.set(taskID, nil)
            store.remove(taskID)
        }
        scheduleIdle()
    }

    public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {
        guard store.task(taskID) != nil else { return }
        let running = runtime != nil && active[taskID] != nil
        var payload: [String: JSHostValue] = ["task": .string(taskID.uuidString)]
        switch event {
        case .progress(let id, let received, let expected):
            // Progress alone does not wake the runtime.
            guard running else {
                host?.engine(taskID, progress: EngineProgress(receivedBytes: received, expectedBytes: expected))
                return
            }
            payload.merge(["type": "progress", "id": .string(id.uuidString), "received": .number(Double(received)),
                           "expected": expected.map { .number(Double($0)) } ?? .null]) { $1 }
        case .finished(let id, let file):
            payload.merge(["type": "finished", "id": .string(id.uuidString), "file": .string(file)]) { $1 }
            active[taskID]?.remove(id)
            waiting[taskID]?.remove(id)
        case .failed(let id, let file, let message):
            payload.merge(["type": "failed", "id": .string(id.uuidString), "file": .string(file),
                           "message": .string(message)]) { $1 }
            active[taskID]?.remove(id)
            waiting[taskID]?.remove(id)
        }
        // A task whose runtime was ended hears how its transfers went in its next `start`.
        guard running else { return start(taskID) }
        dispatch(taskID, "transfer", .object(payload))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for (id, transfers) in active {
            if transfers.isEmpty {
                setEntries(id, .needsForeground)
            } else {
                // Only waiting for transfers: they go on, the runtime does not.
                waiting[id, default: []].formUnion(transfers)
            }
        }
        guard let runtime else { return }
        for id in active.keys {
            let payload: JSHostValue = ["task": .string(id.uuidString), "reason": "background"]
            send("__indium_dispatch('stop', \(payload.jsonString))", timeout: 2) { _ in }
        }
        active = [:]
        let host = runtime.host
        self.runtime = nil
        runtime.idle?.cancel()
        // Two seconds to tidy up, then the runtime ends.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            host.close()
        }
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && active[task.id] == nil
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { active[taskID] != nil && active[taskID]?.isEmpty == true }

    // MARK: Runtime

    /// Sends an event about one task; a handler that fails fails the task.
    private func dispatch(_ taskID: UUID, _ event: String, _ payload: JSHostValue) {
        send("__indium_dispatch(\(JSHostValue.string(event).jsonString), \(payload.jsonString))", timeout: timeout) { [weak self] result in
            guard let self, case .failure(let error) = result, self.active[taskID] != nil else { return }
            let message = PluginScripts.userFacing(error).localizedDescription
            self.context().logger(.error, "\(event) failed: \(message)")
            self.active[taskID] = nil
            self.host?.engine(taskID, state: .failed(message))
            self.scheduleIdle()
        }
    }

    /// An event nobody answers (`indium.on`), only while the runtime is running.
    public func notify(_ event: String, _ payload: JSHostValue) {
        guard runtime != nil else { return }
        send("__indium_event(\(JSHostValue.string(event).jsonString), \(payload.jsonString))", timeout: timeout) { _ in }
    }

    private func call(_ script: String, timeout: TimeInterval) async throws -> JSHostValue {
        try await withCheckedThrowingContinuation { continuation in
            send(script, timeout: timeout) { continuation.resume(with: $0) }
        }
    }

    /// Queues a script on the runtime, starting it first if needed; scripts run in the order sent.
    private func send(_ script: String, timeout: TimeInterval, done: @escaping @MainActor (Result<JSHostValue, Error>) -> Void) {
        let runtime = self.runtime ?? launch()
        runtime.busy += 1
        runtime.idle?.cancel()
        let finish: @MainActor (Result<JSHostValue, Error>) -> Void = { [weak self] result in
            runtime.busy -= 1
            done(result)
            self?.scheduleIdle()
        }
        if let failed = runtime.failed { return finish(.failure(failed)) }
        guard runtime.loaded else {
            runtime.queue.append((script, timeout, finish))
            return
        }
        runtime.host.submit(script, timeout: timeout) { result in
            DispatchQueue.main.async { MainActor.assumeIsolated { finish(result) } }
        }
    }

    private func launch() -> Runtime {
        let context = context()
        let host = PluginScripts.makeRuntime(context, area: area, name: "daemon", timeout: timeout)
        let runtime = Runtime(host: host)
        self.runtime = runtime
        let folders = self.folders, data = dataFolder
        EngineOps.install(host, area: area, owner: self, task: { args in
            guard let id = args["task"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                throw JSHostError.typeError("use indium.task(id) for a task's reports")
            }
            return id
        }, folder: { args in
            guard let task = args["task"]?.stringValue else { return data }
            guard let id = UUID(uuidString: task), let folder = folders.get(id) else {
                throw JSHostError.typeError("task \(task) is not running here")
            }
            return folder
        })
        operations?.registerTasks(host, plugin: plugin, allowed: area.permissions.tasks)
        operations?.idleAgain[plugin.id] = { [weak self] in self?.scheduleIdle() }
        let tasks = JSHostValue.array(store.tasks.filter { $0.engine.id == ref.id }.map { task in
            [
                "task": .string(task.id.uuidString),
                "title": .string(task.title),
                "state": .string(task.state.rawValue),
                "descriptor": task.descriptor.map { EngineOps.json($0) } ?? .null,
                "saved": task.engineState.flatMap(JSHostValue.init(json:)) ?? .null,
            ]
        })
        let area = self.area, timeout = self.timeout
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        Task { @MainActor [weak self] in
            do {
                try await PluginScripts.load(host, context, area: area, timeout: timeout)
                _ = try await host.evaluate("__indium_dispatch('tasks', \(tasks.jsonString))", timeout: timeout)
                // `tasks.create` answered while no runtime was there (`indium.tasks.onAnswer`).
                for answer in self?.operations?.takeAnswers(self?.plugin.id ?? "") ?? [] {
                    _ = try? await host.evaluate("__indium_dispatch('answer', \(answer.jsonString))", timeout: timeout)
                }
            } catch {
                runtime.failed = PluginScripts.userFacing(error)
                context.logger(.error, "daemon failed to start: \(error.localizedDescription)")
            }
            runtime.loaded = true
            let queued = runtime.queue
            runtime.queue = []
            for item in queued {
                if let failed = runtime.failed {
                    item.done(.failure(failed))
                } else {
                    host.submit(item.script, timeout: item.timeout) { result in
                        DispatchQueue.main.async { MainActor.assumeIsolated { item.done(result) } }
                    }
                }
            }
            if runtime.failed != nil, let self, self.runtime === runtime { self.closeRuntime() }
        }
        return runtime
    }

    private func scheduleIdle() {
        guard let runtime, runtime.busy == 0, active.isEmpty, operations?.isWaitingForUser(plugin.id) != true else { return }
        runtime.idle?.cancel()
        let delay = idleTimeout
        runtime.idle = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.runtime === runtime, runtime.busy == 0, self.active.isEmpty,
                  self.operations?.isWaitingForUser(self.plugin.id) != true else { return }
            self.closeRuntime()
        }
    }

    private func closeRuntime() {
        guard let runtime else { return }
        self.runtime = nil
        runtime.idle?.cancel()
        runtime.host.close()
        for (id, transfers) in active where !transfers.isEmpty { waiting[id, default: []].formUnion(transfers) }
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }
}

extension DaemonEngine: ScriptTaskOwner {
    func current(_ taskID: UUID, _ runtime: JSRuntimeHost) -> Bool {
        self.runtime?.host === runtime && active[taskID] != nil
    }
    package func end(_ taskID: UUID) {
        active[taskID] = nil
        scheduleIdle()
    }
    package func transferStarted(_ taskID: UUID, _ id: UUID) { active[taskID]?.insert(id) }
    package func transferCancelled(_ taskID: UUID, _ id: UUID) { active[taskID]?.remove(id) }
}

/// Task id → folder, shared with the JS thread.
private final class FolderTable: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [UUID: URL] = [:]
    func set(_ id: UUID, _ folder: URL?) { lock.withLock { folders[id] = folder } }
    func get(_ id: UUID) -> URL? { lock.withLock { folders[id] } }
}
