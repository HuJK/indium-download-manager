import DMCore
import Foundation

/// A request a plugin page sent to its own `/api/…` (plan section 6, HTTP 形式的接口).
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

/// `indium.tasks.create` (plan section 7): what the new-task window shows for the user to agree to.
public struct PluginTaskProposal: Sendable {
    public var plugin: InstalledPlugin
    public var resolution: PluginResolution
    /// The engine for every file that names none itself; nil: the app picks.
    public var engine: String?
    /// One folder task for all the files; otherwise one file.
    public var folder: Bool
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

/// A plugin's operation logic while its pages talk to it (plan section 6): one runtime per plugin
/// (整個插件一個), started by the first request and ended after `idleTimeout` with nothing to do.
/// Resolving a typed line still uses a runtime of its own (`PluginOperations`).
/// A request the app saw in a plugin's page, kept by the app and named to the plugin by a code.
public struct PluginRequestRef: Sendable {
    public var request: TaskRequest
    public var name: String?
    public var size: Int64?
    /// The engine it is for, when the address does not tell (a playlist under any name); used unless the
    /// plugin chose one.
    public var engine: String?

    public init(request: TaskRequest, name: String? = nil, size: Int64? = nil, engine: String? = nil) {
        self.request = request
        self.name = name
        self.size = size
        self.engine = engine
    }
}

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
    public var takeRequest: (@MainActor (InstalledPlugin, String) -> PluginRequestRef?)?
    /// `indium.browser.*` and the tab objects' calls (plan section 10, point 8): the action and its
    /// arguments; the app's RichWebview answers.
    public var browser: (@MainActor (InstalledPlugin, String, JSHostValue) async throws -> JSHostValue)?
    public var idleTimeout: TimeInterval = 120
    /// For loading the scripts, and for each slice of JS work.
    public var timeout: TimeInterval = 60
    /// Wall-clock limit of one page request: long, because `tasks.create` waits for the user.
    public var requestTimeout: TimeInterval = 900
    /// Largest request body handed to the plugin.
    public var maxBodySize = 8 << 20

    private let context: @MainActor (InstalledPlugin) -> PluginScriptContext
    private var running: [String: Running] = [:]
    /// Calls waiting for the user (the new-task window of `create`), per plugin: the
    /// plugin's runtimes are not ended for being idle meanwhile (plan section 7).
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
        running[plugin.id]?.idle?.cancel()
        defer {
            waitingForUser[plugin.id, default: 1] -= 1
            if waitingForUser[plugin.id] == 0 { waitingForUser[plugin.id] = nil }
            if let entry = running[plugin.id] { scheduleIdle(plugin.id, entry) }
            idleAgain[plugin.id]?()
        }
        return try await work()
    }

    private final class Running {
        let runtime: JSRuntimeHost
        var ready: Task<Void, Error>?
        var idle: Task<Void, Never>?
        var busy = 0
        init(runtime: JSRuntimeHost) { self.runtime = runtime }
    }

    public init(context: @escaping @MainActor (InstalledPlugin) -> PluginScriptContext) {
        self.context = context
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
        entry.idle?.cancel()
        defer {
            entry.busy -= 1
            scheduleIdle(plugin.id, entry)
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

    /// An event nobody answers, only for a runtime that is running anyway: it is neither started nor
    /// kept alive for it.
    public func notify(_ pluginID: String, _ event: String, _ payload: JSHostValue) {
        guard let entry = running[pluginID] else { return }
        entry.runtime.submit("__indium_event(\(JSHostValue.string(event).jsonString), \(payload.jsonString))",
                             timeout: requestTimeout) { _ in }
    }

    /// Like `dispatch`, but returns as soon as the handler is queued in the runtime, with the
    /// answer to come. Events posted one after another (each awaited) reach their handlers in that
    /// order, even while the runtime is still starting.
    @discardableResult
    public func post(_ plugin: InstalledPlugin, _ event: String, _ payload: JSHostValue) async -> Task<JSHostValue?, Never>? {
        guard let area = plugin.manifest.operation, area.env == "js", area.entry != nil else { return nil }
        guard let entry = try? await start(plugin, area) else { return nil }
        entry.busy += 1
        entry.idle?.cancel()
        let script = "__indium_event(\(JSHostValue.string(event).jsonString), \(payload.jsonString))"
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
                self?.scheduleIdle(plugin.id, entry)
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
        entry.idle?.cancel()
        entry.ready?.cancel()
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
        let context = context(plugin)
        let runtime = PluginScripts.makeRuntime(context, area: area, name: "operation", timeout: timeout)
        registerTasks(runtime, plugin: plugin, allowed: area.permissions.tasks)
        registerBrowser(runtime, plugin: plugin, allowed: plugin.manifest.showsWebsites)
        let entry = Running(runtime: runtime)
        running[plugin.id] = entry
        let timeout = self.timeout
        let answers = takeAnswers(plugin.id)
        entry.ready = Task {
            try await PluginScripts.load(runtime, context, area: area, timeout: timeout)
            for answer in answers {
                _ = try? await runtime.evaluate("__indium_dispatch('answer', \(answer.jsonString))", timeout: timeout)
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

    private func scheduleIdle(_ pluginID: String, _ entry: Running) {
        guard entry.busy == 0, running[pluginID] === entry, !isWaitingForUser(pluginID) else { return }
        entry.idle?.cancel()
        let delay = idleTimeout
        entry.idle = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.running[pluginID] === entry, entry.busy == 0,
                  !self.isWaitingForUser(pluginID) else { return }
            self.stop(pluginID)
        }
    }

    /// `indium.tasks`: create and list, if the area declared `permissions.tasks` (an operation
    /// area, or a daemon's runtime).
    func registerTasks(_ runtime: JSRuntimeHost, plugin: InstalledPlugin, allowed: Bool) {
        runtime.registerAsyncOp("indium.tasks") { [weak self] args, completion in
            guard allowed else {
                completion(.failure(JSHostError.typeError("this plugin did not declare permissions.tasks")))
                return nil
            }
            let work = Task { @MainActor [weak self, weak runtime] in
                guard let self else { return completion(.failure(JSRuntimeError.closed)) }
                do {
                    let value = try await self.handleTasks(args, plugin: plugin)
                    if args["action"]?.stringValue == "create", runtime?.isClosed ?? true {
                        // Nobody to answer: the next runtime gets it.
                        self.unanswered[plugin.id, default: []].append(.object(["request": args["request"] ?? .null, "task": value]))
                    }
                    completion(.success(value))
                } catch let error as JSHostError {
                    completion(.failure(error))
                } catch {
                    completion(.failure(JSHostError("MessageError", error.localizedDescription)))
                }
            }
            return { work.cancel() }
        }
    }

    /// `indium.browser`, if the plugin has a browser (`operation.browser`) or a website as its screen.
    private func registerBrowser(_ runtime: JSRuntimeHost, plugin: InstalledPlugin, allowed: Bool) {
        runtime.registerAsyncOp("indium.browser") { [weak self] args, completion in
            guard allowed else {
                completion(.failure(JSHostError.typeError("this plugin did not declare operation.browser or a page with a url")))
                return nil
            }
            let work = Task { @MainActor [weak self] in
                guard let self, let browser = self.browser else {
                    return completion(.failure(JSHostError.typeError("no browser here")))
                }
                do {
                    completion(.success(try await browser(plugin, args["action"]?.stringValue ?? "", args)))
                } catch let error as JSHostError {
                    completion(.failure(error))
                } catch {
                    completion(.failure(JSHostError("MessageError", error.localizedDescription)))
                }
            }
            return { work.cancel() }
        }
    }

    private func handleTasks(_ args: JSHostValue, plugin: InstalledPlugin) async throws -> JSHostValue {
        switch args["action"]?.stringValue {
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
            let base = TaskRequest(url: origin ?? URL(string: "about:blank")!)
            guard var resolution = try PluginOperations.resolution(from: draft, plugin: plugin, base: base),
                  !resolution.resource.files.isEmpty else {
                throw JSHostError.typeError("tasks.create needs at least one file")
            }
            let folder = args["folder"]?.boolValue ?? (resolution.resource.files.count > 1)
            guard folder || resolution.resource.files.count == 1 else {
                throw JSHostError.typeError("tasks.create: a task that is not a folder has one file")
            }
            // `{ ref }` files: the request the app kept (headers and cookies the plugin never sees).
            for i in resolution.resource.files.indices {
                let url = resolution.resource.files[i].request.url
                guard url.scheme == Self.refScheme else { continue }
                let ref = String(url.absoluteString.dropFirst(Self.refScheme.count + 1)).removingPercentEncoding ?? ""
                guard let found = takeRequest?(plugin, ref) else {
                    throw JSHostError("MessageError", "request \(ref) is gone (answered already) or cannot be made again")
                }
                resolution.resource.files[i].request = found.request
                if resolution.resource.files[i].name.isEmpty { resolution.resource.files[i].name = found.name ?? "" }
                if resolution.resource.files[i].size == nil { resolution.resource.files[i].size = found.size }
                if engine == nil, let known = found.engine, resolution.engine(for: i) == nil {
                    while resolution.engines.count <= i { resolution.engines.append(nil) }
                    resolution.engines[i] = known
                }
            }
            if args["folder"]?.boolValue == false { resolution.resource.oneFile = true }
            let proposal = PluginTaskProposal(plugin: plugin, resolution: resolution, engine: engine, folder: folder, origin: origin)
            return try await waitForUser(plugin, { try await create(proposal) })
        case "handle", "add", "info", "pause", "resume":
            guard let handle else { throw JSHostError.typeError("this app has no task handles") }
            guard let id = args["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                throw JSHostError.typeError("a task handle needs a task id")
            }
            return try await handle(plugin, args["action"]?.stringValue ?? "", id, args)
        default:
            throw JSHostError.typeError("unknown tasks action")
        }
    }

    // MARK: Values

    static let refScheme = "indium-ref"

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
