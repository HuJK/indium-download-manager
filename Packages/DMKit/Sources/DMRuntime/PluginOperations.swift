import DMCore
import Foundation

/// What a plugin's operation logic made of one input (plan section 6: `resolve(輸入, 欄位值)`).
public struct PluginResolution: Sendable {
    public var plugin: InstalledPlugin
    /// The files, and the group name when there are several (or the plugin named it).
    public var resource: ResolvedResource
    /// Per file, the engine the plugin named: its own engine, another engine's id, or nil to choose
    /// automatically.
    public var engines: [String?]
    /// Per file, values for the engine's options (`newTask`, prefilled by the plugin).
    public var options: [[String: JSONValue]?]

    public init(plugin: InstalledPlugin, resource: ResolvedResource, engines: [String?], options: [[String: JSONValue]?]) {
        self.plugin = plugin
        self.resource = resource
        self.engines = engines
        self.options = options
    }

    public func engine(for index: Int) -> String? { index < engines.count ? engines[index] : nil }
}

/// Runs plugins' operation logic for one input: converted Gopeed extensions (`onResolve`) and native
/// `js` operation areas (`indium.operation.onResolve`). Started when needed, ended right after.
@MainActor
public final class PluginOperations {
    private let registry: PluginRegistry
    private let gopeedHost: @MainActor (InstalledPlugin) -> GopeedExtensionHost?
    private let context: @MainActor (InstalledPlugin) -> PluginScriptContext
    public var timeout: TimeInterval = 60
    /// A daemon plugin's `add` (its runtime is the daemon engine's).
    public var daemonAdd: (@MainActor (InstalledPlugin, TaskRequest, [String: JSONValue]) async throws -> PluginResolution?)?

    /// - Parameters:
    ///   - gopeedHost: the extension host for a converted Gopeed extension (settings, web views, blobs).
    ///   - context: settings, storage and logging for a native plugin.
    public init(registry: PluginRegistry,
                gopeedHost: @escaping @MainActor (InstalledPlugin) -> GopeedExtensionHost?,
                context: @escaping @MainActor (InstalledPlugin) -> PluginScriptContext) {
        self.registry = registry
        self.gopeedHost = gopeedHost
        self.context = context
    }

    /// Plugins whose operation logic takes this URL, best match first (a URL pattern beats a scheme),
    /// then install order. Turned-off plugins are left out.
    public func candidates(for url: URL) -> [InstalledPlugin] {
        let scored = registry.enabledPlugins.enumerated().compactMap { offset, plugin -> (Int, Int, InstalledPlugin)? in
            guard Self.canResolve(plugin.manifest), let accepts = plugin.manifest.accepts else { return nil }
            let score = accepts.match(url)
            return score > 0 ? (score, offset, plugin) : nil
        }
        return scored.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }.map(\.2)
    }

    /// Plugins whose `accepts` take this input, with or without operation logic: what the new-task
    /// window lists besides the built-in engines.
    public func accepting(_ url: URL) -> [InstalledPlugin] {
        let scored = registry.enabledPlugins.enumerated().compactMap { offset, plugin -> (Int, Int, InstalledPlugin)? in
            guard let accepts = plugin.manifest.accepts,
                  plugin.manifest.operation != nil || plugin.manifest.engine != nil || plugin.manifest.runtime != nil
            else { return nil }
            let score = accepts.match(url)
            return score > 0 ? (score, offset, plugin) : nil
        }
        return scored.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }.map(\.2)
    }

    public static func canResolve(_ manifest: PluginManifest) -> Bool {
        if manifest.isGopeedCompat { return manifest.gopeed?.scripts.contains { $0.event == "onResolve" } ?? false }
        if manifest.type == .daemon {
            switch manifest.runtime?.env {
            case "js": return manifest.runtime?.entry != nil
            case "linux": return manifest.runtime?.`init` != nil
            default: return false
            }
        }
        guard let area = manifest.operation else { return false }
        return area.env == "js" && area.entry != nil
    }

    /// The first plugin that makes something of the input. A plugin's user-facing error (MessageError)
    /// is rethrown; on other failures the next plugin is tried, and the first failure is reported if
    /// none succeeds. Nil means no plugin took the input, so the caller downloads it as it is.
    ///
    /// `using` asks one plugin only (the user picked it). A plugin with an engine but no operation
    /// logic takes the input as it is: one file, on its engine, with the field values as options.
    public func resolve(_ request: TaskRequest, options: [String: JSONValue] = [:],
                        using chosen: InstalledPlugin? = nil) async throws -> PluginResolution? {
        if let chosen, !Self.canResolve(chosen.manifest) {
            guard chosen.manifest.engine != nil else { return nil }
            let file = ResolvedFile(name: FileNames.name(from: request.url) ?? "", request: request)
            return PluginResolution(plugin: chosen, resource: ResolvedResource(files: [file]),
                                    engines: [chosen.id], options: [options.isEmpty ? nil : options])
        }
        var failure: (plugin: InstalledPlugin, error: Error)?
        for plugin in chosen.map({ [$0] }) ?? candidates(for: request.rawURL ?? request.url) {
            do {
                let result: PluginResolution?
                if plugin.manifest.isGopeedCompat {
                    result = try await resolveGopeed(plugin, request)
                } else if plugin.manifest.type == .daemon {
                    result = try await daemonAdd?(plugin, request, options)
                } else {
                    result = try await resolveNative(plugin, request, options: options)
                }
                if let result, !result.resource.files.isEmpty { return result }
            } catch let error as UserFacingError {
                throw error
            } catch let error as PluginNeedsUser {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                registry.log(plugin.id, "resolve failed: \(error.localizedDescription)")
                if failure == nil { failure = (plugin, error) }
            }
        }
        if let failure {
            throw UserFacingError(Self.failureMessage(plugin: failure.plugin, error: failure.error))
        }
        return nil
    }

    public static func failureMessage(plugin: InstalledPlugin, error: Error) -> String {
        var detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.count > 200 { detail = String(detail.prefix(200)) + "…" }
        return detail.isEmpty ? "「\(plugin.manifest.name)」無法解析這個網址"
            : "「\(plugin.manifest.name)」無法解析這個網址：\(detail)"
    }

    // MARK: Gopeed

    private func resolveGopeed(_ plugin: InstalledPlugin, _ request: TaskRequest) async throws -> PluginResolution? {
        guard let host = gopeedHost(plugin), let gopeed = plugin.manifest.gopeed else { return nil }
        guard let resource = try await host.resolve(request, timeout: timeout) else { return nil }
        // A file the extension's own task scripts take goes to its engine; the rest (plain links,
        // magnets, playlists) to whichever engine fits.
        let engines = resource.files.map { file -> String? in
            gopeed.scripts(GopeedCompat.taskEvents, for: file.request).isEmpty ? nil : plugin.engineRef?.id
        }
        return PluginResolution(plugin: plugin, resource: resource, engines: engines,
                                options: Array(repeating: nil, count: resource.files.count))
    }

    // MARK: Native

    private func resolveNative(_ plugin: InstalledPlugin, _ request: TaskRequest,
                               options: [String: JSONValue]) async throws -> PluginResolution? {
        guard let area = plugin.manifest.operation else { return nil }
        let context = context(plugin)
        let runtime = PluginScripts.makeRuntime(context, area: area, name: "operation", timeout: timeout)
        defer { runtime.close() }
        let deadline = Date().addingTimeInterval(timeout)
        func left() throws -> TimeInterval {
            let t = deadline.timeIntervalSinceNow
            guard t > 0 else { throw JSRuntimeError.timeout }
            return t
        }
        do {
            return try await withTaskCancellationHandler {
                try await PluginScripts.load(runtime, context, area: area, timeout: try left())
                let input = (request.rawURL ?? request.url).absoluteString
                let opts = JSHostValue.object(options.compactMapValues { JSHostValue(json: $0) })
                let value = try await runtime.evaluate(
                    "__indium_resolve(\(JSHostValue.string(input).jsonString), \(opts.jsonString))", timeout: try left())
                return try Self.resolution(from: value, plugin: plugin, base: request)
            } onCancel: {
                runtime.close()
            }
        } catch {
            throw PluginScripts.userFacing(error)
        }
    }

    struct NativeResult: Decodable {
        struct Item: Decodable {
            struct Request: Decodable {
                var url: String
                var method: String?
                var headers: [String: String]?
                var body: String?
                /// "jar": the app attaches the plugin's login cookies when the file is downloaded.
                var cookies: String?
            }
            var name: String
            var path: String
            var size: Double?
            var request: Request
            var engine: String?
            var options: [String: JSONValue]?
        }
        var name: String?
        var tasks: [Item]?
        /// "login" or "settings": the user has to do that first (`indium.needsLogin` / `needsSettings`).
        var needs: String?
        var account: String?
        var message: String?
    }

    public static func resolution(from value: JSHostValue, plugin: InstalledPlugin, base: TaskRequest) throws -> PluginResolution? {
        if case .null = value { return nil }
        let result = try value.decode(NativeResult.self)
        if let needs = result.needs {
            throw PluginNeedsUser(pluginID: plugin.id, pluginName: plugin.manifest.name,
                                  kind: needs == "settings" ? .settings : .login(result.account), message: result.message)
        }
        var files: [ResolvedFile] = []
        var engines: [String?] = []
        var options: [[String: JSONValue]?] = []
        for item in result.tasks ?? [] {
            guard let url = URL(string: item.request.url, relativeTo: base.url)?.absoluteURL else {
                throw UserFacingError("插件回了一個無效的網址：\(item.request.url)")
            }
            var headers = item.request.headers ?? [:]
            let jar = item.request.cookies == TaskRequest.jar
            // With `cookies: "jar"` the app owns the Cookie header (plan section 9).
            if jar { headers = headers.filter { $0.key.lowercased() != "cookie" } }
            var request = TaskRequest(url: url, method: item.request.method ?? "GET", headers: headers,
                                      body: item.request.body, cookies: jar ? TaskRequest.jar : nil)
            request.rawURL = base.rawURL ?? base.url
            files.append(ResolvedFile(name: item.name, path: item.path, size: item.size.map { Int64($0) }, request: request))
            switch item.engine {
            case nil, TaskDescriptor.auto?: engines.append(nil)
            case TaskDescriptor.selfEngine?: engines.append(plugin.engineRef?.id)
            case let other?: engines.append(other)
            }
            options.append(item.options)
        }
        return PluginResolution(plugin: plugin, resource: ResolvedResource(name: result.name, files: files),
                                engines: engines, options: options)
    }
}
