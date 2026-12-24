import DMCore
import Foundation

/// A daemon plugin (`type: "daemon"`, `runtime.env: "js"`, plan sections 4 and 5 daemon plugins): one
/// QuickJS runtime for the whole plugin. It takes the new-task window's lines (`add`), runs all the
/// plugin's tasks (the engine messages, each with its task id), and answers its pages' `/api/...`
/// requests. It sees its tasks' folders and its own data folder (`indium.fs`), which its tasks share.
///
/// It runs while one of its tasks runs, a page or the new-task window asks it something; with none
/// of those for `idleTimeout` it is ended. Like an engine area it may end at any time: started
/// again, it first gets `tasks` (the app keeps the records), then a `start` for each task it is to
/// continue. A task whose subtasks go on does not keep it running in the background.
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
    /// Wall-clock limit of one page request.
    public var requestTimeout: TimeInterval = 900
    public var maxBodySize = 8 << 20
    /// Web pages and questions (`indium.web`, `indium.prompt`).
    public weak var desk: ProgramDesk?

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
    /// Tasks started on the runtime and not ended.
    private var active: Set<UUID> = [] {
        didSet {
            for id in oldValue.subtracting(active) { seats.removeValue(forKey: id)?.end() }
        }
    }
    private var seats: [UUID: ProgramSeat] = [:]
    package private(set) var ownSeat: ProgramSeat?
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

    /// `add`, in the one runtime. A daemon that does not start tasks has their files fetched by the app.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        // The runtime, and its place at the desk, are there before the arguments are.
        _ = runtime ?? launch()
        let seat = ownSeat
        defer { if let file = offer.file { seat?.takeBack(file) } }
        do {
            let value = try await EngineAdd.wait { send(EngineAdd.script(EngineAdd.params(offer, seat)), timeout: EngineAdd.patience, done: $0) }
            var answer = try EngineAdd.answer(value, to: offer, of: plugin)
            answer?.bySubtasks = try await call("__indium_has('start')", timeout: timeout) != .bool(true)
            return answer
        } catch let error as CancellationError {
            throw error
        } catch {
            throw PluginScripts.userFacing(error)
        }
    }

    /// `request`: a page's `/api/...` request. Errors in the plugin become 500 responses.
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
        for id in active { setEntries(id, .queued) }
        active = []
        closeRuntime()
    }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        desk?.receive(message)
        guard isForeground else {
            setEntries(message.taskID, .needsForeground)
            return
        }
        host?.engine(message.taskID, state: .running)
        active.insert(message.taskID)
        let seat = seats[message.taskID] ?? desk?.seat(.task(message.taskID), plugin: plugin, area: area, tell: tell)
        seats[message.taskID] = seat
        folders.set(message.taskID, message.folder)
        folders.set(message.taskID, rules: message.descriptor.firewall ?? [])
        seat?.folder = { [weak self] in self?.store.task(message.taskID).flatMap { self?.coordinator?.folder(for: $0) } }
        let start = EngineOps.start(message, store.task(message.taskID), seat)
        send("__indium_has('start')", timeout: timeout) { [weak self] result in
            guard let self, self.active.contains(message.taskID) else { return }
            if case .success(let value) = result, value != .bool(true) {
                self.active.remove(message.taskID)
                self.coordinator?.fetchWithoutProgram(message.taskID)
                self.scheduleIdle()
            }
        }
        dispatch(message.taskID, "start", .object(start))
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
        guard active.contains(taskID) else { return }
        var payload: [String: JSHostValue] = ["task": .string(taskID.uuidString)]
        switch message {
        case .options(let values): payload["options"] = .object(values.compactMapValues { JSHostValue(json: $0) })
        case .descriptor(let descriptor):
            // With the task's files, so a daemon can go on with the longer list (a handle's add).
            payload["descriptor"] = EngineOps.json(descriptor)
            folders.set(taskID, rules: descriptor.firewall ?? [])
            payload["files"] = EngineOps.files(of: store.task(taskID))
        }
        dispatch(taskID, "update", .object(payload))
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        guard active.contains(taskID) else { return }
        dispatch(taskID, "priority", ["task": .string(taskID.uuidString), "files": JSHostValue(json: WantedFile.json(files)) ?? .array([])])
    }

    public func settingsChanged(_ change: SettingsChange) {
        guard runtime != nil else { return }
        send(PluginScripts.settingsScript(change), timeout: timeout) { [weak self] result in
            if case .failure(let error) = result { self?.context().logger(.error, "settings failed: \(error.localizedDescription)") }
        }
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let name: String
        switch reason {
        case .pause: name = "pause"
        case .background: name = "background"
        case .cancel: name = "cancel"
        }
        if active.remove(taskID) != nil, runtime != nil {
            let payload: JSHostValue = ["task": .string(taskID.uuidString), "reason": .string(name)]
            send("__indium_dispatch('stop', \(payload.jsonString))", timeout: max(0.1, deadline.timeIntervalSinceNow)) { _ in }
        }
        switch reason {
        case .pause: setEntries(taskID, .paused)
        case .background: setEntries(taskID, .needsForeground)
        case .cancel(let deleteFiles):
            if let task = store.task(taskID), let coordinator, deleteFiles || task.worksApart {
                try? FileManager.default.removeItem(at: coordinator.folder(for: task))
                if deleteFiles, let root = coordinator.layout?.downloadsRoot {
                    for case let saved? in task.entries.map(\.savedPath) {
                        try? FileManager.default.removeItem(at: root.appendingPathComponent(saved))
                    }
                }
            }
            folders.set(taskID, nil)
            folders.set(taskID, rules: nil)
            store.remove(taskID)
        }
        scheduleIdle()
    }

    public func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) {
        guard store.task(taskID) != nil else { return }
        guard runtime != nil, active.contains(taskID) else {
            // Progress alone does not wake the runtime; the rest it reads in the next `start`.
            if event.kind == .progress { EngineOps.reportSubtasks(taskID, store, host) } else if event.kind != .state { start(taskID) }
            return
        }
        dispatch(taskID, "child", .object(EngineOps.child(event).merging(["task": .string(taskID.uuidString)]) { $1 }))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        // Subtasks go on; the runtime does not.
        for id in active where host?.subtasksGoOn(id) != true { setEntries(id, .needsForeground) }
        guard let runtime else { return }
        for id in active {
            let payload: JSHostValue = ["task": .string(id.uuidString), "reason": "background"]
            send("__indium_dispatch('stop', \(payload.jsonString))", timeout: 2) { _ in }
        }
        active = []
        let host = runtime.host
        self.runtime = nil
        ownSeat?.end()
        ownSeat = nil
        runtime.idle?.cancel()
        // Two seconds to tidy up, then the runtime ends.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            host.close()
        }
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && task.runsOnEngine && !active.contains(task.id)
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { active.contains(taskID) && host?.subtasksGoOn(taskID) != true }

    // MARK: Runtime

    /// Sends an event about one task; a handler that fails fails the task.
    private func dispatch(_ taskID: UUID, _ event: String, _ payload: JSHostValue) {
        send("__indium_dispatch(\(JSHostValue.string(event).jsonString), \(payload.jsonString))", timeout: timeout) { [weak self] result in
            guard let self, case .failure(let error) = result, self.active.contains(taskID) else { return }
            let message = PluginScripts.userFacing(error).localizedDescription
            self.context().logger(.error, "\(event) failed: \(message)")
            self.active.remove(taskID)
            self.host?.engine(taskID, state: .failed(message))
            self.scheduleIdle()
        }
    }

    /// A page's event, for one of its tasks or for itself.
    private func tell(_ event: JSHostValue, _ done: @escaping @MainActor () -> Void) {
        guard runtime != nil else { return done() }
        send("__indium_dispatch('page', \(event.jsonString))", timeout: timeout) { [weak self] result in
            if case .failure(let error) = result { self?.context().logger(.error, "page failed: \(error.localizedDescription)") }
            done()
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

    /// Queues a script on the runtime, starting it first if needed; scripts run in the order sent. What it gives back ends
    /// the wait for the result; the script runs on.
    @discardableResult
    private func send(_ script: String, timeout: TimeInterval, done: @escaping @MainActor (Result<JSHostValue, Error>) -> Void) -> @MainActor () -> Void {
        let runtime = self.runtime ?? launch()
        runtime.busy += 1
        runtime.idle?.cancel()
        var isDone = false
        let finish: @MainActor (Result<JSHostValue, Error>) -> Void = { [weak self] result in
            guard !isDone else { return }
            isDone = true
            runtime.busy -= 1
            done(result)
            self?.scheduleIdle()
        }
        if let failed = runtime.failed { finish(.failure(failed)) } else if !runtime.loaded {
            runtime.queue.append((script, timeout, finish))
        } else {
            runtime.host.submit(script, timeout: timeout) { result in
                DispatchQueue.main.async { MainActor.assumeIsolated { finish(result) } }
            }
        }
        return { finish(.failure(CancellationError())) }
    }

    private func launch() -> Runtime {
        let context = context()
        let host = PluginScripts.makeRuntime(context, area: area, name: "daemon", timeout: timeout,
                                             rulesOfTask: { [folders] in UUID(uuidString: $0).flatMap(folders.rules) })
        let runtime = Runtime(host: host)
        self.runtime = runtime
        ownSeat?.end()
        ownSeat = desk?.seat(.interface(UUID()), plugin: plugin, area: area, tell: tell)
        let folders = self.folders, data = dataFolder
        EngineOps.install(host, area: area, owner: self, task: { args in
            guard let id = args["task"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                throw JSHostError.typeError("use indium.task(id) for a task's reports")
            }
            return id
        }, folder: { args, work in
            guard let task = args["task"]?.stringValue else { return try work(data) }
            guard let id = UUID(uuidString: task) else { throw JSHostError.typeError("task \(task) is not running here") }
            return try folders.use(id, work)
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
        ownSeat?.end()
        ownSeat = nil
        runtime.idle?.cancel()
        runtime.host.close()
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
        self.runtime?.host === runtime && active.contains(taskID)
    }
    package func end(_ taskID: UUID) {
        active.remove(taskID)
        scheduleIdle()
    }
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) { folders.move(taskID, move) }
    package func seat(_ taskID: UUID) -> ProgramSeat? { seats[taskID] }
}
