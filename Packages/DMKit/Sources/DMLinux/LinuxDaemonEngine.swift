import DMCore
import DMRuntime
import Foundation

/// A daemon plugin whose runtime is the Linux environment (`runtime.env: "linux"`, plan section 13):
/// starting the daemon starts its container, ending it ends the container. It takes the same
/// messages as a QuickJS daemon (section 5 daemon plugins), as JSON lines over the port it declared:
///
/// - app -> daemon: `{"type":"hello","token","version":0,"languages","language","texts"}` first (what the user reads, the
///   plugin's own language the app shows or null, and the `texts` of its `locales` file), then `tasks`, `event`
///   (`start`, `stop`, `update`, `child`, `priority`; the payloads a QuickJS daemon gets, and `start` adds
///   `folder`: where the task's folder is in the container, and `mark`: a number to put on the task's
///   sockets with SO_MARK, so that the app holds them to the task's `firewall`), `call` and `reply`. The calls: `add` {request,
///   options}, before there is a task, what `indium.engine.onAdd` gets and answers; `request`, a page's.
/// - daemon -> app: `op` (`progress`, `files`, `state`, `save`, with the arguments `indium.*`
///   takes), `call` (`create`: a subtask, `child`: one of them, with an `action`; `web`, `handle` and `prompt`, with what a
///   wasm module sends and the `task`, or without one for the daemon itself), `reply` and `log`.
/// - A web page's events come as the event `page`, with what `indium.engine.onPage` gets.
///
/// The container sees `/indium/data` (the plugin's own folder) and, while a task runs,
/// `/indium/tasks/<task id>` (its folder). The token is in `INDIUM_TOKEN`; the daemon should
/// answer nothing before a hello with it, since other apps on the device can reach the port too.
@MainActor
public final class LinuxDaemonEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    /// How long the daemon has to accept the connection after it starts.
    public var timeout: TimeInterval = 60
    /// Downloading the image and building the root, the first time.
    public var prepareTimeout: TimeInterval = 900
    /// Ended after this long with no running task and no request.
    public var idleTimeout: TimeInterval = 30
    /// Wall-clock limit of one page request.
    public var requestTimeout: TimeInterval = 900
    /// After the connection is closed, how long until the container is killed.
    public var stopTimeout: TimeInterval = 5
    public var maxBodySize = 8 << 20

    private var plugin: InstalledPlugin
    private let area: PluginArea
    private let store: TaskStore
    private let environment: LinuxEnvironment
    private let logger: PluginLogger
    /// The plugin's state folder: `data/` (its own folder) and the root's stamp.
    public let stateFolder: URL
    public var dataFolder: URL { stateFolder.appendingPathComponent("data") }
    private var key: String { stateFolder.lastPathComponent }

    private final class Container {
        var number: Int32 = 0
        var root = ""
        var channel: LinuxChannel?
        var exited = false
        var failed: Error?
        var calls: [Int: @MainActor (Result<JSHostValue, Error>) -> Void] = [:]
        var nextCall = 1
        var busy = 0
        var idle: Task<Void, Never>?
        /// Work in order: starting, then each message (a task's folder is mounted before its start).
        var pipeline: Task<Void, Never>?
        var mounted: [UUID: String] = [:]
        /// SO_MARK numbers of the running tasks' sockets (`LinuxBackend.mark`).
        var marks: [UUID: UInt32] = [:]
        let token = (0..<4).map { _ in String(format: "%08x", UInt32.random(in: .min ... .max)) }.joined()
    }
    private var container: Container?
    /// Tasks started on the daemon and not ended.
    private var active: Set<UUID> = [] {
        didSet {
            for id in oldValue.subtracting(active) { seats.removeValue(forKey: id)?.end() }
        }
    }
    private var isForeground = true
    private var seats: [UUID: ProgramSeat] = [:]
    /// The daemon's own place, for what is about no task (an `add` that asks the user).
    private var ownSeat: ProgramSeat?
    /// Web pages and questions (`web`, `prompt`).
    public weak var desk: ProgramDesk?

    private let settings: @MainActor () -> [String: JSONValue]

    public init(plugin: InstalledPlugin, ref: EngineRef, store: TaskStore, environment: LinuxEnvironment,
                stateFolder: URL, settings: @escaping @MainActor () -> [String: JSONValue] = { [:] }, logger: @escaping PluginLogger) {
        self.settings = settings
        self.plugin = plugin
        self.area = plugin.manifest.runtime ?? PluginArea(env: "linux")
        self.ref = ref
        self.store = store
        self.environment = environment
        self.stateFolder = stateFolder
        self.logger = logger
    }

    package var host: EngineHost? { coordinator }

    static func hello(to plugin: InstalledPlugin, token: String) -> JSHostValue {
        ["type": "hello", "token": .string(token), "version": 0,
         "languages": .array(plugin.languages.map { .string($0) }),
         "language": plugin.manifest.textLanguage.map { .string($0) } ?? .null,
         "texts": .object(plugin.manifest.programTexts.mapValues { .string($0) })]
    }

    /// Whether the container is running now.
    public var isRunning: Bool { container != nil }

    // MARK: The daemon's own messages

    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        // The container, and its place at the desk, are there before the arguments are.
        _ = container ?? launch()
        let seat = ownSeat
        defer { if let file = offer.file { seat?.takeBack(file) } }
        let value = try await EngineAdd.wait { ask("add", .object(EngineAdd.params(offer, seat)), timeout: EngineAdd.patience, done: $0) }
        return try EngineAdd.answer(value, to: offer, of: plugin)
    }

    /// `request`: a page's request (every path when the plugin's `ui.serve` is "runtime").
    public func request(_ request: PluginHTTPRequest) async -> PluginHTTPResponse {
        if let body = request.body, body.count > maxBodySize { return .error(413, "request body too large") }
        do {
            let value = try await call("request", OperationLogicHost.requestValue(request), timeout: requestTimeout)
            return try OperationLogicHost.response(from: value)
        } catch {
            logger(.error, "request \(request.method) \(request.path) failed: \(error.localizedDescription)")
            return .error(500, error.localizedDescription)
        }
    }

    /// The user changed the plugin's firewall: its container is held to the new rules at once.
    public func firewallChanged(_ rules: FirewallRules) {
        plugin.userFirewall = rules
        guard let container, container.number > 0 else { return }
        environment.backend.setPolicy(plugin.firewall, for: container.number)
    }

    /// Ends the container (the plugin was turned off, removed or updated). Its running tasks are
    /// started again by the next engine registered for them.
    public func shutDown() {
        for id in active { setEntries(id, .queued) }
        active = []
        closeContainer()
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
        let id = message.taskID
        let seat = seats[id] ?? desk?.seat(.task(id), plugin: plugin, area: area, tell: tell)
        seats[id] = seat
        seat?.folder = { [weak self] in self?.store.task(id).flatMap { self?.coordinator?.folder(for: $0) } }
        var values = EngineOps.start(message, store.task(id), seat)
        values["folder"] = .string("/indium/tasks/\(id.uuidString)")
        let started = values, folder = message.folder, rules = message.descriptor.firewall
        let container = self.container ?? launch()
        enqueue(container) { [weak self] in
            guard let self, container.failed == nil, self.active.contains(id) else { return }
            if container.mounted[id] == nil {
                let guest = "\(container.root)/indium/tasks/\(id.uuidString)"
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try await self.environment.backend.run { [backend = self.environment.backend] in
                        backend.unmount(guest)
                        try backend.mount(folder, at: guest)
                    }
                    container.mounted[id] = guest
                    container.marks[id] = self.environment.backend.mark(rules, for: container.number)
                } catch {
                    self.fail(id, L("Couldn't mount the task's folder: \(error.localizedDescription)"))
                    return
                }
            }
            guard let mark = container.marks[id] else {
                self.fail(id, L("This plug-in is running too many tasks at once"))
                return
            }
            // The program marks the task's sockets with it (SO_MARK): the app holds those to the task's rules.
            var values = started
            values["mark"] = .number(Double(mark))
            container.channel?.send(["type": "event", "event": "start", "payload": .object(values)])
        }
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
        case .options(let values): payload["options"] = EngineOps.json(values)
        case .descriptor(let descriptor): payload["descriptor"] = EngineOps.json(descriptor)
        }
        event("update", .object(payload))
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        guard active.contains(taskID) else { return }
        event("priority", ["task": .string(taskID.uuidString), "files": EngineOps.json(WantedFile.json(files))])
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let name: String
        switch reason {
        case .pause: name = "pause"
        case .background: name = "background"
        case .cancel: name = "cancel"
        }
        if active.remove(taskID) != nil, container != nil {
            event("stop", ["task": .string(taskID.uuidString), "reason": .string(name)])
            unmount(taskID)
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
        scheduleIdle()
    }

    public func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) {
        guard store.task(taskID) != nil else { return }
        guard container != nil, active.contains(taskID) else {
            // Progress alone does not start the container; the rest it reads in the next `start`.
            if event.kind == .progress { EngineOps.reportSubtasks(taskID, store, host) } else if event.kind != .state { start(taskID) }
            return
        }
        self.event("child", .object(EngineOps.child(event).merging(["task": .string(taskID.uuidString)]) { $1 }))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        // Subtasks go on; the container does not.
        for id in active where host?.subtasksGoOn(id) != true { setEntries(id, .needsForeground) }
        guard container != nil else { return }
        for id in active { event("stop", ["task": .string(id.uuidString), "reason": "background"]) }
        active = []
        closeContainer()
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && task.runsOnEngine && !active.contains(task.id)
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { active.contains(taskID) && host?.subtasksGoOn(taskID) != true }

    // MARK: Container

    /// Runs `work` after everything queued before it on this container.
    /// `{"type": "settings", settings, changed}`: also the first thing after hello, with nothing changed.
    public func settingsChanged(_ change: SettingsChange) {
        guard let container else { return }
        enqueue(container) {
            container.channel?.send(["type": "settings", "settings": EngineOps.json(change.settings),
                                     "changed": .array(change.changed.map { .string($0) })])
        }
    }

    private func enqueue(_ container: Container, _ work: @escaping @MainActor () async -> Void) {
        let previous = container.pipeline
        container.busy += 1
        container.idle?.cancel()
        container.pipeline = Task { @MainActor [weak self] in
            await previous?.value
            await work()
            container.busy -= 1
            self?.scheduleIdle()
        }
    }

    private func event(_ name: String, _ payload: JSHostValue) {
        let container = self.container ?? launch()
        enqueue(container) { container.channel?.send(["type": "event", "event": .string(name), "payload": payload]) }
    }

    /// A page's event, for a task or for the daemon. It does not say when it is through with it: a code lasts a while.
    private func tell(_ event: JSHostValue, _ done: @escaping @MainActor () -> Void) {
        guard container != nil else { return done() }
        self.event("page", event)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: ProgramSeat.codeLifetime)
            done()
        }
    }

    private func call(_ method: String, _ params: JSHostValue, timeout: TimeInterval) async throws -> JSHostValue {
        try await withCheckedThrowingContinuation { continuation in ask(method, params, timeout: timeout) { continuation.resume(with: $0) } }
    }

    /// What it gives back ends the wait for the answer.
    @discardableResult
    private func ask(_ method: String, _ params: JSHostValue, timeout: TimeInterval, done: @escaping @MainActor (Result<JSHostValue, Error>) -> Void) -> @MainActor () -> Void {
        let container = self.container ?? launch()
        container.busy += 1
        container.idle?.cancel()
        let id = container.nextCall
        container.nextCall += 1
        var isDone = false, limit: Task<Void, Never>?
        let finish: @MainActor (Result<JSHostValue, Error>) -> Void = { [weak self] result in
            guard !isDone else { return }
            isDone = true
            limit?.cancel()
            container.calls[id] = nil
            container.busy -= 1
            done(result)
            self?.scheduleIdle()
        }
        container.calls[id] = finish
        enqueue(container) {
            if let failed = container.failed { return finish(.failure(failed)) }
            guard !isDone else { return }
            container.channel?.send(["type": "call", "id": .number(Double(id)), "method": .string(method), "params": params])
        }
        limit = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
            finish(.failure(UserFacingError(L("The Linux plug-in didn't answer \(method) in time"))))
        }
        return { finish(.failure(CancellationError())) }
    }

    private var networkFlags: LinuxBackend.NetworkFlags {
        var flags: LinuxBackend.NetworkFlags = []
        // Where to, and who may connect to it, is the firewall's to say (the container's scope): the user may
        // change that while it runs. Here only the kinds of socket, for a plugin that declares some.
        flags = [.anyHost, .tcp, .udp, .listen]
        let kinds = area.permissions.sockets.filter { $0 != "listen" }
        if !kinds.isEmpty, plugin.userFirewall.isEmpty {
            if !kinds.contains("tcp") { flags.remove(.tcp) }
            if !kinds.contains("udp") { flags.remove(.udp) }
        }
        return flags
    }

    private func launch() -> Container {
        let container = Container()
        self.container = container
        ownSeat?.end()
        ownSeat = desk?.seat(.interface(UUID()), plugin: plugin, area: area, tell: tell)
        let tasks = JSHostValue.array(store.tasks.filter { $0.engine.id == ref.id }.map { task in
            [
                "task": .string(task.id.uuidString),
                "title": .string(task.title),
                "state": .string(task.state.rawValue),
                "descriptor": task.descriptor.map { EngineOps.json($0) } ?? .null,
                "saved": task.engineState.map { EngineOps.json($0) } ?? .null,
            ]
        })
        enqueue(container) { [weak self] in
            guard let self else { return }
            do {
                try await self.boot(container)
                container.channel?.send(Self.hello(to: self.plugin, token: container.token))
                container.channel?.send(["type": "settings", "settings": EngineOps.json(self.settings()), "changed": .array([])])
                container.channel?.send(["type": "tasks", "tasks": tasks])
            } catch {
                container.failed = error
                self.logger(.error, "Linux daemon failed to start: \(error.localizedDescription)")
                for id in self.active { self.fail(id, error.localizedDescription) }
                if self.container === container { self.closeContainer() }
            }
        }
        return container
    }

    /// Builds the root, starts the init and connects.
    private func boot(_ container: Container) async throws {
        guard LinuxBackend.isAvailable else { throw UserFacingError(L("This platform has no Linux environment")) }
        guard let initPath = area.`init`, let port = area.port, let image = area.image else {
            throw UserFacingError(L("A Linux plug-in must declare image, init and port"))
        }
        let backend = environment.backend
        await environment.waitUntilClosed(key: key)
        guard self.container === container else { throw UserFacingError(L("The Linux plug-in ended")) }
        guard let number = backend.allocate() else { throw UserFacingError(L("Too many Linux plug-ins are running at once")) }
        container.number = number
        backend.setPolicy(plugin.firewall, for: number)
        backend.onExit(number) { status in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.exited(container, status) } }
        }
        let overlay = area.overlay.map { plugin.directory.appendingPathComponent($0) }
        let root = try await withTimeout(prepareTimeout, L("Preparing the Linux environment took too long")) { [environment, key, stateFolder] in
            try await environment.prepareRoot(key: key, image: image, overlay: overlay,
                                              stamp: stateFolder.appendingPathComponent("linux-root.json"))
        }
        container.root = root
        let data = dataFolder
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        // Output goes to the plugin's log, line by line.
        let pipe = Pipe()
        let logger = self.logger
        let reader = pipe.fileHandleForReading
        Thread.detachNewThread {
            var pending = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...newline)
                    logger(.info, line)
                }
            }
            if !pending.isEmpty { logger(.info, String(decoding: pending, as: UTF8.self)) }
        }
        let writer = pipe.fileHandleForWriting
        let env = [
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root", "LANG=C.UTF-8",
            "INDIUM_PROTOCOL=0", "INDIUM_PORT=\(port)", "INDIUM_TOKEN=\(container.token)",
            "INDIUM_DATA=/indium/data", "INDIUM_TASKS=/indium/tasks",
        ]
        let argv = [initPath] + (area.args ?? [])
        let flags = networkFlags
        try await backend.run {
            backend.unmount("\(root)/indium/data")
            try backend.mount(data, at: "\(root)/indium/data")
            let pid = try backend.start(number, network: flags, root: root, argv: argv, env: env, output: writer.fileDescriptor)
            logger(.info, "started \(initPath) (pid \(pid))")
        }
        // The container holds its own copy of the write end.
        try? writer.close()
        let channel = try await LinuxChannel.connect(port: port, timeout: timeout) { [weak container] in
            container.map { !$0.exited } ?? false
        }
        guard self.container === container, !container.exited else {
            channel.close()
            throw UserFacingError(L("The Linux plug-in ended"))
        }
        container.channel = channel
        channel.receive(message: { [weak self, weak container] value in
            guard let self, let container, self.container === container else { return }
            self.received(value, from: container)
        }, ended: { [weak self, weak container] in
            guard let self, let container, self.container === container else { return }
            self.logger(.error, "the Linux daemon closed its connection")
            self.closeContainer()
        })
    }

    private func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ message: String,
                                          _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                throw UserFacingError(message)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    // MARK: Messages from the daemon

    private func received(_ value: JSHostValue, from container: Container) {
        switch value["type"]?.stringValue {
        case "op":
            guard let name = value["op"]?.stringValue, let args = value["args"],
                  let taskID = args["task"]?.stringValue.flatMap(UUID.init(uuidString:)), active.contains(taskID) else { return }
            do {
                let report = try EngineReport(name, args)
                report.apply(taskID, self)
            } catch {
                logger(.error, "bad report \(name): \(error.localizedDescription)")
            }
        case "call":
            guard let id = value["id"] else { return }
            let reply: JSHostValue
            let method = value["method"]?.stringValue ?? ""
            if ProgramSeat.names.contains(method) { return ask(method, value["params"] ?? .null, id, container) }
            reply = SubtaskCall.names.contains(method) ? subtask(method, value["params"] ?? .null) : ["error": "unknown method"]
            var message: [String: JSHostValue] = ["type": "reply", "id": id]
            for (k, v) in reply.objectValue ?? [:] { message[k] = v }
            container.channel?.send(.object(message))
        case "reply":
            guard let id = value["id"]?.intValue, let finish = container.calls[id] else { return }
            if let error = value["error"]?.stringValue {
                finish(.failure(UserFacingError(error)))
            } else {
                finish(.success(value["result"] ?? .null))
            }
        case "log":
            let level = PluginLogLevel(rawValue: value["level"]?.stringValue ?? "info") ?? .info
            logger(level, value["message"]?.stringValue ?? "")
        default:
            break
        }
    }

    /// `web`, `handle` and `prompt`: the reply may be a while.
    private func ask(_ method: String, _ params: JSHostValue, _ id: JSHostValue, _ container: Container) {
        func reply(_ result: Result<JSHostValue, Error>) {
            var message: [String: JSHostValue] = ["type": "reply", "id": id]
            switch result {
            case .success(let value): message["result"] = value
            case .failure(let error): message["error"] = .string((error as? JSHostError)?.message ?? error.localizedDescription)
            }
            container.channel?.send(.object(message))
        }
        let task = params["task"]?.stringValue
        guard let seat = task == nil ? ownSeat : task.flatMap(UUID.init(uuidString:)).flatMap({ seats[$0] }) else {
            return reply(.failure(UserFacingError("the task is not running here")))
        }
        seat.run({ try await $0.call(method, params) }, reply)
    }

    private func subtask(_ method: String, _ params: JSHostValue) -> JSHostValue {
        guard let taskID = params["task"]?.stringValue.flatMap(UUID.init(uuidString:)), active.contains(taskID) else {
            return ["error": "the task is not running here"]
        }
        do { return ["result": try SubtaskCall(method, params).apply(taskID, self)] } catch { return ["error": .string(error.localizedDescription)] }
    }

    // MARK: Ending

    private func exited(_ container: Container, _ status: Int32) {
        container.exited = true
        let code = (status >> 8) & 0xff, signal = status & 0x7f
        let how = signal != 0 ? L("signal \(signal)") : L("status \(code)")
        // Closed by the app (idle, turned off): a signal is how it ends.
        let expected = self.container !== container
        logger(!expected && (signal != 0 || code != 0) ? .error : .info, "the Linux daemon ended (\(how))")
        guard self.container === container else { return }
        // Ended by itself: its running tasks fail, unless they wait for their subtasks.
        for id in active where host?.waitsForSubtasks(id) != true { fail(id, L("The Linux plug-in ended (\(how))")) }
        active = []
        closeContainer()
    }

    private func closeContainer() {
        guard let container else { return }
        self.container = nil
        ownSeat?.end()
        ownSeat = nil
        container.idle?.cancel()
        container.channel?.close()
        container.channel = nil
        let error = container.failed ?? UserFacingError(L("The Linux plug-in ended"))
        for finish in Array(container.calls.values) { finish(.failure(error)) }
        let backend = environment.backend, number = container.number, wait = stopTimeout
        let mounts = Array(container.mounted.values) + (container.root.isEmpty ? [] : ["\(container.root)/indium/data"])
        guard number != 0 else { return }
        // The connection is closed; then SIGTERM, and SIGKILL after the deadline.
        environment.close(key: key) {
            backend.signal(number, 15)
            let deadline = Date().addingTimeInterval(wait)
            while backend.count(number) > 0, Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            while backend.count(number) > 0 {
                backend.signal(number, 9)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            _ = try? await backend.run { for guest in mounts { backend.unmount(guest) } }
            backend.release(number)
        }
    }

    private func unmount(_ taskID: UUID) {
        guard let container else { return }
        let backend = environment.backend
        if let mark = container.marks.removeValue(forKey: taskID) { backend.forget(mark: mark) }
        guard let guest = container.mounted.removeValue(forKey: taskID) else { return }
        enqueue(container) { _ = try? await backend.run { backend.unmount(guest) } }
    }

    private func scheduleIdle() {
        guard let container, container.busy == 0, active.isEmpty else { return }
        container.idle?.cancel()
        let delay = idleTimeout
        container.idle = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.container === container, container.busy == 0, self.active.isEmpty else { return }
            self.closeContainer()
        }
    }

    private func fail(_ taskID: UUID, _ message: String) {
        guard active.remove(taskID) != nil else { return }
        unmount(taskID)
        host?.engine(taskID, state: .failed(message))
        scheduleIdle()
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }
}

extension LinuxDaemonEngine: EngineReportOwner {
    package func end(_ taskID: UUID) {
        guard active.remove(taskID) != nil else { return }
        unmount(taskID)
        scheduleIdle()
    }
    package func seat(_ taskID: UUID) -> ProgramSeat? { seats[taskID] }
    /// The container goes on in the same folder (it holds it open), under the same path.
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) {
        guard let folder = move(), let container, let guest = container.mounted[taskID] else { return }
        let backend = environment.backend
        enqueue(container) { _ = try? await backend.run { try backend.moved(folder, at: guest) } }
    }
}
