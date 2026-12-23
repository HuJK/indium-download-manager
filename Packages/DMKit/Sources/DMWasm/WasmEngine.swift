import DMCore
import DMRuntime
import Foundation

/// The engine area of a plugin written for WebAssembly (`engine.env: "wasm"`, plan sections 5 and 13
/// 「WASM 環境」): one instance per running task, on a thread of its own, with the same contract and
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
/// - **Messages** (what `next` returns): `{"type":"start", task, descriptor, saved, transfers,
///   options, settings, files}` (files: `[{name, path, size}]`, where each goes), `{"type":"update", options | descriptor}`, `{"type":"stop", reason}`
///   (`pause`, `background`, `cancel`), `{"type":"transfer", event, id, file, received, expected,
///   message}` (`event` is `progress`, `finished` or `failed`).
///   After `stop` the module should return from `_start`; past the deadline its next call traps.
/// - **Requests** (what `call` takes, by `op`): `progress` {received, expected, rate, phase},
///   `files` {files: [{path, size, received}]}, `state` {state | failed | needsUser},
///   `save` {value}, `transfer` {request, file} → {id}, `cancelTransfer` {id}, `log` {level, message}.
///
/// A module that returns while its task is still running makes the task fail, unless it is only
/// waiting for its delegated transfers: then a new instance starts when one of them reports, with
/// the transfers' state in `start`.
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
    private var runs: [UUID: WasmInstance] = [:]
    /// Transfers of tasks whose instance ended while they ran.
    private var waiting: [UUID: Set<UUID>] = [:]

    public init(ref: EngineRef, area: PluginArea, store: TaskStore, context: @escaping @MainActor () -> PluginScriptContext) {
        self.ref = ref
        self.area = area
        self.store = store
        self.context = context
    }

    private var host: EngineHost? { coordinator }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        guard isForeground else {
            setEntries(message.taskID, .needsForeground)
            return
        }
        host?.engine(message.taskID, state: .running)
        let payload: JSONValue = .object([
            "type": .string("start"),
            "task": .string(message.taskID.uuidString),
            "descriptor": Self.json(message.descriptor),
            "saved": message.savedState ?? .null,
            "transfers": Self.json(message.transfers),
            "options": .object(message.pendingOptions),
            "kind": .string((store.task(message.taskID)?.kind ?? .unknown).rawValue),
            "name": store.task(message.taskID)?.chosenName.map { .string($0) } ?? .null,
            "settings": .object(context().settings),
            "files": .array((store.task(message.taskID)?.entries ?? []).map { entry in
                .object(["name": .string(entry.name), "path": .string(entry.path),
                         "size": entry.expectedBytes.map { .number(Double($0)) } ?? .null])
            }),
        ])
        (runs[message.taskID] ?? makeRun(message.taskID, folder: message.folder))?.post(payload)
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
    }

    public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {
        guard store.task(taskID) != nil else { return }
        let payload: JSONValue
        switch event {
        case .progress(let id, let received, let expected):
            guard let run = runs[taskID] else {
                // Progress alone does not start an instance.
                host?.engine(taskID, progress: EngineProgress(receivedBytes: received, expectedBytes: expected))
                return
            }
            payload = .object(["type": .string("transfer"), "event": .string("progress"), "id": .string(id.uuidString),
                               "received": .number(Double(received)), "expected": expected.map { .number(Double($0)) } ?? .null])
            run.post(payload)
            return
        case .finished(let id, let file):
            waiting[taskID]?.remove(id)
            payload = .object(["type": .string("transfer"), "event": .string("finished"), "id": .string(id.uuidString), "file": .string(file)])
        case .failed(let id, let file, let message):
            waiting[taskID]?.remove(id)
            payload = .object(["type": .string("transfer"), "event": .string("failed"), "id": .string(id.uuidString), "file": .string(file),
                               "message": .string(message)])
        }
        if let run = runs[taskID] {
            if case .finished(let id, _) = event { run.transfers.remove(id) }
            if case .failed(let id, _, _) = event { run.transfers.remove(id) }
            run.post(payload)
        } else {
            // The instance ended while waiting: a new one starts, with the transfers' state in `start`.
            start(taskID)
        }
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for (id, run) in runs {
            if !run.transfers.isEmpty {
                // Only waiting for transfers: end the instance, keep the transfers going.
                waiting[id, default: []].formUnion(run.transfers)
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
        for task in store.tasks where task.engine.id == ref.id && runs[task.id] == nil
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { runs[taskID] != nil }

    // MARK: Instances

    private func makeRun(_ taskID: UUID, folder: URL) -> WasmInstance? {
        let context = context()
        guard let entry = area.entry else {
            host?.engine(taskID, state: .failed("插件沒有寫 engine.entry"))
            return nil
        }
        let run = WasmInstance(moduleURL: context.plugin.directory.appendingPathComponent(entry), folder: folder,
                               arguments: [context.plugin.id], memoryLimit: memoryLimit, logger: context.logger)
        run.onCall = handler(taskID: taskID, run: run, logger: context.logger)
        run.onExit = { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.ended(taskID, run, result) }
            }
        }
        runs[taskID] = run
        if let transfers = waiting.removeValue(forKey: taskID) { run.transfers.formUnion(transfers) }
        run.start()
        return run
    }

    private func ended(_ taskID: UUID, _ run: WasmInstance, _ result: Result<UInt32, Error>) {
        let log = context().logger
        switch result {
        case .success(let code): if code != 0 { log(.warn, "module exited with \(code)") }
        case .failure(let error): if !(error is WasmStopped) { log(.error, "module trapped: \(error)") }
        }
        guard runs[taskID] === run else { return }
        runs[taskID] = nil
        guard !run.finished, let task = store.task(taskID) else { return }
        run.finished = true
        if !run.transfers.isEmpty {
            // Waiting for its transfers: the next one to report starts a new instance.
            waiting[taskID, default: []].formUnion(run.transfers)
            return
        }
        guard task.entries.contains(where: { ![.completed, .failed, .paused].contains($0.state) }) else { return }
        let message: String
        switch result {
        case .failure(let error): message = "插件的引擎停止了：\(error.localizedDescription)"
        case .success(let code): message = code == 0 ? "插件的引擎結束了，但任務還沒完成" : "插件的引擎結束了（代碼 \(code)）"
        }
        host?.engine(taskID, state: .failed(message))
    }

    /// What the module's `call` does, on the instance's thread. Reports go to the main actor in order;
    /// a transfer waits there for its id.
    private func handler(taskID: UUID, run: WasmInstance, logger: @escaping PluginLogger) -> WasmInstance.CallHandler {
        let allowTransfers = area.permissions.transfers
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
            case "progress":
                let progress = EngineProgress(
                    receivedBytes: Int64(request["received"]?.numberValue ?? 0),
                    expectedBytes: request["expected"]?.numberValue.map { Int64($0) },
                    downloadRate: request["rate"]?.numberValue.map { Int64($0) },
                    phase: request["phase"]?.stringValue,
                    info: request["info"]?.objectValue ?? [:])
                report { $0.host?.engine(taskID, progress: progress) }
            case "files":
                let files = (request["files"]?.arrayValue ?? []).compactMap { item -> EngineFileInfo? in
                    guard let path = item["path"]?.stringValue else { return nil }
                    return EngineFileInfo(path: path, size: item["size"]?.numberValue.map { Int64($0) },
                                          receivedBytes: Int64(item["received"]?.numberValue ?? 0))
                }
                report { $0.host?.engine(taskID, files: files) }
            case "state":
                let state: EngineReportedState
                if let failed = request["failed"]?.stringValue {
                    state = .failed(failed)
                } else if let message = request["needsUser"]?.stringValue {
                    state = .needsUser(message)
                } else {
                    switch request["state"]?.stringValue {
                    case "running": state = .running
                    case "seeding": state = .seeding
                    case "completed": state = .completed
                    default: throw WasmCallError("unknown state")
                    }
                }
                report { engine in
                    switch state {
                    case .completed, .failed:
                        engine.runs[taskID] = nil
                        run.finished = true
                    default: break
                    }
                    engine.host?.engine(taskID, state: state)
                }
            case "save":
                let value = request["value"] ?? .null
                report { $0.host?.engine(taskID, save: value) }
            case "cancelTransfer":
                guard let id = request["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw WasmCallError("bad transfer id") }
                report { engine in
                    run.transfers.remove(id)
                    engine.host?.engine(taskID, cancelTransfer: id)
                }
            case "setFileName":
                guard let name = request["name"]?.stringValue else { throw WasmCallError("setFileName needs a name") }
                // The module holds its folder open: when the app moves it, `/task` is still the same.
                report { _ = $0.host?.engine(taskID, fileName: name) }
            case "log":
                let level = request["level"]?.stringValue.flatMap(PluginLogLevel.init(rawValue:)) ?? .info
                logger(level, request["message"]?.stringValue ?? "")
            case "transfer":
                guard allowTransfers else { throw WasmCallError("this plugin did not declare transfers") }
                let order = try Self.transferOrder(request)
                let answer = Answer<UUID>()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.runs[taskID] === run, !run.finished, let host = self.host else {
                            return answer.set(.failure(WasmStopped()))
                        }
                        do {
                            let id = try host.engine(taskID, transfer: order)
                            run.transfers.insert(id)
                            answer.set(.success(id))
                        } catch {
                            answer.set(.failure(WasmCallError(error.localizedDescription)))
                        }
                    }
                }
                return .object(["id": .string(try answer.wait().uuidString)])
            default:
                throw WasmCallError("unknown op \(request["op"]?.stringValue ?? "")")
            }
            return .null
        }
    }

    private nonisolated static func transferOrder(_ request: JSONValue) throws -> TransferOrder {
        let file = request["file"]?.stringValue ?? ""
        guard !file.isEmpty else { throw WasmCallError("transfer needs a file") }
        let r = request["request"]
        if let ref = r?["ref"]?.stringValue { return TransferOrder(request: .ref(ref), file: file) }
        guard let url = (r?.stringValue ?? r?["url"]?.stringValue).flatMap(URL.init(string:)) else {
            throw WasmCallError("transfer needs a request")
        }
        var headers: [String: String] = [:]
        for (name, value) in r?["headers"]?.objectValue ?? [:] { if let text = value.stringValue { headers[name] = text } }
        return TransferOrder(request: .request(TaskRequest(url: url, method: r?["method"]?.stringValue ?? "GET", headers: headers,
                                                           body: r?["body"]?.stringValue, cookies: r?["cookies"]?.stringValue)),
                             file: file)
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }

    private static func json<T: Encodable>(_ value: T) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value), let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .null
        }
        return decoded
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
