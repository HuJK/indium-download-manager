import DMCore
import Foundation

/// Who runs a program, and what of the app's it is for.
@MainActor
package protocol ProgramOwner: EngineReportOwner {
    /// Whether the program works for this task now: what it says of it counts.
    func serves(_ taskID: UUID) -> Bool
    /// The program's own place at the desk, for what is about no task.
    var ownSeat: ProgramSeat? { get }
    /// The place where the thing behind a code is (a page, a file the user picked).
    func seat(holding code: String) -> ProgramSeat?
}

/// Everything a program may ask of the app: the functions a plug-in imports in Wasm/wit/indium.wit, answered here for every
/// environment. A new one goes into the WIT and here, and nowhere else (`InterfaceTests` compares the two).
///
/// `now` is answered at once, on the program's own thread; `ask` when it is done.
package final class ProgramCalls: @unchecked Sendable {
    package static let atOnce = ["log.write", "context.settings", "context.languages", "context.language", "context.texts",
                                 "report.progress", "report.files", "report.state", "report.save", "report.setFileName",
                                 "storage.get", "storage.set", "storage.remove", "storage.keys", "files.info",
                                 "crypto.digest", "crypto.hmac", "crypto.encrypt", "crypto.decrypt"]
    package static let later = ["subtasks.create", "subtasks.pause", "subtasks.resume", "subtasks.remove",
                                "web.open", "web.pages", "web.navigate", "web.state", "web.back", "web.forward", "web.reload", "web.stop",
                                "web.evaluate", "web.addScript", "web.record", "web.close",
                                "picked.read", "picked.save",
                                "prompt.form", "prompt.files", "prompt.page", "prompt.web", "prompt.closed", "prompt.end",
                                "jar.has", "jar.read", "jar.clear", "jar.save", "jar.load", "jar.remove", "jar.list",
                                "media.ffmpeg", "media.ffprobe", "media.start", "media.next", "media.stop",
                                "http.fetch",
                                "tasks.create", "tasks.mine", "tasks.handle", "tasks.add", "tasks.info", "tasks.pause", "tasks.resume",
                                "browser.tabs", "browser.open", "browser.present", "browser.setBadge", "browser.openPanel", "browser.closePanel",
                                "browser.record", "browser.detect", "browser.backgroundRoute", "browser.navigate", "browser.reload", "browser.back",
                                "browser.forward", "browser.stop", "browser.activate", "browser.close", "browser.state", "browser.requests",
                                "browser.evaluate"]

    package let context: PluginScriptContext
    package let area: PluginArea
    /// The one task the program is for; nil: each call says which.
    package let task: UUID?
    /// The folders and firewalls of the tasks it works for.
    package let places: TaskPlaces
    /// A daemon's own folder.
    private let folder: URL?
    @MainActor package weak var owner: (any ProgramOwner)?
    /// `tasks.*`: new tasks, and those it manages.
    @MainActor package var tasks: (@MainActor (String, JSHostValue) async throws -> JSHostValue)?
    /// `browser.*`: the plug-in's own.
    @MainActor package var browser: (@MainActor (String, JSHostValue) async throws -> JSHostValue)?
    package let sockets: ProgramSockets
    /// Told when the program begins to wait for the user, and when it is over (`prompt`).
    @MainActor package var waiting: (@MainActor (Bool) -> Void)?
    private let media: MediaRuns
    private let lock = NSLock()
    private var settings: [String: JSONValue]
    private var isOver = false

    @MainActor
    package init(_ context: PluginScriptContext, area: PluginArea, task: UUID? = nil, places: TaskPlaces = TaskPlaces(), folder: URL? = nil, owner: any ProgramOwner) {
        self.context = context
        self.area = area
        self.task = task
        self.places = places
        self.folder = folder
        self.owner = owner
        settings = context.settings
        sockets = ProgramSockets(area.permissions, policy: { [context] in try Self.policy(context, places, $0 ?? task) })
        media = MediaRuns(context: context, jar: area.permissions.cookies == .none ? nil : context.cookieJar)
    }

    /// The program's work is over: what it waits for is not wanted any more, and what it still says of its tasks does not
    /// count.
    package func end() {
        lock.withLock { isOver = true }
        media.stopAll()
    }

    package func settingsChanged(_ change: SettingsChange) { lock.withLock { settings = change.settings } }

    /// The program's rules, and those of a task it names.
    package func policy(for task: UUID?) throws -> NetworkPolicy { try Self.policy(context, places, task ?? self.task) }

    private static func policy(_ context: PluginScriptContext, _ places: TaskPlaces, _ task: UUID?) throws -> NetworkPolicy {
        guard let id = task else { return context.policy.current }
        guard let rules = places.rules(id) else { throw JSHostError.typeError("task \(id.uuidString) is not running here") }
        return context.policy.current.adding(rules)
    }

    // MARK: At once

    package func now(_ method: String, _ params: JSHostValue) throws -> JSHostValue {
        switch method {
        case "log.write":
            context.logger(params["level"]?.stringValue.flatMap(PluginLogLevel.init(rawValue:)) ?? .info, params["message"]?.stringValue ?? "")
        case "context.settings": return .object(lock.withLock { settings }.compactMapValues { JSHostValue(json: $0) })
        case "context.languages": return .array(context.plugin.languages.map { .string($0) })
        case "context.language": return context.plugin.manifest.textLanguage.map { .string($0) } ?? .null
        case "context.texts": return .object(context.plugin.manifest.programTexts.mapValues { .string($0) })
        case "storage.get", "storage.set", "storage.remove", "storage.keys":
            guard area.permissions.storage else { throw JSHostError.typeError("this plugin did not declare storage") }
            let key = params["key"]?.stringValue ?? ""
            switch method {
            case "storage.get": return context.storage.get(key).map { .string($0) } ?? .null
            case "storage.set": context.storage.set(key, params["value"]?.stringValue ?? "")
            case "storage.remove": context.storage.remove(key)
            default: return .array(context.storage.keys().map { .string($0) })
            }
        case let method where ProgramCrypto.methods.contains(method):
            guard let data = params["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }) else { throw JSHostError.typeError("bytes are base64") }
            return .string(try ProgramCrypto.run(method, params, data).base64EncodedString())
        case "files.info":
            if let id = task ?? params["task"]?.stringValue.flatMap(UUID.init(uuidString:)) { return try places.use(id) { FolderAbilities(of: $0).wire } }
            guard let folder else { throw JSHostError.typeError("there is no task yet, and no folder") }
            return FolderAbilities(of: folder).wire
        default:
            guard method.hasPrefix("report.") else { throw Self.unknown(method) }
            let id = try taskID(params), report = try EngineReport(String(method.dropFirst("report.".count)), params)
            // They reach the main actor in order.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let owner = self.owner, !self.lock.withLock({ self.isOver }), owner.serves(id) else { return }
                    report.apply(id, owner)
                }
            }
        }
        return .null
    }

    private static func unknown(_ method: String) -> JSHostError { .typeError("there is no \(method)") }

    private func taskID(_ params: JSHostValue) throws -> UUID {
        if let task { return task }
        guard let id = params["task"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw JSHostError.typeError("which task? indium.task(id) has its functions") }
        return id
    }

    // MARK: When it is done

    @MainActor
    package func ask(_ method: String, _ params: JSHostValue) async throws -> JSHostValue {
        let parts = method.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2, Self.later.contains(method) else { throw Self.unknown(method) }
        guard !lock.withLock({ isOver }) else { throw JSHostError("InvalidStateError", "the program is not running here any more") }
        switch parts[0] {
        case "subtasks":
            let id = try served(params)
            return try SubtaskCall(parts[1], params).apply(id, owner!)
        case "web", "prompt", "picked":
            let seat = try seat(for: params), waiting = parts[0] == "prompt" ? waiting : nil
            waiting?(true)
            defer { waiting?(false) }
            return try await seat.call(method, params)
        case "jar": return try await jar(parts[1], params)
        case "media":
            if let run = params["id"]?.stringValue { return try await media.call(parts[1], run) }
            let id = try served(params)
            let folder = try places.use(id) { $0 }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await media.call(parts[1], params, in: folder, policy: policy(for: id))
        case "http": return try await fetch(params["request"] ?? .null)
        case "browser":
            guard let browser else { throw JSHostError.typeError("this plugin did not declare a browser or a page with a url") }
            return try await browser(parts[1], params)
        default:
            guard let tasks else { throw JSHostError.typeError("new tasks are the interface's, or a daemon's, to ask for") }
            return try await tasks(parts[1], params)
        }
    }

    @MainActor
    private func served(_ params: JSHostValue) throws -> UUID {
        let id = try taskID(params)
        guard let owner, owner.serves(id) else { throw JSHostError.typeError("the task is not running here") }
        return id
    }

    @MainActor
    private func seat(for params: JSHostValue) throws -> ProgramSeat {
        let over = JSHostError("InvalidStateError", "the program is not running here any more")
        guard let owner else { throw over }
        if let code = params["handle"]?.stringValue ?? (params["page"]?.stringValue) {
            guard let seat = owner.seat(holding: code) else {
                throw JSHostError("InvalidStateError", params["handle"] != nil ? "the file is gone" : "the page is closed")
            }
            return seat
        }
        guard task != nil || params["task"]?.stringValue != nil else {
            guard let seat = owner.ownSeat else { throw over }
            return seat
        }
        guard let seat = owner.seat(try served(params)) else { throw over }
        return seat
    }

    // MARK: The login

    /// Cookies themselves are for a plug-in that declared "read", and for one that has the login and sockets of its own
    /// (user decision 2026-12-25): with sockets nothing the app holds back would stay back, so the user is told so.
    @MainActor
    private func jar(_ method: String, _ params: JSHostValue) async throws -> JSHostValue {
        guard area.permissions.cookies != .none, let jar = context.cookieJar else {
            throw JSHostError.typeError("this plugin did not declare permissions.cookies")
        }
        let name = params["name"]?.stringValue ?? ""
        switch method {
        case "has": return .bool(await jar.has(host: params["host"]?.stringValue ?? "", name: name))
        case "clear":
            await jar.removeAll()
            return .null
        case "read":
            guard let url = params["url"]?.stringValue.flatMap(URL.init(string:)), let host = url.host else { throw JSHostError.typeError("jar.read needs an http(s) url") }
            guard context.plugin.manifest.readsCookies(of: host, in: area.permissions) else {
                throw JSHostError("NotAllowedError", "the cookies of \(host) are not this plugin's to read: that needs the host in permissions.network, and permissions.cookies \"read\" or sockets of its own")
            }
            return .array(BrowserRequest.cookies(for: url, from: await jar.allCookies()).map { cookie in
                ["name": .string(cookie.name), "value": .string(cookie.value), "domain": .string(cookie.domain), "path": .string(cookie.path),
                 "secure": .bool(cookie.isSecure), "httpOnly": .bool(cookie.isHTTPOnly),
                 "expires": cookie.expiresDate.map { .number($0.timeIntervalSince1970) } ?? .null]
            })
        default:
            guard let snapshots = context.cookieSnapshots else { throw JSHostError.typeError("saved sign-ins are not available here") }
            do {
                switch method {
                case "save": try await snapshots.save(name, from: jar)
                case "load": try await snapshots.load(name, into: jar)
                case "remove": try snapshots.remove(name)
                default: return .array(snapshots.list().map { .string($0) })
                }
            } catch { throw JSHostError.typeError(error.localizedDescription) }
            return .null
        }
    }

    // MARK: HTTP

    @MainActor
    private func fetch(_ params: JSHostValue) async throws -> JSHostValue {
        let id = params["task"]?.stringValue.flatMap(UUID.init(uuidString:))
        let call = try FetchCall(wire: params, policy: policy(for: id), jar: area.permissions.cookies == .none ? nil : context.cookieJar)
        let response = try await call.run(context.transport)
        return ["status": .number(Double(response.status)), "url": .string(response.url.absoluteString), "redirected": .bool(response.redirected),
                "headers": .array(response.headers.map { [.string($0.0), .string($0.1)] }), "body": .string(response.body.base64EncodedString())]
    }
}

/// The folders of the tasks a program works for, and what each may reach: read on the program's thread, changed on the
/// main one.
package final class TaskPlaces: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [UUID: URL] = [:]
    private var rules: [UUID: [FirewallRules]] = [:]

    package init() {}

    package func set(_ id: UUID, _ folder: URL, rules: [FirewallRules]?) {
        lock.withLock {
            folders[id] = folder
            self.rules[id] = rules ?? []
        }
    }
    package func set(_ id: UUID, rules: [FirewallRules]?) { lock.withLock { self.rules[id] = rules ?? [] } }
    package func remove(_ id: UUID) { lock.withLock { (folders[id], rules[id]) = (nil, nil) } }
    /// The task's own firewall; nil: the task is not running here.
    package func rules(_ id: UUID) -> [FirewallRules]? { lock.withLock { rules[id] } }
    /// `work` with the task's folder, which does not move meanwhile.
    package func use<T>(_ id: UUID, _ work: (URL) throws -> T) throws -> T {
        try lock.withLock {
            guard let folder = folders[id] else { throw JSHostError.typeError("task \(id.uuidString) is not running here") }
            return try work(folder)
        }
    }
    package func move(_ id: UUID, _ move: () -> URL?) { lock.withLock { if let folder = move() { folders[id] = folder } } }
}

extension FolderAbilities {
    /// As `files.info` says it: always the folder itself, never one with its names changed.
    package var wire: JSHostValue {
        ["type": .string(type), "mode": "direct", "caseSensitive": .bool(caseSensitive), "normalized": .bool(normalized), "names": "utf8", "forbidden": .string(forbidden),
         "reserved": .bool(reserved), "maxName": .number(Double(maxName)), "maxFile": maxFile.map { .number(Double($0)) } ?? .null, "sparse": .bool(sparse),
         "permissions": .bool(permissions)]
    }
}

/// An error as programs are told of it, `{ name, message }`, and what one of theirs is to the app.
extension JSHostError {
    package init(telling error: Error) {
        switch error {
        case let error as JSHostError: self = error
        case is CancellationError: self.init("AbortError", "the program ended")
        default: self.init("Error", error.localizedDescription)
        }
    }

    package var wire: JSHostValue { ["name": .string(name), "message": .string(message)] }

    /// With "MessageError" the user reads the message as it is.
    package static func read(_ value: JSHostValue) -> Error {
        let name = value["name"]?.stringValue ?? "Error", message = value["message"]?.stringValue ?? value.stringValue ?? "the program failed"
        return name == "MessageError" ? UserFacingError(message) : JSHostError(name, message)
    }
}
