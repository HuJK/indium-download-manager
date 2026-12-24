import DMCore
import DMRuntime
import Foundation

/// The engine area of a plugin written for WebAssembly (`engine.env: "wasm"`, plan sections 5 and 13
/// "WASM environment"): one instance per running task, on a thread of its own, with the same contract and
/// the same three rules as `ScriptEngine`. This is the interpreter back end (WasmKit), which runs
/// on every iOS version we support and in tests; the WKWebView back end is still to come.
///
/// The ABI (a proposal: which ABI to use is still open, plan section 18):
/// - **WASI preview 1** is the base. The task's folder is preopened as `/task`; the only argument is
///   the plugin's id; there is no environment. stdout and stderr go to the plugin's log, a line at
///   a time. No sockets yet.
/// - **Module `indium`**, four functions; every message is UTF-8 JSON with its keys sorted:
///   - `next(buf, cap) -> len` waits for the app's next message and copies it into `buf`.
///   - `poll(buf, cap) -> len` is `next` without waiting: 0 when no message is waiting (for a module
///     that works for a long time between messages, so it still sees `stop`).
///   - `call(req, reqLen, buf, cap) -> len` sends a request and copies the answer into `buf`
///     (`{"error": "..."}` when it failed).
///   - `result(buf, cap) -> len`: when a message or answer is longer than `cap`, nothing is copied
///     and its length is returned; `result` with a big enough buffer copies it then.
/// - **Messages** (what `next` returns): `{"type":"call", id, method:"add", params:{request, options, settings, languages,
///   language, texts}}`: before there is a task, to an instance of its own without `/task`: is this address, or this file, for
///   the engine, and which files are there? What `indium.engine.onAdd` gets and answers, with the op `reply`.
///   `{"type":"start", task, descriptor, saved, children, options, settings, languages, language, texts, files, kind, name,
///   choose, file}` (files: `[{name, path, size}]`, where each goes; `languages`: what
///   the user reads, `language`: the plugin's own the app shows, or null, `texts`: those of its `locales` file; `choose`: the
///   user has not seen a list yet and wants to choose (`prompt` with kind `files`); `file`: `{handle, name, size, type}`, the file the
///   user picked), `{"type":"update", options | descriptor}`, `{"type":"stop", reason}`
///   (`pause`, `background`, `cancel`), `{"type":"settings", settings, changed}` (the user saved them
///   while the module runs; a type a module does not know is to be ignored), `{"type":"priority", files: [{path, rank,
///   ranges, times}]}` (what somebody plays, as in `indium.engine.onPriority`; empty: nothing any more; `start` has it as
///   `priority`), `{"type":"child", event, child}` (a subtask reports: `event` is
///   `progress`, `finished`, `failed` or `state`; child: `{id, engine, state, received, expected, files, error}`),
///   `{"type":"page", event, page, ...}` (a web page of the task's: `event` is `navigation`, `message`, `download`,
///   `mediaSource` or `closed`, the rest as in `indium.engine.onPage`; a `ref` is good for ten seconds, in a `create`),
///   `{"type":"answer", id, result | error}` (to a `web`, a `handle` or a `prompt`). `start` has the task's `pages`, too.
///   After `stop` the module should return from `_start`; past the deadline its next call traps.
/// - **Requests** (what `call` takes, by `op`): the reports every engine makes, read by `EngineReport`: `progress`
///   {received, expected, rate, uploadRate, phase, info}, `files` {files: [{path, size, received, ready, film}]}, `state`
///   {state | failed | needsUser | needsLogin, message}, `save` {value}, `setFileName` {name}. Then `create` {files, engine, options, firewall} -> {id}, `child` {id, action}, `log` {level, message},
///   `ffmpeg` {args, credentials} -> {id}, which goes on by itself: `{"type":"ffmpeg", id, event}` tells of it (`progress`
///   with {seconds, bytes, speed, frame}, `finished`, `failed` with {error}); `ffmpegStop` {id}; `ffprobe` {args} -> its JSON.
///   `reply` {id, result | error}: the answer to a `call`; the instance ends with it.
///   `web` {action, ...}, `handle` {handle, method, ...} and `prompt` {action, ...} -> {id}: the answer comes as a message, so
///   that the module still hears `stop`. `web`: `open` {url, userAgent, record} -> page, and `pages`. `handle`: a method of what
///   a code stands for. A page (its id): `navigate` {url, timeout, until}, `back`, `forward`, `reload`, `stop`, `state`,
///   `evaluate` {body, arg}, `addScript` {source, runAt}, `record` {kind: "mse", on}, `close`. A file (its `handle`): `read`
///   {offset, length} -> base64, `save` {path}. `prompt`: `ask` {kind: "form" | "files" | "web" | "page", id, title, message,
///   fields | files | url | entry, params} -> {id, value} (of files, the places of those the user ticked), {id, page} for a
///   website once it is on screen, or null when the user closed it; then `closed` {id} (answered when the user closes the
///   website) and `end` {id, value}.
///
/// A module that returns while its task is still running makes the task fail, unless it is only
/// waiting for its subtasks: then a new instance starts when one of them is done, with how they went
/// in `start`.
@MainActor
public final class WasmEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    /// Largest linear memory a module may have.
    public var memoryLimit = 1 << 30

    private let store: TaskStore
    private let area: PluginArea
    private let context: @MainActor () -> PluginScriptContext
    private var isForeground = true
    private var runs: [UUID: WasmInstance] = [:] {
        didSet {
            for id in oldValue.keys where runs[id] == nil { seats.removeValue(forKey: id)?.end() }
        }
    }
    private var seats: [UUID: ProgramSeat] = [:]
    /// Web pages and questions (`web`, `prompt`).
    public weak var desk: ProgramDesk?
    /// The ffmpeg runs of each instance; they end with it.
    private var media: [UUID: WasmMedia] = [:]

    public init(ref: EngineRef, area: PluginArea, store: TaskStore, context: @escaping @MainActor () -> PluginScriptContext) {
        self.ref = ref
        self.area = area
        self.store = store
        self.context = context
    }

    package var host: EngineHost? { coordinator }

    /// What every module is told of itself.
    private func said(of context: PluginScriptContext) -> [String: JSONValue] {
        ["settings": .object(context.settings),
         "languages": .array(context.plugin.languages.map { .string($0) }),
         "language": context.plugin.manifest.textLanguage.map { .string($0) } ?? .null,
         "texts": .object(context.plugin.manifest.programTexts.mapValues { .string($0) })]
    }

    // MARK: Contract

    /// In an instance of its own, which ends with the answer.
    public func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
        let context = context()
        guard let entry = area.entry else { throw UserFacingError(L("The plug-in doesn't give engine.entry")) }
        let run = WasmInstance(moduleURL: context.plugin.directory.appendingPathComponent(entry), folder: nil,
                               arguments: [context.plugin.id], memoryLimit: memoryLimit, logger: context.logger)
        let seat = desk?.seat(.interface(UUID()), plugin: context.plugin, area: area) { [weak run] event, done in Self.tell(run, event, done) }
        defer {
            seat?.end()
            run.kill()
        }
        let logger = context.logger
        let (answers, sink) = AsyncThrowingStream.makeStream(of: JSONValue.self)
        run.onCall = { [weak run, weak seat] request in
            switch request["op"]?.stringValue {
            case "reply":
                if let error = request["error"]?.stringValue { sink.finish(throwing: UserFacingError(error)) } else {
                    sink.yield(request["result"] ?? .null)
                    sink.finish()
                }
            case "log":
                logger(request["level"]?.stringValue.flatMap(PluginLogLevel.init(rawValue:)) ?? .info, request["message"]?.stringValue ?? "")
            case let op? where ProgramSeat.names.contains(op):
                guard let run else { throw WasmStopped() }
                return Self.ask(op, request, run) { [weak seat] work in
                    DispatchQueue.main.async { MainActor.assumeIsolated { work(seat) } }
                }
            default:
                throw WasmCallError("there is no task yet for \(request["op"]?.stringValue ?? "")")
            }
            return .null
        }
        run.onExit = { result in
            switch result {
            case .success: sink.finish(throwing: UserFacingError(L("The plug-in's engine ended without an answer")))
            case .failure(let error): sink.finish(throwing: error)
            }
        }
        run.start()
        var params = said(of: context)
        for (name, value) in EngineAdd.params(offer, seat) { params[name] = Self.json(value) }
        run.post(.object(["type": .string("call"), "id": .number(1), "method": .string("add"), "params": .object(params)]))
        for try await answer in answers {
            return try EngineAdd.answer(JSHostValue(json: answer) ?? .null, to: offer, of: context.plugin)
        }
        throw CancellationError()
    }

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        desk?.receive(message)
        guard isForeground else {
            setEntries(message.taskID, .needsForeground)
            return
        }
        host?.engine(message.taskID, state: .running)
        guard let run = runs[message.taskID] ?? makeRun(message.taskID, folder: message.folder) else { return }
        var payload = said(of: context())
        payload["type"] = .string("start")
        for (name, value) in EngineOps.start(message, store.task(message.taskID), seats[message.taskID]) { payload[name] = Self.json(value) }
        run.post(.object(payload))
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
        guard let run = runs[taskID] else { return }
        switch message {
        case .options(let values): run.post(.object(["type": .string("update"), "options": .object(values)]))
        case .descriptor(let descriptor): run.post(.object(["type": .string("update"), "descriptor": Self.json(descriptor)]))
        }
    }

    public func priority(_ taskID: UUID, _ files: [WantedFile]) {
        runs[taskID]?.post(.object(["type": .string("priority"), "files": WantedFile.json(files)]))
    }

    public func settingsChanged(_ change: SettingsChange) {
        for run in runs.values {
            run.post(.object(["type": .string("settings"), "settings": .object(change.settings),
                              "changed": .array(change.changed.map { .string($0) })]))
        }
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let name: String
        switch reason {
        case .pause: name = "pause"
        case .background: name = "background"
        case .cancel: name = "cancel"
        }
        if let run = runs.removeValue(forKey: taskID) {
            // The module gets until the deadline to tidy up; then its next call to the app traps.
            run.finished = true
            run.post(.object(["type": .string("stop"), "reason": .string(name)]))
            let wait = max(0.1, deadline.timeIntervalSinceNow)
            DispatchQueue.global().asyncAfter(deadline: .now() + wait) { run.kill() }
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
        guard store.task(taskID) != nil else { return }
        guard let run = runs[taskID] else {
            // Progress alone does not start an instance; the rest it reads in the next `start`.
            if event.kind == .progress { EngineOps.reportSubtasks(taskID, store, host) } else if event.kind != .state { start(taskID) }
            return
        }
        run.post(.object(["type": .string("child"), "event": .string(event.kind.rawValue), "child": Self.json(event.subtask)]))
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for (id, run) in runs {
            if host?.subtasksGoOn(id) == true {
                // Its subtasks go on; the instance does not.
                runs[id] = nil
                run.finished = true
                run.post(.object(["type": .string("stop"), "reason": .string("background")]))
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { run.kill() }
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

    // MARK: Instances

    private func makeRun(_ taskID: UUID, folder: URL) -> WasmInstance? {
        let context = context()
        guard let entry = area.entry else {
            host?.engine(taskID, state: .failed(L("The plug-in doesn't give engine.entry")))
            return nil
        }
        // What a module may reach is the same as for a script (`JSRuntimeConfiguration.network`).
        let policy: @Sendable () -> NetworkPolicy = { [live = context.policy, rules = store.task(taskID)?.descriptor?.firewall] in live.current.adding(rules) }
        let run = WasmInstance(moduleURL: context.plugin.directory.appendingPathComponent(entry), folder: folder,
                               arguments: [context.plugin.id], memoryLimit: memoryLimit, logger: context.logger)
        let media = WasmMedia(context: context, jar: area.permissions.cookies == .none ? nil : context.cookieJar, policy: policy) { [weak run] in run?.post($0) }
        self.media[taskID] = media
        run.onCall = handler(taskID: taskID, run: run, logger: context.logger, media: media)
        run.onExit = { [weak self] result in
            media.stopAll()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.ended(taskID, run, result) }
            }
        }
        runs[taskID] = run
        seats[taskID] = desk?.seat(.task(taskID), plugin: context.plugin, area: area) { [weak run] event, done in Self.tell(run, event, done) }
        seats[taskID]?.folder = { [weak self] in self?.store.task(taskID).flatMap { self?.coordinator?.folder(for: $0) } }
        run.start()
        return run
    }

    /// A page's event.
    private static func tell(_ run: WasmInstance?, _ event: JSHostValue, _ done: @escaping @MainActor () -> Void) {
        var message = event.objectValue ?? [:]
        message["event"] = message["type"]
        message["type"] = "page"
        message["task"] = nil
        run?.post(json(JSHostValue.object(message)))
        // It does not say when it is through with an event: a code lasts this long.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: ProgramSeat.codeLifetime)
            done()
        }
    }

    /// A call to the seat, whose answer comes as a message.
    /// - Parameter seat: goes to the main actor with the seat, if there still is one.
    private nonisolated static func ask(_ op: String, _ request: JSONValue, _ run: WasmInstance,
                                        seat: (@escaping @MainActor (ProgramSeat?) -> Void) -> Void) -> JSONValue {
        let id = UUID().uuidString, args = JSHostValue(json: request) ?? .null
        seat { seat in
            func answer(_ result: Result<JSHostValue, Error>) {
                var message: [String: JSONValue] = ["type": .string("answer"), "id": .string(id)]
                switch result {
                case .success(let value): message["result"] = json(value)
                case .failure(let error): message["error"] = .string((error as? JSHostError)?.message ?? error.localizedDescription)
                }
                run.post(.object(message))
            }
            guard let seat else { return answer(.failure(WasmCallError("\(op) is not available here"))) }
            seat.run({ try await $0.call(op, args) }, answer)
        }
        return .object(["id": .string(id)])
    }

    private func ended(_ taskID: UUID, _ run: WasmInstance, _ result: Result<UInt32, Error>) {
        let log = context().logger
        switch result {
        case .success(let code): if code != 0 { log(.warn, "module exited with \(code)") }
        case .failure(let error): if !(error is WasmStopped || error is WasmCallError) { log(.error, "the module did not run: \(error)") }
        }
        if runs[taskID] == nil || runs[taskID] === run { media[taskID] = nil }
        guard runs[taskID] === run else { return }
        runs[taskID] = nil
        guard !run.finished, let task = store.task(taskID) else { return }
        run.finished = true
        // Waiting for its subtasks: the next one that is done starts a new instance.
        if host?.waitsForSubtasks(taskID) == true { return }
        guard task.entries.contains(where: { ![.completed, .failed, .paused].contains($0.state) }) else { return }
        let message: String
        switch result {
        case .failure(let error): message = L("The plug-in's engine stopped: \(error.localizedDescription)")
        case .success(let code): message = code == 0 ? L("The plug-in's engine ended before the task was finished") : L("The plug-in's engine ended (code \(code))")
        }
        host?.engine(taskID, state: .failed(message))
    }

    /// What the module's `call` does, on the instance's thread. Reports go to the main actor in order;
    /// what is about a subtask waits there for its answer.
    private func handler(taskID: UUID, run: WasmInstance, logger: @escaping PluginLogger, media: WasmMedia) -> WasmInstance.CallHandler {
        let report: @Sendable (@escaping @MainActor (WasmEngine) -> Void) -> Void = { [weak self] work in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.runs[taskID] === run, !run.finished else { return }
                    work(self)
                }
            }
        }
        return { [weak self] request in
            switch request["op"]?.stringValue {
            case let op? where EngineReport.names.contains(op):
                let told: EngineReport
                do { told = try EngineReport(op, JSHostValue(json: request) ?? .null) } catch {
                    throw WasmCallError((error as? JSHostError)?.message ?? error.localizedDescription)
                }
                report { told.apply(taskID, $0) }
            case "log":
                let level = request["level"]?.stringValue.flatMap(PluginLogLevel.init(rawValue:)) ?? .info
                logger(level, request["message"]?.stringValue ?? "")
            case let op? where WasmMedia.names.contains(op):
                let place = Answer<URL>()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let coordinator = self.coordinator, let task = self.store.task(taskID), self.runs[taskID] === run, !run.finished else { return place.set(.failure(WasmStopped())) }
                        place.set(.success(coordinator.folder(for: task)))
                    }
                }
                return try media.call(op, request, in: try place.wait())
            case let op? where ProgramSeat.names.contains(op):
                return Self.ask(op, request, run) { work in report { work($0.seats[taskID]) } }
            case let op? where SubtaskCall.names.contains(op):
                let call = try SubtaskCall(op, JSHostValue(json: request) ?? .null)
                let answer = Answer<JSONValue>()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.runs[taskID] === run, !run.finished else { return answer.set(.failure(WasmStopped())) }
                        answer.set(Result { try call.apply(taskID, self).decode(JSONValue.self) }.mapError { WasmCallError($0.localizedDescription) })
                    }
                }
                return try answer.wait()
            default:
                throw WasmCallError("unknown op \(request["op"]?.stringValue ?? "")")
            }
            return .null
        }
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }

    private nonisolated static func json<T: Encodable>(_ value: T) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value), let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .null
        }
        return decoded
    }
}

extension WasmEngine: EngineReportOwner {
    package func end(_ taskID: UUID) {
        runs[taskID]?.finished = true
        runs[taskID] = nil
    }
    /// The module holds its folder open: when the app moves it, `/task` is still the same.
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) { _ = move() }
    package func seat(_ taskID: UUID) -> ProgramSeat? { seats[taskID] }
}

/// ffmpeg for a module (MediaCore): it is told of a run through its messages, and waits for ffprobe.
private final class WasmMedia: @unchecked Sendable {
    static let names = ["ffmpeg", "ffmpegStop", "ffprobe"]
    private let context: PluginScriptContext
    private let jar: (any CookieJar)?
    private let policy: @Sendable () -> NetworkPolicy
    private let post: @Sendable (JSONValue) -> Void
    private let lock = NSLock()
    private var runs: [String: Task<Void, Never>] = [:]
    private var over = false

    init(context: PluginScriptContext, jar: (any CookieJar)?, policy: @escaping @Sendable () -> NetworkPolicy, post: @escaping @Sendable (JSONValue) -> Void) {
        self.context = context
        self.jar = jar
        self.policy = policy
        self.post = post
    }

    func stopAll() {
        let left = lock.withLock { () -> [Task<Void, Never>] in
            over = true
            defer { runs = [:] }
            return Array(runs.values)
        }
        left.forEach { $0.cancel() }
    }

    func call(_ op: String, _ request: JSONValue, in folder: URL) throws -> JSONValue {
        guard let core = context.media else { throw WasmCallError("ffmpeg is not available on this platform") }
        if op == "ffmpegStop" {
            lock.withLock { runs.removeValue(forKey: request["id"]?.stringValue ?? "") }?.cancel()
            return .null
        }
        let id = UUID().uuidString
        let post = post
        var args: [String: JSHostValue] = ["tool": .string(op), "args": JSHostValue(json: request["args"] ?? .array([])) ?? .array([])]
        if let credentials = request["credentials"]?.stringValue { args["credentials"] = .string(credentials) }
        let job: MediaJob
        do {
            job = try MediaCall.job(.object(args), in: folder, policy: policy(), transport: context.transport, cookieJar: jar, logger: context.logger) { report in
                var message: [String: JSONValue] = ["type": .string("ffmpeg"), "event": .string("progress"), "id": .string(id)]
                message["seconds"] = report.seconds.map { .number($0) }
                message["bytes"] = report.bytes.map { .number(Double($0)) }
                message["speed"] = report.speed.map { .number($0) }
                message["frame"] = report.frame.map { .number(Double($0)) }
                post(.object(message))
            }
        } catch { throw WasmCallError((error as? JSHostError)?.message ?? error.localizedDescription) }
        if op == "ffprobe" {
            let answer = Answer<Data>()
            var job = job
            job.arguments = ["-of", "json"] + job.arguments
            let probe = job
            keep(id, Task { do { answer.set(.success(try await core.run(probe))) } catch { answer.set(.failure(WasmCallError(error.localizedDescription))) } })
            defer { _ = lock.withLock { runs.removeValue(forKey: id) } }
            return try JSONDecoder().decode(JSONValue.self, from: try answer.wait())
        }
        keep(id, Task { [weak self] in
            var message: [String: JSONValue] = ["type": .string("ffmpeg"), "event": .string("finished"), "id": .string(id)]
            do { try await core.run(job) } catch is CancellationError { return } catch {
                message["event"] = .string("failed")
                message["error"] = .string(error.localizedDescription)
            }
            _ = self?.lock.withLock { self?.runs.removeValue(forKey: id) }
            post(.object(message))
        })
        return .object(["id": .string(id)])
    }

    private func keep(_ id: String, _ work: Task<Void, Never>) {
        if lock.withLock({ () -> Bool in runs[id] = work; return over }) { work.cancel() }
    }
}

/// One answer from the main actor to the instance's thread.
private final class Answer<T: Sendable>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private var result: Result<T, Error>?

    func set(_ result: Result<T, Error>) {
        self.result = result
        semaphore.signal()
    }

    func wait() throws -> T {
        semaphore.wait()
        return try result!.get()
    }
}
