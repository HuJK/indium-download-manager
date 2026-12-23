import DMCore
import DMRuntime
import Foundation

/// A daemon plugin whose runtime is the Linux environment (`runtime.env: "linux"`, plan section 13):
/// starting the daemon starts its container, ending it ends the container. It takes the same
/// messages as a QuickJS daemon (section 5 守護進程型), as JSON lines over the port it declared:
///
/// - app → daemon: `{"type":"hello","token","version":0}` first, then `tasks`, `event`
///   (`start`, `stop`, `update`, `transfer`; the payloads a QuickJS daemon gets, and `start` adds
///   `folder`: where the task's folder is in the container), `call` (`add`, `request`) and `reply`.
/// - daemon → app: `op` (`progress`, `files`, `state`, `save`, `cancelTransfer`, with the
///   arguments `indium.*` takes), `call` (`transfer`), `reply` and `log`.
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
    /// Wall-clock limit of one page request or `add`.
    public var requestTimeout: TimeInterval = 900
    /// After the connection is closed, how long until the container is killed.
    public var stopTimeout: TimeInterval = 5
    public var maxBodySize = 8 << 20

    private let plugin: InstalledPlugin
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
        var calls: [Int: (Result<JSHostValue, Error>) -> Void] = [:]
        var nextCall = 1
        var busy = 0
        var idle: Task<Void, Never>?
        /// Work in order: starting, then each message (a task's folder is mounted before its start).
        var pipeline: Task<Void, Never>?
        var mounted: [UUID: String] = [:]
        let token = (0..<4).map { _ in String(format: "%08x", UInt32.random(in: .min ... .max)) }.joined()
    }
    private var container: Container?
    /// Tasks started on the daemon and not ended, with their delegated transfers.
    private var active: [UUID: Set<UUID>] = [:]
    /// Transfers of tasks whose daemon was ended while they ran.
    private var waiting: [UUID: Set<UUID>] = [:]
    private var isForeground = true

    public init(plugin: InstalledPlugin, ref: EngineRef, store: TaskStore, environment: LinuxEnvironment,
                stateFolder: URL, logger: @escaping PluginLogger) {
        self.plugin = plugin
        self.area = plugin.manifest.runtime ?? PluginArea(env: "linux")
        self.ref = ref
        self.store = store
        self.environment = environment
        self.stateFolder = stateFolder
        self.logger = logger
    }

    package var host: EngineHost? { coordinator }

    /// Whether the container is running now.
    public var isRunning: Bool { container != nil }

    // MARK: The daemon's own messages

    /// `add`: one line of the new-task window. Every file it answers goes to this daemon.
    public func add(_ request: TaskRequest, options: [String: JSONValue] = [:]) async throws -> PluginResolution? {
        let input = (request.rawURL ?? request.url).absoluteString
        let value = try await call("add", ["input": .string(input), "options": EngineOps.json(options)], timeout: requestTimeout)
        guard var resolution = try PluginOperations.resolution(from: Self.normalizedAdd(value, input: input),
                                                               plugin: plugin, base: request) else { return nil }
        resolution.engines = resolution.resource.files.map { _ in ref.id }
        return resolution
    }

    /// What `__indium_add` makes of a QuickJS daemon's answer: `files` (or `tasks`, or a bare list),
    /// each a name or an object; a file without a request gets the input, a request may be a link,
    /// `path` defaults to "".
    static func normalizedAdd(_ value: JSHostValue, input: String) -> JSHostValue {
        if value.isNull { return .null }
        let list = value.arrayValue ?? value["files"]?.arrayValue ?? value["tasks"]?.arrayValue ?? []
        let tasks: [JSHostValue] = list.map { item in
            let file = item.objectValue ?? ["name": item]
            let request = file["request"] ?? file["url"] ?? .string(input)
            return .object([
                "name": .string(file["name"]?.stringValue ?? ""),
                "path": .string(file["path"]?.stringValue ?? ""),
                "size": file["size"]?.doubleValue.map { .number($0) } ?? .null,
                "request": request.stringValue.map { ["url": .string($0)] } ?? request,
                "engine": file["engine"] ?? .null,
                "options": file["options"] ?? .null,
            ])
        }
        var result: [String: JSHostValue] = ["name": value.arrayValue == nil ? (value["name"] ?? .null) : .null,
                                             "tasks": .array(tasks)]
        for key in ["needs", "account", "message"] { if let field = value[key] { result[key] = field } }
        return .object(result)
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

    /// Ends the container (the plugin was turned off, removed or updated). Its running tasks are
    /// started again by the next engine registered for them.
    public func shutDown() {
        for id in Array(active.keys) { setEntries(id, .queued) }
        active = [:]
        closeContainer()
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
        let id = message.taskID
        let values: [String: JSHostValue] = [
            "task": .string(id.uuidString),
            "descriptor": EngineOps.json(message.descriptor),
            "saved": message.savedState.map { EngineOps.json($0) } ?? .null,
            "transfers": EngineOps.json(message.transfers),
            "options": EngineOps.json(message.pendingOptions),
            "files": EngineOps.files(of: store.task(id)),
            "folder": .string("/indium/tasks/\(id.uuidString)"),
        ]
        let payload = JSHostValue.object(values.merging(EngineOps.naming(of: store.task(id))) { $1 })
        let folder = message.folder
        let container = self.container ?? launch()
        enqueue(container) { [weak self] in
            guard let self, container.failed == nil, self.active[id] != nil else { return }
            if container.mounted[id] == nil {
                let guest = "\(container.root)/indium/tasks/\(id.uuidString)"
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try await self.environment.backend.run { [backend = self.environment.backend] in
                        backend.unmount(guest)
                        try backend.mount(folder, at: guest)
                    }
                    container.mounted[id] = guest
                } catch {
                    self.fail(id, "掛載任務資料夾失敗：\(error.localizedDescription)")
                    return
                }
            }
            container.channel?.send(["type": "event", "event": "start", "payload": payload])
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
        guard active[taskID] != nil else { return }
        var payload: [String: JSHostValue] = ["task": .string(taskID.uuidString)]
        switch message {
        case .options(let values): payload["options"] = EngineOps.json(values)
        case .descriptor(let descriptor): payload["descriptor"] = EngineOps.json(descriptor)
        }
        event("update", .object(payload))
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let name: String
        switch reason {
        case .pause: name = "pause"
        case .background: name = "background"
        case .cancel: name = "cancel"
        }
        if active.removeValue(forKey: taskID) != nil, container != nil {
            event("stop", ["task": .string(taskID.uuidString), "reason": .string(name)])
            unmount(taskID)
        }
        for id in waiting.removeValue(forKey: taskID) ?? [] { host?.engine(taskID, cancelTransfer: id) }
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

    public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {
        guard store.task(taskID) != nil else { return }
        let running = container != nil && active[taskID] != nil
        var payload: [String: JSHostValue] = ["task": .string(taskID.uuidString)]
        switch event {
        case .progress(let id, let received, let expected):
            // Progress alone does not start the container.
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
        // A task whose container was ended hears how its transfers went in its next `start`.
        guard running else { return start(taskID) }
        self.event("transfer", .object(payload))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for (id, transfers) in active {
            if transfers.isEmpty {
                setEntries(id, .needsForeground)
            } else {
                // Only waiting for transfers: they go on, the container does not.
                waiting[id, default: []].formUnion(transfers)
            }
        }
        guard container != nil else { return }
        for id in active.keys { event("stop", ["task": .string(id.uuidString), "reason": "background"]) }
        active = [:]
        closeContainer()
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && active[task.id] == nil
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { active[taskID] != nil && active[taskID]?.isEmpty == true }

    // MARK: Container

    /// Runs `work` after everything queued before it on this container.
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

    private func call(_ method: String, _ params: JSHostValue, timeout: TimeInterval) async throws -> JSHostValue {
        let container = self.container ?? launch()
        container.busy += 1
        container.idle?.cancel()
        defer {
            container.busy -= 1
            scheduleIdle()
        }
        let id = container.nextCall
        container.nextCall += 1
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let finish: (Result<JSHostValue, Error>) -> Void = { result in
                guard !resumed else { return }
                resumed = true
                container.calls[id] = nil
                continuation.resume(with: result)
            }
            container.calls[id] = finish
            enqueue(container) {
                if let failed = container.failed { return finish(.failure(failed)) }
                container.channel?.send(["type": "call", "id": .number(Double(id)), "method": .string(method), "params": params])
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                finish(.failure(UserFacingError("Linux 插件沒有在時間內回應 \(method)")))
            }
        }
    }

    private var networkFlags: LinuxBackend.NetworkFlags {
        var flags: LinuxBackend.NetworkFlags = []
        let permissions = area.permissions
        if permissions.network.contains(where: { $0.raw == "*" }) { flags.insert(.anyHost) }
        // Without `sockets`, a plugin allowed every host may use TCP and UDP.
        let sockets = permissions.sockets.isEmpty && flags.contains(.anyHost) ? ["tcp", "udp"] : permissions.sockets
        if sockets.contains("tcp") { flags.insert(.tcp) }
        if sockets.contains("udp") { flags.insert(.udp) }
        if sockets.contains("listen") { flags.insert(.listen) }
        return flags
    }

    private func launch() -> Container {
        let container = Container()
        self.container = container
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
                container.channel?.send(["type": "hello", "token": .string(container.token), "version": 0])
                container.channel?.send(["type": "tasks", "tasks": tasks])
            } catch {
                container.failed = error
                self.logger(.error, "Linux daemon failed to start: \(error.localizedDescription)")
                for id in Array(self.active.keys) { self.fail(id, error.localizedDescription) }
                if self.container === container { self.closeContainer() }
            }
        }
        return container
    }

    /// Builds the root, starts the init and connects.
    private func boot(_ container: Container) async throws {
        guard LinuxBackend.isAvailable else { throw UserFacingError("這個平台沒有 Linux 環境") }
        guard let initPath = area.`init`, let port = area.port, let image = area.image else {
            throw UserFacingError("Linux 插件要宣告 image、init 和 port")
        }
        let backend = environment.backend
        await environment.waitUntilClosed(key: key)
        guard self.container === container else { throw UserFacingError("Linux 插件結束了") }
        guard let number = backend.allocate() else { throw UserFacingError("同時執行的 Linux 插件太多了") }
        container.number = number
        backend.onExit(number) { status in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.exited(container, status) } }
        }
        let overlay = area.overlay.map { plugin.directory.appendingPathComponent($0) }
        let root = try await withTimeout(prepareTimeout, "準備 Linux 環境逾時") { [environment, key, stateFolder] in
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
            throw UserFacingError("Linux 插件結束了")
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
                  let taskID = args["task"]?.stringValue.flatMap(UUID.init(uuidString:)), active[taskID] != nil else { return }
            do {
                let report = try EngineReport(name, args)
                report.apply(taskID, self)
            } catch {
                logger(.error, "bad report \(name): \(error.localizedDescription)")
            }
        case "call":
            guard let id = value["id"] else { return }
            let reply: JSHostValue
            switch value["method"]?.stringValue {
            case "transfer":
                reply = transfer(value["params"] ?? .null)
            default:
                reply = ["error": "unknown method"]
            }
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

    private func transfer(_ params: JSHostValue) -> JSHostValue {
        guard area.permissions.transfers else { return ["error": "this plugin did not declare transfers"] }
        guard let taskID = params["task"]?.stringValue.flatMap(UUID.init(uuidString:)), active[taskID] != nil, let host else {
            return ["error": "no transfer service for this task"]
        }
        do {
            let id = try host.engine(taskID, transfer: try EngineReport.transferOrder(params))
            transferStarted(taskID, id)
            return ["result": .string(id.uuidString)]
        } catch {
            return ["error": .string(error.localizedDescription)]
        }
    }

    // MARK: Ending

    private func exited(_ container: Container, _ status: Int32) {
        container.exited = true
        let code = (status >> 8) & 0xff, signal = status & 0x7f
        let how = signal != 0 ? "信號 \(signal)" : "狀態 \(code)"
        // Closed by the app (idle, turned off): a signal is how it ends.
        let expected = self.container !== container
        logger(!expected && (signal != 0 || code != 0) ? .error : .info, "the Linux daemon ended (\(how))")
        guard self.container === container else { return }
        // Ended by itself: its running tasks fail, unless they only wait for transfers.
        for (id, transfers) in active {
            if transfers.isEmpty {
                fail(id, "Linux 插件結束了（\(how)）")
            } else {
                waiting[id, default: []].formUnion(transfers)
            }
        }
        active = [:]
        closeContainer()
    }

    private func closeContainer() {
        guard let container else { return }
        self.container = nil
        container.idle?.cancel()
        container.channel?.close()
        container.channel = nil
        let error = container.failed ?? UserFacingError("Linux 插件結束了")
        for finish in Array(container.calls.values) { finish(.failure(error)) }
        for (id, transfers) in active where !transfers.isEmpty { waiting[id, default: []].formUnion(transfers) }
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
        guard let container, let guest = container.mounted.removeValue(forKey: taskID) else { return }
        let backend = environment.backend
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
        guard active.removeValue(forKey: taskID) != nil else { return }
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
        guard active.removeValue(forKey: taskID) != nil else { return }
        unmount(taskID)
        scheduleIdle()
    }
    package func transferStarted(_ taskID: UUID, _ id: UUID) { active[taskID]?.insert(id) }
    package func transferCancelled(_ taskID: UUID, _ id: UUID) { active[taskID]?.remove(id) }
    /// The container goes on in the same folder (it holds it open), under the same path.
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) {
        guard let folder = move(), let container, let guest = container.mounted[taskID] else { return }
        let backend = environment.backend
        enqueue(container) { _ = try? await backend.run { try backend.moved(folder, at: guest) } }
    }
}
