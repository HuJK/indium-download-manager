import DMCore
import Foundation

/// A request a plugin page sent to its own `/api/...` (plan section 6, the HTTP-shaped interface).
public struct PluginHTTPRequest: Sendable, Equatable {
    public var method: String
    /// The path without the query, e.g. "/api/items".
    public var path: String
    public var query: String?
    /// Lowercased names.
    public var headers: [String: String]
    public var body: Data?

    public init(method: String = "GET", path: String, query: String? = nil, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method.uppercased()
        self.path = path
        self.query = query
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        self.body = body
    }
}

/// What the operation logic answered.
public struct PluginHTTPResponse: Sendable, Equatable {
    public var status: Int
    /// Lowercased names.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    package static func error(_ status: Int, _ message: String) -> PluginHTTPResponse {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data()
        return PluginHTTPResponse(status: status, headers: ["content-type": "application/json; charset=utf-8"], body: body)
    }
}

// As the interface has them (`daemon.request`).
extension PluginHTTPRequest {
    var wire: JSHostValue {
        ["method": .string(method), "path": .string(path), "query": query.map { .string($0) } ?? .null,
         "headers": .object(headers.mapValues { .string($0) }), "body": .string((body ?? Data()).base64EncodedString())]
    }
}

extension PluginHTTPResponse {
    var wire: JSHostValue {
        ["status": .number(Double(status)), "headers": .object(headers.mapValues { .string($0) }), "body": .string(body.base64EncodedString())]
    }

    init(wire: JSHostValue) {
        let status = wire["status"]?.intValue ?? 200
        var headers: [String: String] = [:]
        for (name, value) in wire["headers"]?.objectValue ?? [:] { headers[name.lowercased()] = value.stringValue }
        for pair in wire["headers"]?.arrayValue ?? [] {
            if let name = pair.arrayValue?.first?.stringValue { headers[name.lowercased()] = pair.arrayValue?.last?.stringValue }
        }
        self.init(status: (100...599).contains(status) ? status : 500, headers: headers, body: wire["body"]?.stringValue.flatMap { Data(base64Encoded: $0) } ?? Data())
    }
}

/// `indium.tasks.create` (plan section 7): what the new-task window shows for the user to agree to.
public struct PluginTaskProposal: Sendable {
    public var plugin: InstalledPlugin
    /// The task's name; for one file, the title only.
    public var name: String?
    public var files: [ResolvedFile]
    /// What the one file's request cannot write down.
    public var handle: (any TaskHandle)?
    /// The task's engine; nil: the app picks.
    public var engine: String?
    /// Values for the engine's own fields (`newTask`).
    public var options: [String: JSONValue] = [:]
    /// One folder task for all the files; otherwise one file.
    public var folder: Bool
    /// One file is all it will be.
    public var oneFile = false
    /// The page the files came from, if the plugin said.
    public var origin: URL?
}

/// One of the plugin's tasks, for `indium.tasks.mine()`.
public struct PluginTaskSummary: Sendable, Encodable, Equatable {
    public var id: String
    public var title: String
    public var state: String
    public var received: Int64
    public var expected: Int64?
    public var engine: String

    public init(id: String, title: String, state: String, received: Int64, expected: Int64?, engine: String) {
        self.id = id
        self.title = title
        self.state = state
        self.received = received
        self.expected = expected
        self.engine = engine
    }
}

/// A request the app saw in a plugin's page, kept by the app and named to the plugin by a code.
public struct PluginRequestRef: Sendable {
    public var request: TaskRequest
    public var name: String?
    public var size: Int64?
    /// The engine it is for, when the address does not tell (a playlist under any name); used unless the
    /// plugin chose one.
    public var engine: String?
    /// The thing itself, when the app has it: a page's media source, an answer that is arriving.
    public var handle: (any TaskHandle)?
    /// The request does without the handle, too.
    public var reissue: Bool
    /// Hears whether a task was made of it, once it is known.
    public var answered: (@MainActor @Sendable (Bool) -> Void)?

    public init(request: TaskRequest, name: String? = nil, size: Int64? = nil, engine: String? = nil, handle: (any TaskHandle)? = nil,
                reissue: Bool = true) {
        self.request = request
        self.name = name
        self.size = size
        self.engine = engine
        self.handle = handle
        self.reissue = reissue
    }
}

/// Something that needs a plugin's interface (`OperationLogicHost.hold`), as long as it is there.
@MainActor
public final class InterfaceHold {
    private var letGo: (() -> Void)?

    init(_ letGo: @escaping () -> Void) { self.letGo = letGo }

    public func end() {
        letGo?()
        letGo = nil
    }
}

/// The program behind a plugin's interface (plan section 6): one for the plugin. It is there as long as something needs it
/// (user decision 2026-12-25): it starts with the first page or tab that opens and ends with the last. Counted are the pages
/// and tabs that are open, a task's too (`hold`), questions and new-task windows that wait for the user, and events and
/// requests until they are answered.
@MainActor
public final class OperationLogicHost {
    /// The plugin's tasks.
    public var mine: (@MainActor (InstalledPlugin) -> [PluginTaskSummary])?
    /// `indium.tasks.create`: the new-task window for one task; what the user made
    /// (`{ id, managed }`), null when cancelled.
    public var create: (@MainActor (PluginTaskProposal) async throws -> JSHostValue)?
    /// A task handle's calls (`handle`, `add`, `info`, `pause`, `resume`) with the task's id and the
    /// arguments: the app checks that the plugin manages that task (plan section 7).
    public var handle: (@MainActor (InstalledPlugin, String, UUID, JSHostValue) async throws -> JSHostValue)?
    /// A request the app saw and handed to the operation logic as a `ref` (a `download` event):
    /// taken once, by a `tasks.create` that names it. Nil when it is gone (answered, or never existed).
    public var takeRequest: (@MainActor (InstalledPlugin, String) throws -> PluginRequestRef?)?
    /// The program of a daemon plug-in, which is behind its screen, too.
    public var daemon: (@MainActor (String) -> PluginDaemonEngine?)?
    /// `indium.browser.*` and the tab objects' calls (plan section 10, point 8): the action and its
    /// arguments; the app's RichWebview answers.
    public var browser: (@MainActor (InstalledPlugin, String, JSHostValue) async throws -> JSHostValue)?
    /// Web pages and questions (`indium.web`, `indium.prompt`).
    public weak var desk: ProgramDesk?
    /// For loading the scripts, and for each slice of JS work.
    public var timeout: TimeInterval = 60
    /// Wall-clock limit of one page request: long, because `tasks.create` waits for the user.
    public var requestTimeout: TimeInterval = 900
    /// Largest request body handed to the plugin.
    public var maxBodySize = 8 << 20

    private let context: @MainActor (InstalledPlugin) -> PluginScriptContext
    private var running: [String: Running] = [:]
    /// Pages and tabs that are open, per plugin.
    private var holds: [String: Int] = [:]
    /// Calls waiting for the user (the new-task window of `create`), per plugin: its programs, a daemon's too, do not end
    /// meanwhile (plan section 7).
    private var waitingForUser: [String: Int] = [:]
    /// Called when a plugin's wait for the user ended, so its idle runtime can be ended again.
    public var idleAgain: [String: @MainActor () -> Void] = [:]

    public func isWaitingForUser(_ pluginID: String) -> Bool { (waitingForUser[pluginID] ?? 0) > 0 }

    /// Answers to `tasks.create` whose runtime was ended while the window was open (the app went to
    /// the background, the plugin was updated): given as `answer` events when the plugin's runtime
    /// starts again (`indium.tasks.onAnswer`). Kept in memory only; the task itself is in `tasks`.
    private var unanswered: [String: [JSHostValue]] = [:]

    /// The answers waiting for the plugin's next runtime, taken once.
    public func takeAnswers(_ pluginID: String) -> [JSHostValue] {
        unanswered.removeValue(forKey: pluginID) ?? []
    }

    private func waitForUser<T>(_ plugin: InstalledPlugin, _ work: () async throws -> T) async rethrows -> T {
        waitingForUser[plugin.id, default: 0] += 1
        defer {
            waitingForUser[plugin.id, default: 1] -= 1
            if waitingForUser[plugin.id] == 0 { waitingForUser[plugin.id] = nil }
            if let entry = running[plugin.id] { endIfUnused(plugin.id, entry) }
            idleAgain[plugin.id]?()
        }
        return try await work()
    }

    /// The program of an interface.
    private final class Running: ProgramOwner {
        var runtime: JSRuntimeHost!
        var calls: ProgramCalls!
        var seat: ProgramSeat?
        var ready: Task<Void, Error>?
        var busy = 0

        var host: EngineHost? { nil }
        var ownSeat: ProgramSeat? { seat }
        func serves(_ taskID: UUID) -> Bool { false }
        func end(_ taskID: UUID) {}
        func moveFolder(_ taskID: UUID, _ move: () -> URL?) {}
        func seat(_ taskID: UUID) -> ProgramSeat? { nil }
        func seat(holding kind: HandleKind, _ id: String) -> ProgramSeat? { seat.flatMap { $0.holds(kind, id) ? $0 : nil } }
    }

    public init(context: @escaping @MainActor (InstalledPlugin) -> PluginScriptContext) {
        self.context = context
    }

    /// A page or a tab of the plugin's opened: its program starts, and stays until the hold ends. Nil: it has none.
    public func hold(_ plugin: InstalledPlugin) -> InterfaceHold? {
        if plugin.manifest.type == .daemon { return daemon?(plugin.id)?.hold() }
        guard let area = plugin.manifest.operation, area.env == "js", area.entry != nil else { return nil }
        holds[plugin.id, default: 0] += 1
        let log = context(plugin).logger
        Task { do { _ = try await start(plugin, area) } catch { log(.error, "the interface's program did not start: \(error.localizedDescription)") } }
        return InterfaceHold { [weak self] in self?.letGo(plugin.id) }
    }

    private func letGo(_ pluginID: String) {
        holds[pluginID, default: 1] -= 1
        if holds[pluginID] == 0 { holds[pluginID] = nil }
        if let entry = running[pluginID] { endIfUnused(pluginID, entry) }
    }

    /// Whether the plugin's operation logic is running now.
    public func isRunning(_ pluginID: String) -> Bool { running[pluginID] != nil }

    /// Hands a page's request to the operation logic. Errors in the plugin become 500 responses;
    /// a plugin with no operation logic answers 404.
    public func request(_ plugin: InstalledPlugin, _ request: PluginHTTPRequest) async -> PluginHTTPResponse {
        guard let area = plugin.manifest.operation, area.env == "js", area.entry != nil else {
            return .error(404, "this plugin has no operation logic")
        }
        if let body = request.body, body.count > maxBodySize { return .error(413, "request body too large") }
        let entry: Running
        do {
            entry = try await start(plugin, area)
        } catch {
            return .error(500, "operation logic failed to start: \(error.localizedDescription)")
        }
        entry.busy += 1
        defer {
            entry.busy -= 1
            endIfUnused(plugin.id, entry)
        }
        do {
            let value = try await entry.runtime.evaluate("__indium_request(\(Self.requestValue(request).jsonString))",
                                                         timeout: requestTimeout)
            return try Self.response(from: value)
        } catch {
            context(plugin).logger(.error, "request \(request.method) \(request.path) failed: \(error.localizedDescription)")
            if case JSRuntimeError.closed = error { stop(plugin.id) }
            return .error(500, error.localizedDescription)
        }
    }

    /// Sends an event to the operation logic (plan section 10, points 3 and 8), starting it if it is
    /// not running. Returns what the handler answered; nil when the plugin has no operation logic,
    /// no handler for the event, or the handler failed (logged).
    @discardableResult
    public func dispatch(_ plugin: InstalledPlugin, _ event: String, _ payload: JSHostValue) async -> JSHostValue? {
        guard let handler = await post(plugin, event, payload) else { return nil }
        return await handler.value
    }

    /// For an event where making no task is an answer, too: whether a handler heard it to its end. False: there is no
    /// operation logic, no handler, or it failed (logged).
    public func heard(_ plugin: InstalledPlugin, _ event: String, _ payload: JSHostValue) async -> Bool {
        await post(plugin, event, payload, to: "__indium_heard")?.value?.boolValue == true
    }

    /// An event nobody answers, only for a runtime that is running anyway: it is neither started nor
    /// kept alive for it.
    public func notify(_ pluginID: String, _ event: String, _ payload: JSHostValue) {
        guard let entry = running[pluginID] else { return }
        entry.runtime.submit("__indium_event(\(JSHostValue.string(event).jsonString), \(payload.jsonString))",
                             timeout: requestTimeout) { _ in }
    }

    /// The user saved the plugin's settings; a runtime that is not running reads them when it starts.
    public func settingsChanged(_ plugin: InstalledPlugin, _ change: SettingsChange) {
        guard let entry = running[plugin.id] else { return }
        let log = context(plugin).logger
        entry.calls.settingsChanged(change)
        entry.runtime.submit(PluginScripts.settingsScript(change), timeout: timeout) { result in
            if case .failure(let error) = result { log(.error, "settings failed: \(error.localizedDescription)") }
        }
    }

    /// Like `dispatch`, but returns as soon as the handler is queued in the runtime, with the
    /// answer to come. Events posted one after another (each awaited) reach their handlers in that
    /// order, even while the runtime is still starting.
    @discardableResult
    public func post(_ plugin: InstalledPlugin, _ event: String, _ payload: JSHostValue) async -> Task<JSHostValue?, Never>? {
        await post(plugin, event, payload, to: "__indium_event")
    }

    private func post(_ plugin: InstalledPlugin, _ event: String, _ payload: JSHostValue, to function: String) async -> Task<JSHostValue?, Never>? {
        if plugin.manifest.type == .daemon { return daemon?(plugin.id)?.happened(event, payload) }
        guard let area = plugin.manifest.operation, area.env == "js", area.entry != nil else { return nil }
        guard let entry = try? await start(plugin, area) else { return nil }
        entry.busy += 1
        let script = "\(function)(\(JSHostValue.string(event).jsonString), \(payload.jsonString))"
        let timeout = requestTimeout
        let log = context(plugin).logger
        // Queued now, on this actor: events keep their order.
        let (results, sink) = AsyncStream.makeStream(of: Result<JSHostValue, Error>.self)
        entry.runtime.submit(script, timeout: timeout) { result in
            sink.yield(result)
            sink.finish()
        }
        return Task { [weak self] in
            defer {
                entry.busy -= 1
                self?.endIfUnused(plugin.id, entry)
            }
            do {
                var iterator = results.makeAsyncIterator()
                guard let result = await iterator.next() else { return nil }
                let value = try result.get()
                // JSHostValue takes a nil literal itself (`.null`), so spell out "no answer".
                return value.isNull ? JSHostValue?.none : value
            } catch {
                log(.error, "event \(event) failed: \(error.localizedDescription)")
                if case JSRuntimeError.closed = error { self?.stop(plugin.id) }
                return nil
            }
        }
    }

    /// Ends the plugin's operation logic (turned off, removed, updated, pulled by its market).
    public func stop(_ pluginID: String) {
        guard let entry = running.removeValue(forKey: pluginID) else { return }
        entry.ready?.cancel()
        entry.seat?.end()
        entry.calls.end()
        entry.runtime.close()
    }

    public func stopAll() {
        for id in Array(running.keys) { stop(id) }
    }

    // MARK: Runtime

    private func start(_ plugin: InstalledPlugin, _ area: PluginArea) async throws -> Running {
        if let entry = running[plugin.id] {
            try await entry.ready?.value
            return entry
        }
        let context = context(plugin), entry = Running()
        entry.calls = ProgramCalls(context, area: area, owner: entry)
        let runtime = PluginScripts.makeRuntime(context, area: area, name: "operation", timeout: timeout, calls: entry.calls)
        entry.runtime = runtime
        entry.calls.tasks = tasks(for: plugin, allowed: area.permissions.tasks) { [weak runtime] in runtime?.isClosed == false }
        // A question waits as long as the user does.
        entry.calls.waiting = { [weak self, weak entry] waits in
            guard let entry else { return }
            entry.busy += waits ? 1 : -1
            if !waits { self?.endIfUnused(plugin.id, entry) }
        }
        entry.calls.browser = browser(for: plugin)
        entry.seat = Self.seat(runtime, desk, plugin: plugin, area: area, files: entry.calls.files, timeout: requestTimeout)
        running[plugin.id] = entry
        let timeout = self.timeout
        let answers = takeAnswers(plugin.id)
        entry.ready = Task {
            try await PluginScripts.load(runtime, context, area: area, timeout: timeout)
            for answer in answers {
                _ = try? await runtime.evaluate("__indium_call('daemon.answer', \(answer.jsonString))", timeout: timeout)
            }
        }
        do {
            try await entry.ready?.value
        } catch {
            if running[plugin.id] === entry { stop(plugin.id) }
            throw PluginScripts.userFacing(error)
        }
        return entry
    }

    private func endIfUnused(_ pluginID: String, _ entry: Running) {
        // In a moment: what comes next may have been asked already.
        Task { @MainActor [weak self] in
            guard let self, self.running[pluginID] === entry, entry.busy == 0, self.holds[pluginID] == nil, !self.isWaitingForUser(pluginID) else { return }
            self.stop(pluginID)
        }
    }

    /// The functions of `tasks` for one program of the plug-in, if its area declared `permissions.tasks` (an interface, or
    /// a daemon).
    /// - Parameter isThere: whether the program is still there for an answer; if not, the next one gets it (`daemon.answer`).
    package func tasks(for plugin: InstalledPlugin, allowed: Bool, isThere: @escaping @MainActor () -> Bool)
        -> @MainActor (String, JSHostValue) async throws -> JSHostValue {
        { [weak self] method, params in
            guard allowed else { throw JSHostError.typeError("this plugin did not declare permissions.tasks") }
            guard let self else { throw JSRuntimeError.closed }
            do {
                let value = try await self.handleTasks(method, params, plugin: plugin)
                if method == "create", !isThere() {
                    self.unanswered[plugin.id, default: []].append(["request": params["draft"]?["request"] ?? .null, "task": value])
                }
                return value
            } catch let error as JSHostError {
                throw error
            } catch {
                throw JSHostError("MessageError", error.localizedDescription)
            }
        }
    }

    /// Pages and questions of an interface's runtime; its pages' events are `indium.on('page')`.
    static func seat(_ runtime: JSRuntimeHost, _ desk: ProgramDesk?, plugin: InstalledPlugin, area: PluginArea, files: HandleFiles, timeout: TimeInterval) -> ProgramSeat? {
        desk?.seat(.interface(UUID()), plugin: plugin, area: area, files: files) { [weak runtime] event, done in
            guard let runtime else { return done() }
            runtime.submit("__indium_call('engine.page', \(event.jsonString))", timeout: timeout) { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
            }
        }
    }

    /// The functions of `browser` for the program behind the plug-in's screen, if there is one on it.
    package func browser(for plugin: InstalledPlugin) -> (@MainActor (String, JSHostValue) async throws -> JSHostValue)? {
        guard plugin.manifest.showsWebsites else { return nil }
        return { [weak self] method, params in
            guard let browser = self?.browser else { throw JSHostError.typeError("no browser here") }
            do { return try await browser(plugin, method, params) } catch let error as JSHostError { throw error } catch {
                throw JSHostError("MessageError", error.localizedDescription)
            }
        }
    }

    private func handleTasks(_ method: String, _ args: JSHostValue, plugin: InstalledPlugin) async throws -> JSHostValue {
        switch method {
        case "mine":
            return .array((mine?(plugin) ?? []).map(\.value))
        case "create":
            guard let create else { throw JSHostError.typeError("this app cannot add tasks here") }
            let draft = args["draft"] ?? .null
            var engine = draft["engine"]?.stringValue
            switch engine {
            case TaskDescriptor.auto?: engine = nil
            case TaskDescriptor.selfEngine?:
                guard let own = plugin.engineRef?.id else { throw JSHostError.typeError("this plugin has no engine") }
                engine = own
            default: break
            }
            let origin = draft["origin"]?.stringValue.flatMap(URL.init(string:))
            var files = try Self.files(draft, from: origin)
            guard !files.isEmpty else { throw JSHostError.typeError("tasks.create needs at least one file") }
            let folder = draft["folder"]?.boolValue ?? (files.count > 1)
            guard folder || files.count == 1 else { throw JSHostError.typeError("tasks.create: a task that is not a folder has one file") }
            // What no engine took by the end goes back; dropped, when there is a task that did without.
            var given: [any TaskHandle] = [], one: (any TaskHandle)?, made = false, waiting: [@MainActor (Bool) -> Void] = []
            defer {
                given.forEach { made ? $0.discard() : $0.release() }
                waiting.forEach { $0(made) }
            }
            // `{ ref }` files: the request the app kept (headers and cookies the plugin never sees).
            for i in files.indices {
                guard let ref = files[i].request.ref else { continue }
                guard let found = try running[plugin.id]?.seat?.take(ref) ?? takeRequest?(plugin, ref) else {
                    throw JSHostError("MessageError", "request \(ref) is gone (answered already) or cannot be made again")
                }
                if let answered = found.answered { waiting.append(answered) }
                if let handle = found.handle {
                    given.append(handle)
                    if files.count == 1, !folder, engine == nil || engine == handle.engine.id {
                        one = handle
                    } else if !found.reissue {
                        throw JSHostError.typeError("request \(ref) makes a task of its own on \(handle.engine.id): one file, no folder")
                    }
                }
                files[i].request = found.request
                if files[i].name.isEmpty { files[i].name = found.name ?? "" }
                if files[i].size == nil { files[i].size = found.size }
                if files.count == 1 { engine = engine ?? found.engine }
            }
            let proposal = PluginTaskProposal(plugin: plugin, name: draft["name"]?.stringValue, files: files, handle: one, engine: engine,
                                              options: (try? draft["options"]?.decode([String: JSONValue].self)) ?? [:], folder: folder,
                                              oneFile: draft["folder"]?.boolValue == false, origin: origin)
            let value = try await waitForUser(plugin, { try await create(proposal) })
            made = !value.isNull
            return value
        case "handle", "add", "info", "pause", "resume":
            guard let handle else { throw JSHostError.typeError("this app has no task handles") }
            guard let id = args["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                throw JSHostError.typeError("a task handle needs a task id")
            }
            return try await handle(plugin, method, id, args)
        default:
            throw JSHostError.typeError("there is no tasks.\(method)")
        }
    }

    // MARK: Values

    /// The files of a draft, their short addresses on the page they came from.
    static func files(_ draft: JSHostValue, from origin: URL?) throws -> [ResolvedFile] {
        do {
            return try (draft["files"]?.arrayValue ?? []).map { file in
                var file = try ResolvedFile(json: file.decode(JSONValue.self), base: origin.map { TaskRequest(url: $0) })
                file.request.rawURL = nil
                return file
            }
        } catch let error as SubtaskError {
            throw JSHostError.typeError(error.localizedDescription)
        }
    }

    /// `daemon.request`'s argument, for a script.
    static func scriptRequest(_ wire: JSHostValue) -> JSHostValue {
        requestValue(PluginHTTPRequest(method: wire["method"]?.stringValue ?? "GET", path: wire["path"]?.stringValue ?? "/", query: wire["query"]?.stringValue,
                                       headers: (wire["headers"]?.objectValue ?? [:]).compactMapValues(\.stringValue),
                                       body: wire["body"]?.stringValue.flatMap { Data(base64Encoded: $0) }))
    }

    package static func requestValue(_ request: PluginHTTPRequest) -> JSHostValue {
        var object: [String: JSHostValue] = [
            "method": .string(request.method),
            "path": .string(request.path),
            "query": request.query.map { .string($0) } ?? .null,
            "headers": .object(request.headers.mapValues { .string($0) }),
        ]
        if let body = request.body, !body.isEmpty {
            if let text = String(data: body, encoding: .utf8) {
                object["body"] = .string(text)
            } else {
                object["bodyBase64"] = .string(body.base64EncodedString())
            }
        } else {
            object["body"] = .null
        }
        return .object(object)
    }

    package static func response(from value: JSHostValue) throws -> PluginHTTPResponse {
        let status = value["status"]?.intValue ?? 200
        var headers: [String: String] = [:]
        if case .object(let fields)? = value["headers"] {
            for (name, field) in fields { if let text = field.stringValue { headers[name.lowercased()] = text } }
        }
        let body: Data
        if let base64 = value["bodyBase64"]?.stringValue {
            guard let data = Data(base64Encoded: base64) else { throw JSHostError.typeError("bodyBase64 is not base64") }
            body = data
        } else {
            body = Data((value["body"]?.stringValue ?? "").utf8)
        }
        return PluginHTTPResponse(status: (100...599).contains(status) ? status : 500, headers: headers, body: body)
    }
}
