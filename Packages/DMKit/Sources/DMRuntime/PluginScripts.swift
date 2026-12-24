import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a native (plugin format v2) script area needs from the app.
public struct PluginScriptContext: @unchecked Sendable {
    public var plugin: InstalledPlugin
    public var settings: [String: JSONValue]
    /// The plugin's firewall as it is now.
    public var policy: LivePolicy
    public var storage: KeyValueStore
    public var transport: any HTTPTransport
    public var logger: PluginLogger
    /// The plugin's login data (plan section 9). Given to the code only when it declared
    /// `permissions.cookies` other than `none`.
    public var cookieJar: CookieJar?
    /// ffmpeg and ffprobe (`indium.ffmpeg`), for the programs of tasks.
    public var media: (any MediaCore)?
    /// Where `indium.jar.save` keeps whole sign-in states.
    public var cookieSnapshots: CookieSnapshots?

    public init(plugin: InstalledPlugin, settings: [String: JSONValue], storage: KeyValueStore,
                transport: any HTTPTransport = URLSessionTransport.shared, logger: @escaping PluginLogger,
                cookieJar: CookieJar? = nil, cookieSnapshots: CookieSnapshots? = nil, policy: LivePolicy? = nil, media: (any MediaCore)? = nil) {
        self.media = media
        self.policy = policy ?? LivePolicy(plugin.networkPolicy)
        self.plugin = plugin
        self.settings = settings
        self.storage = storage
        self.transport = transport
        self.logger = logger
        self.cookieJar = cookieJar
        self.cookieSnapshots = cookieSnapshots
    }
}

/// Builds runtimes for a plugin's `js` areas: the prelude, `indium.js`, the area's network policy,
/// storage and settings, then the area's entry script.
enum PluginScripts {
    /// - Parameter taskRules: of the task a runtime of its own works for (`DownloadTask.firewall`).
    static func makeRuntime(_ context: PluginScriptContext, area: PluginArea, name: String,
                            timeout: TimeInterval, taskRules: [FirewallRules]? = nil, connection: ConnectionOptions = ConnectionOptions(),
                            rulesOfTask: (@Sendable (String) -> [FirewallRules]?)? = nil) -> JSRuntimeHost {
        let jar = area.permissions.cookies == .none ? nil : context.cookieJar
        var configuration = JSRuntimeConfiguration(
            defaultTimeout: timeout, policy: context.policy, taskRules: taskRules, transport: context.transport,
            logger: context.logger, name: "\(context.plugin.id).\(name)")
        configuration.cookieJar = jar
        configuration.connection = connection
        configuration.media = context.media
        configuration.rulesOfTask = rulesOfTask
        let runtime = JSRuntimeHost(configuration: configuration)
        registerJar(runtime, jar: jar, snapshots: context.cookieSnapshots)
        let storage = context.storage
        let allowed = area.permissions.storage
        runtime.registerSyncOp("indium.storage") { args in
            guard allowed else { throw JSHostError.typeError("this plugin did not declare storage") }
            let key = args["key"]?.stringValue ?? ""
            switch args["action"]?.stringValue {
            case "get": return storage.get(key).map { .string($0) } ?? .null
            case "set": storage.set(key, args["value"]?.stringValue ?? "")
            case "remove": storage.remove(key)
            case "keys": return .array(storage.keys().map { .string($0) })
            default: throw JSHostError.typeError("unknown storage action")
            }
            return .null
        }
        return runtime
    }

    /// `indium.jar` (plan section 9, `managed`): asks about, saves, loads and clears the login data,
    /// without ever handing cookie values to the plugin.
    private static func registerJar(_ runtime: JSRuntimeHost, jar: CookieJar?, snapshots: CookieSnapshots?) {
        runtime.registerAsyncOp("indium.jar") { args, completion in
            guard let jar else {
                completion(.failure(JSHostError.typeError("this plugin did not declare permissions.cookies")))
                return nil
            }
            let action = args["action"]?.stringValue ?? ""
            let name = args["name"]?.stringValue ?? ""
            let host = args["host"]?.stringValue ?? ""
            let work = Task {
                do {
                    switch action {
                    case "has":
                        completion(.success(.bool(await jar.has(host: host, name: name))))
                    case "clear":
                        await jar.removeAll()
                        completion(.success(.null))
                    case "save", "load", "remove", "list":
                        guard let snapshots else { throw JSHostError.typeError("saved sign-ins are not available here") }
                        switch action {
                        case "save": try await snapshots.save(name, from: jar)
                        case "load": try await snapshots.load(name, into: jar)
                        case "remove": try snapshots.remove(name)
                        default: return completion(.success(.array(snapshots.list().map { .string($0) })))
                        }
                        completion(.success(.null))
                    default:
                        throw JSHostError.typeError("unknown jar action \(action)")
                    }
                } catch let error as JSHostError {
                    completion(.failure(error))
                } catch {
                    completion(.failure(JSHostError.typeError(error.localizedDescription)))
                }
            }
            return { work.cancel() }
        }
    }

    /// Loads `indium.js`, the settings and the entry script.
    static func load(_ runtime: JSRuntimeHost, _ context: PluginScriptContext, area: PluginArea,
                     timeout: TimeInterval) async throws {
        guard let entry = area.entry else { throw JSRuntimeError.setupFailed("the area names no entry script") }
        _ = try await runtime.evaluate(try Prelude.source("indium"), filename: "indium.js", timeout: timeout)
        let settings = JSHostValue.object(context.settings.compactMapValues { JSHostValue(json: $0) })
        let install = JSHostValue.object([
            "settings": settings,
            "languages": .array(context.plugin.languages.map { .string($0) }),
            "language": context.plugin.manifest.textLanguage.map { .string($0) } ?? .null,
            "texts": .object(context.plugin.manifest.programTexts.mapValues { .string($0) }),
        ])
        _ = try await runtime.evaluate("__indium_install(\(install.jsonString))",
                                       timeout: timeout)
        _ = try await runtime.evaluate(try source(context.plugin.directory, entry), filename: entry, timeout: timeout)
    }

    /// What tells a running runtime that the user saved the settings.
    static func settingsScript(_ change: SettingsChange) -> String {
        let value = JSHostValue.object(["settings": .object(change.settings.compactMapValues { JSHostValue(json: $0) }),
                                        "changed": .array(change.changed.map { .string($0) })])
        // One that is still loading reads them itself.
        return "typeof __indium_settings === 'function' ? __indium_settings(\(value.jsonString)) : null"
    }

    /// Reads a script inside the plugin folder.
    static func source(_ directory: URL, _ entry: String) throws -> String {
        let root = directory.standardizedFileURL
        let url = root.appendingPathComponent(entry).standardizedFileURL
        guard url.path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/") else {
            throw JSRuntimeError.setupFailed("script \(entry) is outside the plugin folder")
        }
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw JSRuntimeError.setupFailed("cannot read \(entry): \(error.localizedDescription)")
        }
    }

    /// MessageError -> UserFacingError, as for Gopeed extensions.
    static func userFacing(_ error: Error) -> Error {
        if case JSRuntimeError.exception(let e) = error, e.name == "MessageError" { return UserFacingError(e.message) }
        return error
    }
}
