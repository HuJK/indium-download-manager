import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The engine area of a native plugin (`engine.env: "js"`, plan section 5): one QuickJS runtime per
/// running task, speaking the engine contract through `indium.engine` and the `indium.*` reports.
///
/// The three rules of section 5 hold: a runtime may end at any time and is started again with the
/// same descriptor (plus what it saved and how its subtasks went); it sees only its task's folder
/// and its area's permissions; and it reports progress itself. A runtime that only waits for its
/// subtasks is ended with the app, and started again when one is done.
@MainActor
public final class ScriptEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    public var timeout: TimeInterval = 60
    /// Web pages and questions (`indium.web`, `indium.prompt`).
    public weak var desk: ProgramDesk?

    private let store: TaskStore
    private let area: PluginArea
    private let context: @MainActor () -> PluginScriptContext
    private var isForeground = true

    private final class Run {
        let runtime: JSRuntimeHost
        var ready: Task<Void, Error>?
        var finished = false
        var seat: ProgramSeat?
        /// Page events from before the scripts were loaded; nil afterwards.
        var early: [@MainActor () -> Void]? = []
        @MainActor func close() {
            seat?.end()
            runtime.close()
        }
        init(runtime: JSRuntimeHost) { self.runtime = runtime }
    }
    private var runs: [UUID: Run] = [:]
    /// Task folders, read on the JS thread by `indium.fs`.
    private let folders = FolderTable()

    public init(ref: EngineRef, area: PluginArea, store: TaskStore, context: @escaping @MainActor () -> PluginScriptContext) {
        self.ref = ref
        self.area = area
        self.store = store
        self.context = context
    }

    package var host: EngineHost? { coordinator }

    // MARK: Contract

    /// In a runtime of its own, which ends with the answer.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        let context = context(), area = area, timeout = timeout
        let runtime = PluginScripts.makeRuntime(context, area: area, name: "add", timeout: timeout, connection: offer.request.connection)
        let seat = desk?.seat(.interface(UUID()), plugin: context.plugin, area: area) { [weak runtime] event, done in
            guard let runtime else { return done() }
            runtime.submit("__indium_dispatch('page', \(event.jsonString))", timeout: timeout) { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
            }
        }
        ProgramSeat.install(runtime) { [weak seat] _ in seat }
        defer {
            seat?.end()
            runtime.close()
        }
        do {
            return try await withTaskCancellationHandler {
                try await PluginScripts.load(runtime, context, area: area, timeout: timeout)
                let value = try await runtime.evaluate(EngineAdd.script(EngineAdd.params(offer, seat)), timeout: EngineAdd.patience)
                var answer = try EngineAdd.answer(value, to: offer, of: context.plugin)
                answer?.bySubtasks = try await runtime.evaluate("__indium_has('start')", timeout: timeout) != .bool(true)
                return answer
            } onCancel: {
                runtime.close()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw PluginScripts.userFacing(error)
        }
    }

    private func folder(of taskID: UUID) -> URL? { store.task(taskID).flatMap { coordinator?.folder(for: $0) } }

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        desk?.receive(message)
        guard isForeground else {
            setEntries(message.taskID, .needsForeground)
            return
        }
        host?.engine(message.taskID, state: .running)
        let run = runs[message.taskID] ?? makeRun(message.taskID, folder: message.folder)
        run.seat?.folder = { [weak self] in self?.folder(of: message.taskID) }
        dispatch(message.taskID, folder: message.folder, event: "start", .object(EngineOps.start(message, store.task(message.taskID), run.seat)))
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
        // One that is not running reads it in its next `start`.
        guard runs[taskID] != nil, let task = store.task(taskID), let coordinator else { return }
        let payload: JSHostValue
        switch message {
        case .options(let values): payload = ["options": .object(values.compactMapValues { JSHostValue(json: $0) })]
        case .descriptor(let descriptor): payload = ["descriptor": Self.json(descriptor)]
        }
        dispatch(taskID, folder: coordinator.folder(for: task), event: "update", payload)
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        guard runs[taskID] != nil, let task = store.task(taskID), let coordinator else { return }
        dispatch(taskID, folder: coordinator.folder(for: task), event: "priority", ["files": JSHostValue(json: WantedFile.json(files)) ?? .array([])])
    }

    public func settingsChanged(_ change: SettingsChange) {
        for run in runs.values {
            run.runtime.submit(PluginScripts.settingsScript(change), timeout: timeout) { [context] result in
                guard case .failure(let error) = result else { return }
                Task { @MainActor in context().logger(.error, "settings failed: \(error.localizedDescription)") }
            }
        }
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let name: String
        switch reason {
        case .pause: name = "pause"
        case .background: name = "background"
        case .cancel: name = "cancel"
        }
        if let run = runs[taskID] {
            // The plugin gets until the deadline to tidy up; then the runtime ends either way.
            let wait = max(0.1, deadline.timeIntervalSinceNow)
            run.seat?.end()
            Task { [weak self] in
                _ = try? await run.runtime.evaluate("__indium_dispatch('stop', \(JSHostValue.object(["reason": .string(name)]).jsonString))",
                                                    timeout: wait)
                run.runtime.close()
                _ = self
            }
            runs[taskID] = nil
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
            store.remove(taskID)
        }
    }

    public func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) {
        guard let task = store.task(taskID), let coordinator else { return }
        guard runs[taskID] != nil else {
            // Progress alone does not wake an ended runtime; the rest it reads in `start`.
            if event.kind == .progress { EngineOps.reportSubtasks(taskID, store, host) } else if event.kind != .state { start(taskID) }
            return
        }
        dispatch(taskID, folder: coordinator.folder(for: task), event: "child", .object(EngineOps.child(event)))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for id in Array(runs.keys) {
            if host?.subtasksGoOn(id) == true {
                // Its subtasks go on; the runtime does not.
                runs.removeValue(forKey: id)?.close()
            } else {
                stop(id, reason: .background, deadline: Date().addingTimeInterval(2))
            }
        }
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && task.runsOnEngine && runs[task.id] == nil
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { runs[taskID] != nil }

    // MARK: Runtime

    private func dispatch(_ taskID: UUID, folder: URL, event: String, _ payload: JSHostValue) {
        let run = runs[taskID] ?? makeRun(taskID, folder: folder)
        let previous = run.ready
        let timeout = self.timeout
        run.ready = Task { [weak self] in
            try await previous?.value
            do {
                _ = try await run.runtime.evaluate("__indium_dispatch(\(JSHostValue.string(event).jsonString), \(payload.jsonString))",
                                                   timeout: timeout)
            } catch {
                guard let self, self.runs[taskID] === run, !run.finished else { return }
                let message = PluginScripts.userFacing(error).localizedDescription
                self.context().logger(.error, "engine \(event) failed: \(message)")
                self.endRun(taskID)
                self.host?.engine(taskID, state: .failed(message))
            }
        }
    }

    private func makeRun(_ taskID: UUID, folder: URL) -> Run {
        let context = context()
        let runtime = PluginScripts.makeRuntime(context, area: area, name: "engine-\(taskID.uuidString.prefix(8))", timeout: timeout,
                                                taskRules: store.task(taskID)?.descriptor?.firewall)
        let run = Run(runtime: runtime)
        runs[taskID] = run
        installOps(runtime, taskID: taskID, folder: folder, run: run)
        let area = self.area, timeout = self.timeout
        run.seat = desk?.seat(.task(taskID), plugin: context.plugin, area: area) { [weak run] event, done in
            guard let run else { return done() }
            // Not after `start` and the like: a page asks while the program works.
            let send: @MainActor () -> Void = {
                run.runtime.submit("__indium_dispatch('page', \(event.jsonString))", timeout: timeout) { result in
                    if case .failure(let error) = result { context.logger(.error, "engine page failed: \(error.localizedDescription)") }
                    DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
                }
            }
            if run.early == nil { send() } else { run.early?.append(send) }
        }
        run.ready = Task { [weak self] in
            try await PluginScripts.load(runtime, context, area: area, timeout: timeout)
            if try await runtime.evaluate("__indium_has('start')", timeout: timeout) != .bool(true), let self, self.runs[taskID] === run {
                // The engine only lists files, and the task was made without asking it.
                self.endRun(taskID)
                self.coordinator?.fetchWithoutProgram(taskID)
                throw CancellationError()
            }
            let early = run.early ?? []
            run.early = nil
            early.forEach { $0() }
        }
        return run
    }

    private func endRun(_ taskID: UUID) {
        guard let run = runs.removeValue(forKey: taskID) else { return }
        run.finished = true
        run.close()
    }

    private func installOps(_ runtime: JSRuntimeHost, taskID: UUID, folder: URL, run: Run) {
        folders.set(taskID, folder)
        EngineOps.install(runtime, area: area, owner: self, task: { _ in taskID }, folder: { [folders] _, work in try folders.use(taskID, work) })
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }

    private static func json<T: Encodable>(_ value: T) -> JSHostValue { EngineOps.json(value) }
}

extension ScriptEngine: ScriptTaskOwner {
    func current(_ taskID: UUID, _ runtime: JSRuntimeHost) -> Bool { runs[taskID]?.runtime === runtime }
    package func end(_ taskID: UUID) { endRun(taskID) }
    package func seat(_ taskID: UUID) -> ProgramSeat? { runs[taskID]?.seat }
    var ownSeat: ProgramSeat? { nil }
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) { folders.move(taskID, move) }
}
