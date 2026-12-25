import DMCore
import DMRuntime
import Foundation

extension ProgramEnvironment {
    /// "linux": a container in the Linux environment.
    public static func linux(_ environment: LinuxEnvironment) -> ProgramEnvironment { ProgramEnvironment { LinuxProgram($0, environment) } }
}

/// A daemon that is a container (`runtime.env: "linux"`, plan section 13): starting it starts the container, ending it ends
/// the container. The functions of the interface (Wasm/wit/indium.wit) go as JSON lines over a connection to the vsock port it
/// declared, which nobody but the app can open, both ways alike:
///
/// - `{"type": "hello", "version": 0}` from the app, first of all.
/// - `{"type": "call", "id", "method": "engine.start", "params": {...}}`: a function by its name, its arguments by theirs.
/// - `{"type": "reply", "id", "result"}`, or with `"error": {"name", "message"}`. The daemon has to answer `engine.add` and
///   `daemon.request`; of the others only an error is news. A call of its own without an `id` gets no reply.
///
/// The container sees `/indium/data` (the plugin's own folder) and, while a task runs, `/indium/tasks/<task id>` (its folder).
/// `engine.start` says where, and has `mark`: the number to put on the task's sockets (SO_MARK), so that the app holds them
/// to the task's rules.
@MainActor
package final class LinuxProgram: Program {
    /// How long the daemon has to accept the connection after it starts.
    package static var timeout: TimeInterval = 60
    /// Downloading the image and building the root, the first time.
    package static var prepareTimeout: TimeInterval = 900
    /// After the connection is closed, how long until the container is killed.
    package static var stopTimeout: TimeInterval = 5

    /// How long what a page found is there for one that does not say when it is done with it.
    private static let codeLifetime: UInt64 = 10_000_000_000

    private let setup: ProgramSetup
    private let environment: LinuxEnvironment
    private var plugin: InstalledPlugin
    private var logger: PluginLogger { setup.context.logger }
    private var label: RunLabel { RunLabel(setup.area.devices?.contains(PluginArea.video) == true ? "linux.video" : "linux", plugin: plugin.id) }
    /// What the plugin's folders are called.
    private let key: String

    private var number: Int32 = 0
    private var root = ""
    private var channel: LinuxChannel?
    private var hasExited = false
    private var isOver = false
    private var failure: Error?
    private let answers = ProgramAnswers()
    /// What the program waits for.
    private var asked: [UUID: Task<Void, Never>] = [:]
    /// Until it has the connection.
    private var boot: Task<Void, Never>?
    private var early: [JSHostValue] = []
    /// Changes of the settings that are not in `/indium/settings` yet: what the program is told waits for them.
    private var writing = 0
    /// What is there.
    private var settings: [String: Data] = [:]
    private var mounted: [UUID: String] = [:]
    /// SO_MARK numbers of the running tasks' sockets (`LinuxBackend.mark`).
    private var marks: [UUID: UInt32] = [:]

    package init(_ setup: ProgramSetup, _ environment: LinuxEnvironment) {
        self.setup = setup
        self.environment = environment
        plugin = setup.context.plugin
        key = (setup.folder ?? URL(fileURLWithPath: "/")).deletingLastPathComponent().lastPathComponent
        boot = Task {
            do {
                try await start()
                channel?.send(["type": "hello", "version": 0])
                sendEarly()
            } catch {
                logger(.error, "Linux daemon failed to start: \(error.localizedDescription)")
                ended(error)
            }
        }
    }

    // MARK: Calls

    @discardableResult
    package func call(_ method: String, _ params: [String: JSHostValue], patience: TimeInterval?,
                      _ done: @escaping @MainActor (Result<JSHostValue, Error>) -> Void) -> @MainActor () -> Void {
        // What it does not care about, it leaves unanswered.
        if method == "engine.starts" {
            done(.success(.bool(true)))
            return {}
        }
        if let failure {
            done(.failure(failure))
            return {}
        }
        let id = answers.expect(method, patience: patience, done)
        send(["type": "call", "id": .number(Double(id)), "method": .string(method), "params": .object(params)])
        if method == "engine.page" {
            // What the page found is there as long as the answer takes; one that does not answer has a while.
            Task { [answers] in
                try? await Task.sleep(nanoseconds: Self.codeLifetime)
                answers.settle(id, .success(.null))
            }
        }
        return { [answers] in answers.settle(id, .failure(CancellationError())) }
    }

    private func send(_ line: JSHostValue) { if let channel, writing == 0 { channel.send(line) } else { early.append(line) } }

    private func sendEarly() {
        guard let channel, writing == 0 else { return }
        early.forEach { channel.send($0) }
        early = []
    }

    // MARK: Settings

    /// As files, for programs that know nothing of Indium. Not what is secret: every program in the container could read that.
    private func files(_ values: [String: JSONValue]) -> [String: Data] {
        let secret = Set(plugin.manifest.settings?.filter { $0.kind == .secret }.map(\.name) ?? [])
        return values.filter { !secret.contains($0.key) && $0.value != .null }.mapValues { Data($0.displayString.utf8) }
    }

    package func settingsChanged(_ values: [String: JSONValue]) {
        guard !root.isEmpty, !isOver else { return } // `start` writes those of then
        writing += 1
        Task {
            await write(files(values))
            writing -= 1
            sendEarly()
        }
    }

    private func write(_ files: [String: Data]) async {
        let changes: [(String, Data?)] = files.filter { settings[$0.key] != $0.value }.map { ($0.key, $0.value) }
            + settings.keys.filter { files[$0] == nil }.map { ($0, nil) }
        settings = files
        let backend = environment.backend, root = root, logger = logger
        try? await backend.run {
            for (name, value) in changes {
                do { try backend.setting(name, value, in: root) } catch { logger(.warn, "/indium/settings has no \"\(name)\": \(error.localizedDescription)") }
            }
        }
    }

    private func received(_ line: JSHostValue) {
        switch line["type"]?.stringValue {
        case "reply":
            guard let id = line["id"]?.intValue.flatMap(UInt64.init(exactly:)) else { return }
            if let error = line["error"], !error.isNull {
                let error = JSHostError.read(error)
                answers.settle(id, .failure(error))
            } else { answers.settle(id, .success(line["result"] ?? .null)) }
        case "call":
            let method = line["method"]?.stringValue ?? "", params = line["params"] ?? .null, id = line["id"].flatMap { $0.isNull ? nil : $0 }
            if ProgramCalls.atOnce.contains(method) { return reply(id, method, Result { try setup.calls.now(method, params) }) }
            let work = UUID()
            asked[work] = Task { [weak self, calls = setup.calls] in
                let result: Result<JSHostValue, Error>
                do { result = .success(try await calls.ask(method, params)) } catch { result = .failure(error) }
                guard let self, self.asked.removeValue(forKey: work) != nil else { return }
                self.reply(id, method, result)
            }
        default: break
        }
    }

    private func reply(_ id: JSHostValue?, _ method: String, _ result: Result<JSHostValue, Error>) {
        var line: [String: JSHostValue] = ["type": "reply"]
        switch result {
        case .success(let value): line["result"] = value
        case .failure(let error):
            let error = JSHostError(telling: error)
            guard id != nil else { return logger(.error, "\(method): \(error.message)") }
            line["error"] = error.wire
        }
        guard let id else { return }
        line["id"] = id
        channel?.send(.object(line))
    }

    // MARK: Its tasks

    package func take(_ task: UUID, folder: URL, rules: [FirewallRules]?) async throws -> [String: JSHostValue] {
        await boot?.value
        if let failure { throw failure }
        let guest = "/indium/tasks/\(task.uuidString)", backend = environment.backend, root = root
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await backend.run {
                backend.unmount(guest, in: root)
                try backend.mount(folder, in: root, at: guest)
            }
        } catch { throw UserFacingError(L("Couldn't mount the task's folder: \(error.localizedDescription)")) }
        mounted[task] = guest
        guard let mark = backend.mark(rules, for: number) else { throw UserFacingError(L("This plug-in is running too many tasks at once")) }
        marks[task] = mark
        return ["folder": .string(guest), "mark": .number(Double(mark))]
    }

    package func letGo(_ task: UUID) {
        let backend = environment.backend, root = root
        if let mark = marks.removeValue(forKey: task) { backend.forget(mark: mark) }
        guard let guest = mounted.removeValue(forKey: task) else { return }
        Task { _ = try? await backend.run { backend.unmount(guest, in: root) } }
    }

    /// (It mounts them itself, with mount(2).)
    package func unmount(_ id: String) {
        guard number > 0 else { return }
        let backend = environment.backend, number = number
        Task { _ = try? await backend.run { backend.unmountHandle(id, of: number) } }
    }

    /// The container goes on in the same folder (it holds it open), under the same path.
    package func moved(_ task: UUID, to folder: URL) {
        guard let guest = mounted[task] else { return }
        let backend = environment.backend, root = root
        Task { _ = try? await backend.run { try backend.moved(folder, in: root, at: guest) } }
    }

    /// Its container is held to the new rules at once.
    package func firewallChanged(_ plugin: InstalledPlugin) {
        self.plugin = plugin
        if number > 0 { environment.backend.setPolicy(plugin.firewall, for: number) }
    }

    // MARK: The container

    /// Builds the root, starts the init and connects.
    private func start() async throws {
        let area = setup.area, over = UserFacingError(L("The Linux plug-in ended"))
        guard LinuxBackend.isAvailable else { throw UserFacingError(L("This platform has no Linux environment")) }
        guard let initPath = area.`init`, let port = area.port, let image = area.image, let data = setup.folder else {
            throw UserFacingError(L("A Linux plug-in must declare image, init and port"))
        }
        let backend = environment.backend
        await environment.waitUntilClosed(key: key)
        guard !isOver else { throw over }
        guard let number = backend.allocate() else { throw UserFacingError(L("Too many Linux plug-ins are running at once")) }
        self.number = number
        backend.setHandles(setup.calls.files, for: number)
        backend.setPolicy(plugin.firewall, for: number)
        backend.onExit(number) { status in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.exited(status) } }
        }
        // Before the root: a plugin without a state folder is taken for one that is gone (`LinuxEnvironment.clean`).
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let overlay = area.overlay.map { plugin.directory.appendingPathComponent($0) }, volumes = area.volumes ?? []
        let root = try await withTimeout(Self.prepareTimeout, L("Preparing the Linux environment took too long")) { [environment, key, logger, label] in
            try await RunLabel.$current.withValue(label) {
                try await environment.open(key: key, image: image, overlay: overlay, volumes: volumes, log: logger)
            }
        }
        self.root = root
        guard !isOver else { throw over }
        let writer = output()
        let env = [
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root", "LANG=C.UTF-8",
            "INDIUM_PROTOCOL=0", "INDIUM_PORT=\(port)",
            "INDIUM_DATA=/indium/data", "INDIUM_TASKS=/indium/tasks", "INDIUM_SETTINGS=/indium/settings",
        ]
        await write(files(setup.calls.currentSettings))
        guard !isOver else { throw over }
        let argv = [initPath] + (area.args ?? []), logger = logger
        let label = label
        let flags = area.devices?.contains(PluginArea.video) == true ? networkFlags.union(.video) : networkFlags
        try await backend.run {
            try backend.mount(data, in: root, at: "/indium/data")
            let pid = try backend.start(number, for: label, network: flags, root: root, argv: argv, env: env, output: writer.fileDescriptor)
            logger(.info, "started \(initPath) (pid \(pid))")
        }
        // The container holds its own copy of the write end.
        try? writer.close()
        let channel = try await LinuxChannel.connect(number, port: port, timeout: Self.timeout) { [weak self] in await self?.mayConnect ?? false }
        guard !isOver, !hasExited else {
            channel.close()
            throw over
        }
        self.channel = channel
        channel.receive(message: { [weak self] in self?.received($0) }, ended: { [weak self] in
            guard let self, !self.isOver, self.failure == nil else { return }
            self.logger(.error, "the Linux daemon closed its connection")
            self.ended(over)
        })
    }

    private var mayConnect: Bool { !hasExited && !isOver }

    private var networkFlags: LinuxBackend.NetworkFlags {
        // Where to, and who may connect to it, is the firewall's to say (the container's scope): the user may
        // change that while it runs. Here only the kinds of socket, for a plugin that declares some.
        var flags: LinuxBackend.NetworkFlags = [.anyHost, .tcp, .udp, .listen]
        let kinds = setup.area.permissions.sockets.filter { $0 != "listen" }
        if !kinds.isEmpty, plugin.userFirewall.isEmpty {
            if !kinds.contains("tcp") { flags.remove(.tcp) }
            if !kinds.contains("udp") { flags.remove(.udp) }
        }
        return flags
    }

    /// What it prints goes to the plugin's log, line by line.
    private func output() -> FileHandle {
        let pipe = Pipe(), reader = pipe.fileHandleForReading, logger = logger
        Thread.detachNewThread {
            var pending = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...newline)
                    logger.plugin(.info, line)
                }
            }
            if !pending.isEmpty { logger.plugin(.info, String(decoding: pending, as: UTF8.self)) }
        }
        return pipe.fileHandleForWriting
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

    // MARK: Ending

    private func exited(_ status: Int32) {
        hasExited = true
        let code = (status >> 8) & 0xff, signal = status & 0x7f
        let how = signal != 0 ? L("signal \(signal)") : L("status \(code)")
        // Closed by the app (idle, turned off): a signal is how it ends.
        let expected = isOver || failure != nil
        logger(!expected && (signal != 0 || code != 0) ? .error : .info, "the Linux daemon ended (\(how))")
        ended(UserFacingError(L("The Linux plug-in ended (\(how))")))
    }

    /// By itself.
    private func ended(_ error: Error) {
        guard failure == nil else { return }
        // Whoever runs it hears of the end first: then the calls that were under way are no news.
        if !isOver { setup.ended(error) }
        finish(error)
        close(after: 0)
    }

    package func end(after grace: TimeInterval) {
        guard !isOver else { return }
        isOver = true
        if grace <= 0 { finish(CancellationError()) }
        close(after: grace)
    }

    private func finish(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        early = []
        asked.values.forEach { $0.cancel() }
        asked = [:]
        channel?.close()
        channel = nil
        answers.fail(error)
    }

    private var isClosing = false
    /// The connection is closed; then SIGTERM, and SIGKILL after the deadline. The next container of the plugin waits for it.
    private func close(after grace: TimeInterval) {
        guard !isClosing, number != 0 else { return }
        isClosing = true
        let backend = environment.backend, number = number, wait = Self.stopTimeout
        environment.close(key: key) { [self] in
            if grace > 0 { try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000)) }
            await MainActor.run { finish(CancellationError()) }
            // One that was just being made is not started any more.
            await boot?.value
            backend.signal(number, 15)
            let deadline = Date().addingTimeInterval(wait)
            while backend.count(number) > 0, Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            while backend.count(number) > 0 {
                backend.signal(number, 9)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let root = await MainActor.run { () -> String in
                mounted = [:]
                marks.values.forEach { backend.forget(mark: $0) }
                marks = [:]
                return self.root
            }
            if !root.isEmpty, await !environment.close(root: root) { await logger(.error, "the plug-in's root is still in use") }
            backend.release(number)
        }
    }
}
