import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a task event sees as `ctx.task`: one downloaded file and its request.
public struct GopeedTaskSnapshot: Sendable {
    public var id: String
    public var name: String
    /// Gopeed status: "ready", "running", "pause", "error" or "done".
    public var status: String
    public var request: TaskRequest
    public var size: Int64?
    public var downloaded: Int64
    public var createdAt: Date

    public init(id: String, name: String, status: String, request: TaskRequest, size: Int64? = nil,
                downloaded: Int64 = 0, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.status = status
        self.request = request
        self.size = size
        self.downloaded = downloaded
        self.createdAt = createdAt
    }
}

public struct GopeedTaskEventResult: Sendable, Equatable {
    /// `ctx.task.meta.req` after the handlers ran.
    public var request: TaskRequest
    /// onError only: the handler called `ctx.task.continue()`.
    public var continued: Bool
}

/// What is left of an event's time. The user's does not count: it stands still while a page is before them.
final class WaitClock: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline: Date
    private var holds = 0
    private var since = Date()

    init(_ seconds: TimeInterval) { deadline = Date().addingTimeInterval(seconds) }

    var left: TimeInterval { lock.withLock { deadline.timeIntervalSince(holds > 0 ? since : Date()) } }

    func hold() {
        lock.withLock {
            if holds == 0 { since = Date() }
            holds += 1
        }
    }

    func unhold() {
        lock.withLock {
            holds -= 1
            if holds == 0 { deadline += Date().timeIntervalSince(since) }
        }
    }
}

/// Runs a Gopeed extension (`gopeed@2`): bundled JS that registers handlers on `gopeed.events`.
/// Like Gopeed, every event gets a fresh JS runtime. A runtime that created blob URLs
/// (`gopeed.runtime.blob`) stays alive in the `GopeedBlobRegistry` until they are revoked.
public final class GopeedExtensionHost: @unchecked Sendable {
    public let directory: URL
    public let manifest: GopeedManifest

    private let settings: JSHostValue
    private let storage: KeyValueStore
    let network: NetworkPolicy
    let logger: PluginLogger
    private let hostVersion: String
    private let transport: any HTTPTransport
    private let blobs: GopeedBlobRegistry?
    private let media: (any MediaCore)?
    private let webViews: (any PluginWebPageProvider)?
    private let webProfile: UUID
    /// The plugin it was made for, to say who asks.
    public let plugin: InstalledPlugin?
    /// Waits until the user may be shown a page with this title.
    public typealias Turn = @MainActor @Sendable (String) async throws -> Void

    /// - Parameters:
    ///   - blobs: enables `gopeed.runtime.blob` and `gopeed.runtime.ffmpeg`. Without it they are
    ///     undefined, as on a Gopeed build that lacks them.
    ///   - media: does `gopeed.runtime.ffmpeg`; without it its calls fail with NotSupportedError.
    ///   - webViews: enables `gopeed.runtime.webview`; otherwise `isAvailable()` is false.
    ///   - webProfile: the website data store all of this extension's pages share.
    public init(directory: URL, manifest: GopeedManifest, settingOverrides: [String: Any] = [:],
                storage: KeyValueStore, network: NetworkPolicy, logger: PluginLogger,
                hostVersion: String, transport: any HTTPTransport = URLSessionTransport.shared, blobs: GopeedBlobRegistry? = nil,
                media: (any MediaCore)? = nil, webViews: (any PluginWebPageProvider)? = nil,
                webProfile: UUID = UUID(), plugin: InstalledPlugin? = nil) {
        self.plugin = plugin
        self.directory = directory.standardizedFileURL
        self.manifest = manifest
        self.settings = Self.parseSettings(manifest.settings, overrides: settingOverrides)
        self.storage = storage
        self.network = network
        self.logger = logger
        self.hostVersion = hostVersion
        self.transport = transport
        self.blobs = blobs
        self.media = media
        self.webViews = webViews
        self.webProfile = webProfile
    }

    /// Whether an onResolve script's `match.urls` matches this URL.
    public func matchesResolve(_ url: URL) -> Bool {
        manifest.scripts.contains { $0.event == "onResolve" && Self.matchesURL($0, url) }
    }

    /// What one extension made of `ctx`: the request as it left it (the next one goes on with that), and the
    /// files when it set `ctx.res`.
    public struct Resolved: Sendable {
        public var request: TaskRequest
        public var resource: ResolvedResource?
    }

    /// Runs every matching onResolve script, in manifest order, on one shared `ctx`. Nil when none matches.
    /// Throws `UserFacingError` when a handler throws `MessageError`.
    public func onResolve(_ request: TaskRequest, timeout: TimeInterval = 60) async throws -> Resolved? {
        let scripts = manifest.scripts.filter { script in
            script.event == "onResolve"
                && (Self.matchesURL(script, request.rawURL ?? request.url)
                    || (script.match?.labels ?? []).contains { request.labels[$0] != nil })
        }
        guard !scripts.isEmpty else { return nil }
        let deadline = WaitClock(timeout)
        let session = makeSession(timeout: timeout, connection: request.connection, clock: deadline)
        defer { session.endEvent() }
        let runtime = session.runtime
        return try await withTaskCancellationHandler {
            do {
                try await install(into: runtime, request: request, deadline: deadline)
                for script in scripts {
                    let source = try loadEntry(script.entry)
                    _ = try await runtime.evaluate("__gopeed_reset()", timeout: remaining(deadline))
                    _ = try await runtime.evaluate(source, filename: script.entry, timeout: remaining(deadline))
                    let ran = try await runtime.evaluate("__gopeed_dispatch('onResolve')", timeout: remaining(deadline))
                    if ran != .bool(true) { logger(.debug, "\(script.entry) registered no onResolve handler") }
                }
                let result = try await runtime.evaluate("__gopeed_result()", timeout: remaining(deadline))
                let left = GopeedResultMapper.request(from: result["req"], relativeTo: request.url, inheritedLabels: [:]) ?? request
                let resource = GopeedResultMapper.resource(from: result, original: request) { [logger] message in
                    logger(.warn, "onResolve: \(message)")
                }
                return Resolved(request: left, resource: resource)
            } catch {
                throw mapError(error, during: "onResolve")
            }
        } onCancel: {
            session.close()
        }
    }

    /// The files alone.
    public func resolve(_ request: TaskRequest, timeout: TimeInterval = 60) async throws -> ResolvedResource? {
        try await onResolve(request, timeout: timeout)?.resource
    }

    /// Whether a script for this event matches the request: its `match.urls` against the raw URL
    /// (or the URL), or its `match.labels` against the request's label keys. Like Gopeed, a script
    /// without any match never runs.
    public func handles(event: String, request: TaskRequest) -> Bool {
        manifest.scripts.contains { $0.event == event && Self.matches($0, request) }
    }

    /// Runs onStart, onError or onDone for one task. `error` is the failure message (onError).
    /// Returns nil when no script matches. Throws `UserFacingError` for MessageError.
    /// `turn`: a page the user is to see waits for it.
    public func runTaskEvent(_ event: String, task: GopeedTaskSnapshot, error: String? = nil,
                             timeout: TimeInterval = 60, turn: Turn? = nil) async throws -> GopeedTaskEventResult? {
        let scripts = manifest.scripts.filter { $0.event == event && Self.matches($0, task.request) }
        guard !scripts.isEmpty else { return nil }
        let deadline = WaitClock(timeout)
        let session = makeSession(timeout: timeout, connection: task.request.connection, clock: deadline, turn: turn)
        defer { session.endEvent() }
        let runtime = session.runtime
        return try await withTaskCancellationHandler {
            do {
                try await install(into: runtime, request: task.request, deadline: deadline)
                let taskJSON = Self.taskJSON(task)
                let message = JSHostValue.string(error ?? "").jsonString
                _ = try await runtime.evaluate(
                    "__gopeed_task_ctx(\(JSHostValue.string(event).jsonString), \(taskJSON.jsonString), \(message))",
                    timeout: remaining(deadline))
                for script in scripts {
                    let source = try loadEntry(script.entry)
                    _ = try await runtime.evaluate("__gopeed_reset()", timeout: remaining(deadline))
                    _ = try await runtime.evaluate(source, filename: script.entry, timeout: remaining(deadline))
                    _ = try await runtime.evaluate("__gopeed_dispatch(\(JSHostValue.string(event).jsonString))",
                                                   timeout: remaining(deadline))
                }
                let result = try await runtime.evaluate("__gopeed_task_result()", timeout: remaining(deadline))
                let request = GopeedResultMapper.request(from: result["req"], relativeTo: task.request.url,
                                                         inheritedLabels: [:]) ?? task.request
                return GopeedTaskEventResult(request: request, continued: result["continued"]?.boolValue ?? false)
            } catch {
                throw mapError(error, during: event)
            }
        } onCancel: {
            session.close()
        }
    }

    /// Loads every script entry in a fresh runtime (no handler is called) and returns the events
    /// the entries register. Useful to validate an extension at install time.
    public func registeredEvents(timeout: TimeInterval = 15) async throws -> Set<String> {
        let deadline = WaitClock(timeout)
        var events = Set<String>()
        var seen = Set<String>()
        for script in manifest.scripts where seen.insert(script.entry).inserted {
            let session = makeSession(timeout: timeout, withBlobs: false, connection: ConnectionOptions(), clock: deadline)
            defer { session.close() }
            let runtime = session.runtime
            do {
                let placeholder = TaskRequest(url: URL(string: "http://localhost/")!)
                try await install(into: runtime, request: placeholder, deadline: deadline)
                _ = try await runtime.evaluate(try loadEntry(script.entry), filename: script.entry,
                                               timeout: remaining(deadline))
                let names = try await runtime.evaluate("__gopeed_registered()", timeout: remaining(deadline))
                events.formUnion((names.arrayValue ?? []).compactMap(\.stringValue))
            } catch {
                throw mapError(error, during: "loading \(script.entry)")
            }
        }
        return events
    }

    // MARK: - Runtime setup

    /// A runtime for one event. The caller ends the event; the session closes when nothing needs it.
    private func makeSession(timeout: TimeInterval, withBlobs: Bool = true, connection: ConnectionOptions, clock: WaitClock, turn: Turn? = nil) -> GopeedSession {
        let runtime = makeRuntime(timeout: timeout, connection: connection)
        let blobs = withBlobs ? self.blobs : nil
        let media = blobs.map {
            MediaWorkspace(root: $0.directory, network: network, transport: transport, media: media, logger: logger)
        }
        let session = GopeedSession(runtime: runtime, media: media, registry: blobs)
        session.beginEvent()
        if let webViews { installWebView(on: runtime, session: session, pages: webViews, profile: webProfile, clock: clock, turn: turn) }
        guard let blobs, let media else { return session }
        media.install(on: runtime)
        let owner = manifest.identity
        runtime.registerSyncOp("gopeed.blob.register") { [weak session] args in
            guard let session, !session.isClosed else { throw JSHostError.typeError("runtime is closing") }
            let contentType = args["contentType"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let size = args["size"]?.doubleValue.flatMap { $0 >= 0 && $0.isFinite ? Int64($0) : nil }
            let reg = blobs.register(session: session, owner: owner, contentType: contentType, size: size)
            return ["id": .string(reg.id), "url": .string(reg.url)]
        }
        runtime.registerSyncOp("gopeed.blob.revoke") { [weak session] args in
            guard let session else { throw JSHostError.typeError("runtime is closing") }
            let id = try blobs.revoke(url: args["url"]?.stringValue ?? "", owner: owner, from: session)
            return ["id": id.map { .string($0) } ?? .null]
        }
        return session
    }

    private func makeRuntime(timeout: TimeInterval, connection: ConnectionOptions) -> JSRuntimeHost {
        var configuration = JSRuntimeConfiguration(
            defaultTimeout: timeout, network: network, transport: transport, logger: logger,
            name: "gopeed.\(manifest.identity)")
        configuration.connection = connection
        configuration.label = plugin.map { RunLabel("js", plugin: $0.id) }
        let runtime = JSRuntimeHost(configuration: configuration)
        runtime.registerSyncOp("gopeed.storage") { [storage] args in
            let key = args["key"]?.stringValue ?? ""
            switch args["action"]?.stringValue {
            case "get": return storage.get(key).map { .string($0) } ?? .null
            case "set": try ProgramCalls.saving { try storage.set(key, args["value"]?.stringValue ?? "") }
            case "remove": try ProgramCalls.saving { try storage.remove(key) }
            case "keys": return .array(storage.keys().map { .string($0) })
            case "clear": try ProgramCalls.saving { try storage.clear() }
            default: throw JSHostError.typeError("unknown storage action")
            }
            return .null
        }
        return runtime
    }

    private func install(into runtime: JSRuntimeHost, request: TaskRequest, deadline: WaitClock) async throws {
        let config: JSHostValue = [
            "info": [
                "identity": .string(manifest.identity),
                "name": .string(manifest.name),
                "author": .string(manifest.author ?? ""),
                "title": .string(manifest.title ?? manifest.name),
                "version": .string(manifest.version ?? ""),
            ],
            "env": ["version": .string(hostVersion), "os": "ios", "arch": "arm64"],
            "settings": settings,
            "req": GopeedResultMapper.requestJSON(request),
            "media": .bool(blobs != nil),
            "webview": .bool(webViews != nil),
        ]
        _ = try await runtime.evaluate(try Prelude.source("gopeed"), filename: "gopeed.js", timeout: remaining(deadline))
        _ = try await runtime.evaluate("__gopeed_install(\(config.jsonString))", timeout: remaining(deadline))
    }

    /// Reads a script entry, refusing paths that leave the extension folder.
    private func loadEntry(_ entry: String) throws -> String {
        let url = directory.appendingPathComponent(entry).standardizedFileURL
        guard url.path.hasPrefix(directory.path.hasSuffix("/") ? directory.path : directory.path + "/") else {
            throw JSRuntimeError.setupFailed("script entry \(entry) is outside the extension folder")
        }
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw JSRuntimeError.setupFailed("cannot read script entry \(entry): \(error.localizedDescription)")
        }
    }

    private func remaining(_ deadline: WaitClock) throws -> TimeInterval {
        let left = deadline.left
        guard left > 0 else { throw JSRuntimeError.timeout }
        return left
    }

    /// MessageError becomes a UserFacingError (its message is shown as is).
    static func userFacing(_ error: Error) -> Error {
        if case JSRuntimeError.exception(let e) = error {
            if e.name == "MessageError" { return UserFacingError(e.message) }
            if e.name == "AbortError" { return CancellationError() }
            return UserFacingError(e.message.isEmpty ? e.name : e.message)
        }
        return error
    }

    private func mapError(_ error: Error, during phase: String) -> Error {
        if case JSRuntimeError.exception(let e) = error, e.name == "MessageError" {
            return UserFacingError(e.message)
        }
        if case JSRuntimeError.closed = error, Task.isCancelled { return CancellationError() }
        logger(.error, "[\(manifest.identity)] \(phase) failed: \(error.localizedDescription)")
        return error
    }

    // MARK: - Matching and settings

    private static func matchesURL(_ script: GopeedManifest.Script, _ url: URL) -> Bool {
        (script.match?.urls ?? []).contains { MatchPattern($0)?.matches(url) ?? false }
    }

    private static func matches(_ script: GopeedManifest.Script, _ request: TaskRequest) -> Bool {
        if matchesURL(script, request.rawURL ?? request.url) { return true }
        return (script.match?.labels ?? []).contains { request.labels[$0] != nil }
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func taskJSON(_ task: GopeedTaskSnapshot) -> JSHostValue {
        let req = GopeedResultMapper.requestJSON(task.request)
        let size: JSHostValue = task.size.map { .number(Double($0)) } ?? .number(0)
        return [
            "id": .string(task.id),
            "name": .string(task.name),
            "status": .string(task.status),
            "createdAt": .string(iso.string(from: task.createdAt)),
            "updatedAt": .string(iso.string(from: Date())),
            "progress": [
                "used": .number(0), "speed": .number(0),
                "downloaded": .number(Double(task.downloaded)), "uploaded": .number(0),
            ],
            "meta": [
                "req": req,
                "opts": ["name": .string(task.name), "path": "", "selectFiles": .array([]), "extra": .object([:])],
                "res": [
                    "name": .string(task.name), "size": size, "range": .bool(false),
                    "files": .array([["name": .string(task.name), "path": "", "size": size, "req": req]]),
                ],
            ],
        ]
    }

    /// Setting values as `gopeed.settings` sees them: every declared setting is present, parsed by
    /// its type, and null when unset or unparsable. Overrides win over manifest values.
    static func parseSettings(_ settings: [GopeedManifest.Setting], overrides: [String: Any]) -> JSHostValue {
        var out: [String: JSHostValue] = [:]
        for setting in settings {
            let raw = overrides[setting.name].flatMap { JSHostValue(any: $0) } ?? setting.value ?? .null
            out[setting.name] = parseSetting(raw, type: setting.type)
        }
        return .object(out)
    }

    private static func parseSetting(_ raw: JSHostValue, type: String?) -> JSHostValue {
        let text: String
        switch raw {
        case .string(let s): text = s
        case .number(let n): text = n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case .bool(let b): text = b ? "true" : "false"
        default: return .null
        }
        switch type {
        case "string":
            return .string(text)
        case "number":
            return Double(text.trimmingCharacters(in: .whitespaces)).map { .number($0) } ?? .null
        case "boolean":
            switch text {
            case "1", "t", "T", "true", "TRUE", "True": return .bool(true)
            case "0", "f", "F", "false", "FALSE", "False": return .bool(false)
            default: return .null
            }
        default:
            return .null
        }
    }
}
