import DMCore
import Foundation

/// A daemon plug-in (`type: "daemon"`, `runtime` in the manifest, plan section 5): one program for the whole plug-in, in
/// whatever environment it names (`ProgramEnvironment`). It works for all the plug-in's tasks and answers its pages.
///
/// It is started when something needs it: a task to run, a page or tab that is open, a page's request, a question from the
/// user. With none of those for `idleTimeout` it is ended. It may also end at any time, and is started again and told what the app keeps:
/// `daemon.tasks` first, then `engine.start` for each task that goes on.
@MainActor
public final class PluginDaemonEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    /// For one event of a script.
    public var timeout: TimeInterval = 60
    /// Ended after this long with no running task and no request.
    public var idleTimeout: TimeInterval = 30
    /// Wall-clock limit of one page request: long, because new tasks wait for the user.
    public var requestTimeout: TimeInterval = 900
    public var maxBodySize = 8 << 20
    /// Web pages and questions.
    public weak var desk: ProgramDesk?
    /// `tasks`, and the answers to it that came when no program was there.
    public weak var operations: OperationLogicHost? {
        didSet { operations?.idleAgain[plugin.id] = { [weak self] in self?.scheduleIdle() } }
    }

    private var plugin: InstalledPlugin
    private let area: PluginArea
    private let store: TaskStore
    /// The plugin's own folder.
    public let dataFolder: URL
    private let environment: ProgramEnvironment
    private let context: @MainActor () -> PluginScriptContext
    private var isForeground = true

    private final class Run {
        let calls: ProgramCalls
        var program: (any Program)!
        var ownSeat: ProgramSeat?
        var busy = 0
        var idle: Task<Void, Never>?
        /// What it is told, in order: a task's folder has to be there before its `engine.start`.
        var line: Task<Void, Never>?
        init(_ calls: ProgramCalls) { self.calls = calls }
    }
    private var run: Run?
    /// Tasks started on the program and not ended.
    private var active: Set<UUID> = [] {
        didSet {
            for id in oldValue.subtracting(active) {
                seats.removeValue(forKey: id)?.end()
                guard let run else { continue }
                queue(run) { run.program.letGo(id) }
            }
        }
    }
    private var seats: [UUID: ProgramSeat] = [:]
    private let places = TaskPlaces()

    public init(plugin: InstalledPlugin, ref: EngineRef, store: TaskStore, dataFolder: URL, environment: ProgramEnvironment = .script,
                context: @escaping @MainActor () -> PluginScriptContext) {
        self.plugin = plugin
        self.area = plugin.manifest.runtime ?? PluginArea(env: "js")
        self.ref = ref
        self.store = store
        self.dataFolder = dataFolder
        self.environment = environment
        self.context = context
    }

    package var host: EngineHost? { coordinator }

    /// Whether the program is running now.
    public var isRunning: Bool { run != nil }

    // MARK: The daemon's own

    /// `engine.add`, in the one program. A daemon that does not start tasks has their files fetched by the app.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        // The program, and its place at the desk, are there before the arguments are.
        let seat = (run ?? launch()).ownSeat
        defer { if let file = offer.file { seat?.takeBack(file) } }
        let value = try await EngineAdd.wait { ask("engine.add", EngineAdd.params(offer, seat), patience: EngineAdd.patience, $0) }
        var answer = try EngineAdd.answer(value, to: offer, of: plugin)
        answer?.bySubtasks = await starts() == false
        return answer
    }

    private func starts() async -> Bool {
        let answer = try? await withCheckedThrowingContinuation { continuation in
            _ = ask("engine.starts", [:], patience: timeout) { continuation.resume(with: $0) }
        }
        return answer != .bool(false)
    }

    /// A page's request. Errors in the plugin become 500 responses.
    public func request(_ request: PluginHTTPRequest) async -> PluginHTTPResponse {
        if let body = request.body, body.count > maxBodySize { return .error(413, "request body too large") }
        do {
            let value = try await withCheckedThrowingContinuation { continuation in
                _ = ask("daemon.request", ["request": request.wire], patience: requestTimeout) { continuation.resume(with: $0) }
            }
            return PluginHTTPResponse(wire: value)
        } catch {
            context().logger(.error, "request \(request.method) \(request.path) failed: \(error.localizedDescription)")
            return .error(500, error.localizedDescription)
        }
    }

    /// Something in the plug-in's browser (`daemon.browser`). What it says to it: true or false.
    public func happened(_ event: String, _ payload: JSHostValue) -> Task<JSHostValue?, Never> {
        let (answers, sink) = AsyncStream.makeStream(of: JSHostValue?.self)
        ask("daemon.browser", ["event": .object([event: payload])], patience: requestTimeout) { [weak self] result in
            if case .failure(let error) = result { self?.context().logger(.error, "event \(event) failed: \(error.localizedDescription)") }
            sink.yield(try? result.get())
            sink.finish()
        }
        return Task {
            for await answer in answers { return answer }
            return nil
        }
    }

    /// A page or a tab of the plug-in's is open: it runs as long as that.
    public func hold() -> InterfaceHold {
        pages += 1
        if run == nil { _ = launch() }
        run?.idle?.cancel()
        return InterfaceHold { [weak self] in
            self?.pages -= 1
            self?.scheduleIdle()
        }
    }
    private var pages = 0

    /// One of its tasks has another state; only a program that is running hears of it.
    public func taskChanged(_ task: JSHostValue) {
        guard run != nil else { return }
        tell("daemon.task", ["task": task])
    }

    /// The user changed the plugin's firewall.
    public func firewallChanged(_ rules: FirewallRules) {
        plugin.userFirewall = rules
        run?.program.firewallChanged(plugin)
    }

    /// Ends the program (the plugin was turned off, removed or updated). Its running tasks are started again by the next
    /// engine registered for them.
    public func shutDown() {
        for id in active { EngineOps.set(id, .queued, store) }
        active = []
        endRun()
    }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        desk?.receive(message)
        guard isForeground else { return message.done ? () : EngineOps.set(message.taskID, .needsForeground, store) }
        if message.done { woken.insert(message.taskID) } else {
            woken.remove(message.taskID)
            host?.engine(message.taskID, state: .running)
        }
        let id = message.taskID, run = run ?? launch(), first = active.insert(id).inserted
        let seat = seats[id] ?? desk?.seat(.task(id), plugin: plugin, area: area, files: run.calls.files) { [weak self] in self?.tell(page: $0, $1) }
        seats[id] = seat
        places.set(id, message.folder, rules: message.descriptor.firewall)
        seat?.folder = { [weak self] in self?.store.task(id).flatMap { self?.coordinator?.folder(for: $0) } }
        ask("engine.starts", [:], patience: timeout) { [weak self] result in
            guard let self, self.active.contains(id), !self.woken.contains(id), case .success(.bool(false)) = result else { return }
            self.active.remove(id)
            self.coordinator?.fetchWithoutProgram(id)
            self.scheduleIdle()
        }
        var begin = EngineOps.start(message, store.task(id), seat)
        queue(run) { [weak self] in
            guard let self, self.run === run, self.active.contains(id) else { return }
            if first {
                do {
                    begin.merge(try await run.program.take(id, folder: message.folder, rules: message.descriptor.firewall)) { $1 }
                    self.taken[id] = begin.filter { ["folder", "mark"].contains($0.key) }
                } catch {
                    return self.fail(id, error)
                }
            } else { begin.merge(self.taken[id] ?? [:]) { $1 } }
            guard self.run === run, self.active.contains(id) else { return }
            self.dispatch(run, id, "engine.start", ["begin": .object(begin)])
        }
    }
    /// Those that are done, and the program has them only to hear what the user did.
    private var woken: Set<UUID> = []
    /// Where the running tasks are for the program.
    private var taken: [UUID: [String: JSHostValue]] = [:]

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID), let coordinator else { return }
        start(coordinator.startMessage(for: task))
    }

    public func pause(_ taskID: UUID) { stop(taskID, reason: .pause, deadline: Date().addingTimeInterval(5)) }

    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        stop(taskID, reason: .cancel(deleteFiles: deleteFiles), deadline: Date().addingTimeInterval(5))
    }

    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        if !active.contains(taskID), let start = EngineOps.wake(taskID, for: message, store, coordinator) { self.start(start) }
        guard active.contains(taskID) else { return }
        if case .descriptor(let descriptor) = message { places.set(taskID, rules: descriptor.firewall) }
        later(taskID, "engine.update", EngineOps.update(taskID, message, store.task(taskID)))
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        guard active.contains(taskID) else { return }
        later(taskID, "engine.priority", EngineOps.priority(taskID, files))
    }

    public var handles: Set<EngineAbility> { Set(area.handles ?? []) }
    public func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange { EngineOps.rename(taskID, entryID, to: path, self, store) }
    public func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange { EngineOps.leaveOut(taskID, entryIDs, self, store) }

    public func settingsChanged(_ change: SettingsChange) {
        guard let run else { return }
        run.calls.settingsChanged(change)
        tell("engine.settings", EngineOps.settings(change))
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        if case .cancel = reason, handles.contains(.remove), isForeground {
            // Also of one that does not run: something of it is left elsewhere. The program stays until it has answered.
            let task = store.task(taskID)
            ask("engine.stop", EngineOps.stop(taskID, reason, task), patience: timeout) { [weak self] result in
                if case .failure(let error) = result { self?.context().logger(.error, "onStop failed: \(error.localizedDescription)") }
            }
        } else if active.contains(taskID), run != nil {
            tell("engine.stop", EngineOps.stop(taskID, reason, store.task(taskID)))
        }
        active.remove(taskID)
        if case .cancel = reason { places.remove(taskID) }
        EngineOps.stopped(taskID, reason, store, coordinator)
        scheduleIdle()
    }

    public func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) {
        guard store.task(taskID) != nil else { return }
        guard run != nil, active.contains(taskID) else {
            // Progress alone does not wake the program; the rest it reads in the next `start`.
            if event.kind == .progress { EngineOps.reportSubtasks(taskID, store, host) } else if event.kind != .state { start(taskID) }
            return
        }
        later(taskID, "engine.child", EngineOps.child(taskID, event))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        // Subtasks go on; the program does not.
        for id in active where host?.subtasksGoOn(id) != true { EngineOps.set(id, .needsForeground, store) }
        guard run != nil else { return }
        for id in active { tell("engine.stop", EngineOps.stop(id, .background, nil)) }
        active = []
        // Two seconds to tidy up.
        endRun(after: 2)
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && task.runsOnEngine && !active.contains(task.id)
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { active.contains(taskID) && host?.subtasksGoOn(taskID) != true }

    // MARK: Telling the program

    /// After everything it was to be told before.
    private func queue(_ run: Run, _ work: @escaping @MainActor () async -> Void) {
        let previous = run.line
        run.busy += 1
        run.idle?.cancel()
        run.line = Task { @MainActor [weak self] in
            await previous?.value
            await work()
            run.busy -= 1
            self?.scheduleIdle()
        }
    }

    /// A question; the program is not idle until it has answered.
    @discardableResult
    private func ask(_ method: String, _ params: [String: JSHostValue], patience: TimeInterval,
                     _ done: @escaping @MainActor (Result<JSHostValue, Error>) -> Void) -> @MainActor () -> Void {
        let run = self.run ?? launch()
        run.busy += 1
        run.idle?.cancel()
        var isDone = false, leave: (@MainActor () -> Void)?
        let once: @MainActor (Result<JSHostValue, Error>) -> Void = { [weak self] result in
            guard !isDone else { return }
            isDone = true
            run.busy -= 1
            done(result)
            self?.scheduleIdle()
        }
        queue(run) { if !isDone { leave = run.program.call(method, params, patience: patience, once) } }
        return {
            leave?()
            once(.failure(CancellationError()))
        }
    }

    /// Something it only hears.
    private func tell(_ method: String, _ params: [String: JSHostValue]) {
        guard let run else { return }
        queue(run) { [weak self, timeout] in
            run.program.call(method, params, patience: timeout) { result in
                if case .failure(let error) = result, !(error is CancellationError) { self?.context().logger(.error, "\(method) failed: \(error.localizedDescription)") }
            }
        }
    }

    private func tell(page event: JSHostValue, _ done: @escaping @MainActor () -> Void) {
        guard let run, let params = event.objectValue else { return done() }
        queue(run) { [weak self, timeout] in
            run.program.call("engine.page", params, patience: timeout) { result in
                if case .failure(let error) = result { self?.context().logger(.error, "engine.page failed: \(error.localizedDescription)") }
                done()
            }
        }
    }

    /// An event about one task.
    private func later(_ id: UUID, _ method: String, _ params: [String: JSHostValue]) {
        guard let run else { return }
        queue(run) { [weak self] in
            guard let self, self.run === run, self.active.contains(id) else { return }
            self.dispatch(run, id, method, params)
        }
    }

    /// When it fails, the task does.
    private func dispatch(_ run: Run, _ id: UUID, _ method: String, _ params: [String: JSHostValue]) {
        run.program.call(method, params, patience: method == "engine.start" ? nil : timeout) { [weak self] result in
            guard let self, self.run === run, self.active.contains(id) else { return }
            guard case .failure(let error) = result else {
                if method == "engine.update", self.woken.contains(id), self.store.task(id)?.state == .completed {
                    self.active.remove(id)
                    self.woken.remove(id)
                    EngineOps.sleeps(id, self.store, self.coordinator)
                    self.scheduleIdle()
                }
                return
            }
            self.context().logger(.error, "\(method) failed: \(error.localizedDescription)")
            self.fail(id, error)
        }
    }

    private func fail(_ id: UUID, _ error: Error) {
        guard active.remove(id) != nil else { return }
        host?.engine(id, state: .failed(error.localizedDescription))
        scheduleIdle()
    }

    // MARK: The program

    private func launch() -> Run {
        let context = context()
        let run = Run(ProgramCalls(context, area: area, places: places, folder: dataFolder, owner: self))
        self.run = run
        run.calls.tasks = operations?.tasks(for: plugin, allowed: area.permissions.tasks, isThere: { [weak self, weak run] in run != nil && self?.run === run })
        run.calls.browser = operations?.browser(for: plugin)
        try? FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
        var setup = ProgramSetup(context: context, area: area, name: "daemon", calls: run.calls, timeout: timeout)
        setup.isDaemon = true
        setup.folder = dataFolder
        setup.ended = { [weak self, weak run] error in
            guard let self, let run, self.run === run else { return }
            let why = error?.localizedDescription
            context.logger(why == nil ? .info : .error, "the program ended\(why.map { ": " + $0 } ?? "")")
            // Its running tasks fail, unless they wait for their subtasks.
            let left = self.active
            self.active = []
            self.endRun()
            for id in left where self.host?.waitsForSubtasks(id) != true {
                self.host?.engine(id, state: .failed(why ?? L("The plug-in's engine ended before the task was finished")))
            }
        }
        run.program = environment.start(setup)
        run.calls.program = run.program
        run.ownSeat = desk?.seat(.interface(UUID()), plugin: plugin, area: area, files: run.calls.files) { [weak self] in self?.tell(page: $0, $1) }
        let known = JSHostValue.array(store.tasks.filter { $0.engine.id == ref.id }.map { task in
            [
                "task": .string(task.id.uuidString),
                "title": .string(task.title),
                "state": .string(task.state.rawValue),
                "descriptor": task.descriptor.map { EngineOps.json($0) } ?? .null,
                "saved": task.engineState.flatMap(JSHostValue.init(json:)) ?? .null,
            ]
        })
        tell("daemon.tasks", ["tasks": known])
        // New tasks the user answered while no program was there.
        for answer in operations?.takeAnswers(plugin.id) ?? [] { tell("daemon.answer", answer.objectValue ?? [:]) }
        return run
    }

    private func scheduleIdle() {
        guard let run, run.busy == 0, active.isEmpty, pages == 0, operations?.isWaitingForUser(plugin.id) != true else { return }
        run.idle?.cancel()
        let delay = idleTimeout
        run.idle = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.run === run, run.busy == 0, self.active.isEmpty, self.pages == 0,
                  self.operations?.isWaitingForUser(self.plugin.id) != true else { return }
            self.endRun()
        }
    }

    private func endRun(after grace: TimeInterval = 0) {
        guard let run else { return }
        self.run = nil
        taken = [:]
        run.ownSeat?.end()
        run.idle?.cancel()
        run.calls.end()
        run.program.end(after: grace)
    }
}

extension PluginDaemonEngine: ProgramOwner {
    package func serves(_ taskID: UUID) -> Bool { active.contains(taskID) }
    package func end(_ taskID: UUID) {
        active.remove(taskID)
        scheduleIdle()
    }
    package func seat(_ taskID: UUID) -> ProgramSeat? { seats[taskID] }
    package var ownSeat: ProgramSeat? { run?.ownSeat }
    package func seat(holding kind: HandleKind, _ id: String) -> ProgramSeat? {
        ([run?.ownSeat] + seats.values.map { $0 }).compactMap { $0 }.first { $0.holds(kind, id) }
    }
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) {
        var place: URL?
        places.move(taskID) {
            place = move()
            return place
        }
        if let place, let run { queue(run) { run.program.moved(taskID, to: place) } }
    }
}
