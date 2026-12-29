import DMCore
import Foundation

/// The engine area of a plug-in (`engine`, plan section 5): one program for each running task, in whatever environment the
/// plug-in names (`ProgramEnvironment`).
///
/// The three rules of section 5 hold: a program may end at any time and is started again with the same descriptor (plus
/// what it saved and how its subtasks went); it sees only its task's folder and its area's permissions; and it reports
/// progress itself. One that only waits for its subtasks is ended with the app, and started again when one is done.
@MainActor
public final class PluginTaskEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    /// For one event of a script.
    public var timeout: TimeInterval = 60
    /// Web pages and questions.
    public weak var desk: ProgramDesk?

    private let store: TaskStore
    private let area: PluginArea
    private let environment: ProgramEnvironment
    private let context: @MainActor () -> PluginScriptContext
    private var isForeground = true

    private final class Run {
        let calls: ProgramCalls
        var program: (any Program)!
        var seat: ProgramSeat?
        init(_ calls: ProgramCalls) { self.calls = calls }
        /// Started for a task that does not run, to hear what the user did.
        var isWoken = false

        @MainActor func end(after grace: TimeInterval = 0) {
            seat?.end()
            calls.end()
            program.end(after: grace)
        }
    }
    private var runs: [UUID: Run] = [:]
    /// Told to end, and maybe still at work in their task's folder: the task's next program waits for them.
    private var leaving: [UUID: any Program] = [:]
    private let places = TaskPlaces()

    public init(ref: EngineRef, area: PluginArea, store: TaskStore, environment: ProgramEnvironment = .script,
                context: @escaping @MainActor () -> PluginScriptContext) {
        self.ref = ref
        self.area = area
        self.store = store
        self.environment = environment
        self.context = context
    }

    package var host: EngineHost? { coordinator }

    // MARK: Contract

    /// In a program of its own, which ends with the answer.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        let context = context(), asked = Asked()
        let calls = ProgramCalls(context, area: area, owner: asked)
        var setup = ProgramSetup(context: context, area: area, name: "add", calls: calls, timeout: timeout)
        setup.connection = offer.request.connection
        setup.ended = { asked.fail($0 ?? UserFacingError(L("The plug-in's engine ended without an answer"))) }
        let program = environment.start(setup)
        calls.program = program
        asked.ownSeat = desk?.seat(.interface(UUID()), plugin: context.plugin, area: area, files: calls.files) { [weak program] event, done in
            guard let program, let params = event.objectValue else { return done() }
            program.call("engine.page", params, patience: self.timeout) { _ in done() }
        }
        defer {
            asked.ownSeat?.end()
            calls.end()
            program.end(after: 0)
        }
        do {
            let value = try await EngineAdd.wait { done in
                asked.fail = { done(.failure($0)) }
                return program.call("engine.add", EngineAdd.params(offer, asked.ownSeat), patience: EngineAdd.patience, done)
            }
            var answer = try EngineAdd.answer(value, to: offer, of: context.plugin)
            answer?.bySubtasks = try await program.call("engine.starts", [:], patience: timeout) == .bool(false)
            return answer
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        desk?.receive(message)
        guard isForeground else { return message.idle ? () : EngineOps.set(message.taskID, .needsForeground, store) }
        if !message.idle { host?.engine(message.taskID, state: .running) }
        let id = message.taskID
        let run = runs[id] ?? makeRun(id, folder: message.folder)
        run.isWoken = message.idle
        run.seat?.folder = { [weak self] in self?.store.task(id).flatMap { self?.coordinator?.folder(for: $0) } }
        places.set(id, rules: message.descriptor.firewall)
        run.program.call("engine.starts", [:], patience: timeout) { [weak self] result in
            guard let self, self.runs[id] === run, !run.isWoken, case .success(.bool(false)) = result else { return }
            // The engine only lists files, and the task was made without asking it.
            self.endRun(id)
            self.coordinator?.fetchWithoutProgram(id)
        }
        var begin = EngineOps.start(message, store.task(id), run.seat)
        begin["folder"] = "/task"
        dispatch(run, id, "engine.start", ["begin": .object(begin)], patience: nil)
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
        // One that is not running reads it in its next `start`, unless there is none any more.
        if runs[taskID] == nil, let start = EngineOps.wake(taskID, for: message, store, coordinator) { self.start(start) }
        guard let run = runs[taskID] else { return }
        if case .descriptor(let descriptor) = message { places.set(taskID, rules: descriptor.firewall) }
        dispatch(run, taskID, "engine.update", EngineOps.update(taskID, message, store.task(taskID)))
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        guard let run = runs[taskID] else { return }
        dispatch(run, taskID, "engine.priority", EngineOps.priority(taskID, files))
    }

    public var handles: Set<EngineAbility> { Set(area.handles ?? []) }
    public func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange { EngineOps.rename(taskID, entryID, to: path, self, store) }
    public func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange { EngineOps.leaveOut(taskID, entryIDs, self, store) }

    public func settingsChanged(_ change: SettingsChange) {
        for run in runs.values {
            run.calls.settingsChanged(change)
            run.program.call("engine.settings", EngineOps.settings(change), patience: timeout) { [context] result in
                if case .failure(let error) = result { context().logger(.error, "settings failed: \(error.localizedDescription)") }
            }
        }
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        var goes = false
        if case .cancel = reason, handles.contains(.remove), isForeground, let coordinator, let task = store.task(taskID) {
            goes = true
            if runs[taskID] == nil { _ = makeRun(taskID, folder: coordinator.folder(for: task)) }
        }
        if let run = runs.removeValue(forKey: taskID) {
            // The plugin gets until the deadline to tidy up; then the program ends either way. What it left elsewhere may take longer.
            let wait = goes ? 30 : max(0.1, deadline.timeIntervalSinceNow)
            run.seat?.end()
            run.calls.end()
            run.program.call("engine.stop", EngineOps.stop(taskID, reason, store.task(taskID)), patience: wait) { [context] result in
                if goes, case .failure(let error) = result { context().logger(.error, "onStop failed: \(error.localizedDescription)") }
                run.program.end(after: 0)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                run.program.end(after: 0)
            }
            leaves(taskID, run.program)
            places.remove(taskID)
        }
        EngineOps.stopped(taskID, reason, store, coordinator)
    }

    public func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) {
        guard store.task(taskID) != nil else { return }
        guard let run = runs[taskID] else {
            // Progress alone does not wake an ended program; the rest it reads in `start`.
            if event.kind == .progress { EngineOps.reportSubtasks(taskID, store, host) } else if event.kind != .state { start(taskID) }
            return
        }
        dispatch(run, taskID, "engine.child", EngineOps.child(taskID, event))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for id in Array(runs.keys) {
            // Its subtasks go on; the program does not.
            if host?.subtasksGoOn(id) == true { endRun(id) } else { stop(id, reason: .background, deadline: Date().addingTimeInterval(2)) }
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

    // MARK: Programs

    /// Calls the program about its task; when that fails, the task does.
    private func dispatch(_ run: Run, _ taskID: UUID, _ method: String, _ params: [String: JSHostValue], patience: TimeInterval? = 60) {
        run.program.call(method, params, patience: patience.map { _ in timeout }) { [weak self] result in
            guard let self, self.runs[taskID] === run else { return }
            guard case .failure(let error) = result else {
                // It heard what it was started for, and nothing came of it that goes on.
                if run.isWoken, method == "engine.update", self.store.task(taskID)?.isIdle == true { self.endRun(taskID) }
                return
            }
            self.context().logger(.error, "\(method) failed: \(error.localizedDescription)")
            self.endRun(taskID)
            self.host?.engine(taskID, state: .failed(error.localizedDescription))
        }
    }

    private func makeRun(_ taskID: UUID, folder: URL) -> Run {
        let context = context()
        places.set(taskID, folder, rules: store.task(taskID)?.descriptor?.firewall)
        let run = Run(ProgramCalls(context, area: area, task: taskID, places: places, owner: self))
        runs[taskID] = run
        var setup = ProgramSetup(context: context, area: area, name: "engine-\(taskID.uuidString.prefix(8))", calls: run.calls, timeout: timeout)
        setup.folder = folder
        setup.ended = { [weak self, weak run] error in
            guard let self, let run, self.runs[taskID] === run else { return }
            self.endRun(taskID)
            // Waiting for its subtasks: the next one that is done starts it again.
            if self.host?.waitsForSubtasks(taskID) == true { return }
            let why = error?.localizedDescription
            self.context().logger(.error, "the program ended: \(why ?? "by itself")")
            self.host?.engine(taskID, state: .failed(why.map { L("The plug-in's engine stopped: \($0)") } ?? L("The plug-in's engine ended before the task was finished")))
        }
        setup.previous = leaving[taskID]
        run.program = environment.start(setup)
        run.calls.program = run.program
        run.seat = desk?.seat(.task(taskID), plugin: context.plugin, area: area, files: run.calls.files) { [weak run, timeout] event, done in
            guard let run, let params = event.objectValue else { return done() }
            run.program.call("engine.page", params, patience: timeout) { result in
                if case .failure(let error) = result { context.logger(.error, "engine.page failed: \(error.localizedDescription)") }
                done()
            }
        }
        return run
    }

    private func endRun(_ taskID: UUID) {
        if let run = runs.removeValue(forKey: taskID) {
            run.end()
            leaves(taskID, run.program)
            if run.isWoken { EngineOps.sleeps(taskID, store, coordinator) }
        }
        places.remove(taskID)
    }

    private func leaves(_ taskID: UUID, _ program: any Program) {
        leaving[taskID] = program
        Task {
            await program.gone()
            if leaving[taskID] === program { leaving[taskID] = nil }
        }
    }
}

extension PluginTaskEngine: ProgramOwner {
    package func serves(_ taskID: UUID) -> Bool { runs[taskID] != nil }
    package func end(_ taskID: UUID) { endRun(taskID) }
    package func seat(_ taskID: UUID) -> ProgramSeat? { runs[taskID]?.seat }
    package var ownSeat: ProgramSeat? { nil }
    package func seat(holding kind: HandleKind, _ id: String) -> ProgramSeat? { runs.values.lazy.compactMap(\.seat).first { $0.holds(kind, id) } }
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) { places.move(taskID, move) }
}

/// What a program that is asked `engine.add` works for: no task yet, only a place at the desk.
@MainActor
private final class Asked: ProgramOwner {
    var ownSeat: ProgramSeat?
    var fail: (Error) -> Void = { _ in }
    var host: EngineHost? { nil }
    func serves(_ taskID: UUID) -> Bool { false }
    func end(_ taskID: UUID) {}
    func seat(_ taskID: UUID) -> ProgramSeat? { nil }
    func seat(holding kind: HandleKind, _ id: String) -> ProgramSeat? { ownSeat.flatMap { $0.holds(kind, id) ? $0 : nil } }
    func moveFolder(_ taskID: UUID, _ move: () -> URL?) {}
}
