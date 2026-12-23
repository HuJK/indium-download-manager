import Foundation
import DMApple
import DMCore
import DMLinux
import DMRuntime
import DMWasm

/// The app side of plugins (plan sections 4–6): the operation logic that turns a link into tasks,
/// and one engine per enabled plugin with an engine area — a GopeedEngine for converted Gopeed
/// extensions, a ScriptEngine (`js`) or WasmEngine (`wasm`) for plugins written for Indium — or
/// a DaemonEngine for a daemon plugin (its one runtime also takes lines and answers its pages), or
/// a LinuxDaemonEngine for a daemon plugin in the Linux environment (its own container).
/// Kept in step with the registry: installing, removing or turning a plugin on or off registers or
/// removes its engine.
@MainActor
final class PluginService {
    private let registry: PluginRegistry
    private let coordinator: TaskCoordinator
    private let store: TaskStore
    private let blobs: GopeedBlobRegistry
    private let webPages: PluginWebPages
    private(set) var operations: PluginOperations!
    /// The operation logic behind the plugins' pages (`/api/…`) and their task proposals.
    private(set) var operationHost: OperationLogicHost!
    /// Plugin id → the version whose operation logic may be running.
    private var operationVersions: [String: String] = [:]
    /// Plugin id → the version its registered engine was made from.
    private var engineVersions: [String: String] = [:]
    /// Daemon plugins' runtimes, by plugin id.
    private var daemons: [String: DaemonRuntime] = [:]
    /// The Linux environment: one for the app, made when the first Linux plugin is turned on.
    private let linuxFolder: URL
    private var linux: LinuxEnvironment?
    /// What plugins fetch, behind the firewall.
    private let transport = FirewallTransport(URLSessionTransport.shared, byAddress: FirewallTunnelTransport())
    /// The plugin's login data (its website data's cookies); set by the app model.
    var cookieJar: ((String) -> CookieJar?)?

    init(registry: PluginRegistry, coordinator: TaskCoordinator, store: TaskStore,
         blobs: GopeedBlobRegistry, webPages: PluginWebPages, linuxFolder: URL) {
        self.registry = registry
        self.linuxFolder = linuxFolder
        self.coordinator = coordinator
        self.store = store
        self.blobs = blobs
        self.webPages = webPages
        operations = PluginOperations(registry: registry,
                                      gopeedHost: { [unowned self] in self.gopeedHost($0) },
                                      context: { [unowned self] in self.context($0) })
        operationHost = OperationLogicHost(context: { [unowned self] in self.context($0) })
        operations.daemonAdd = { [weak self] plugin, request, options in
            guard let daemon = self?.daemons[plugin.id] else { throw UserFacingError("「\(plugin.manifest.name)」沒有在執行") }
            return try await daemon.add(request, options: options)
        }
        // `indium.on('task', …)`: a plugin's tasks as they change state.
        let events = PluginTaskEvents(store: store) { [weak self] id, payload in
            self?.operationHost.notify(id, "task", payload)
            (self?.daemons[id] as? DaemonEngine)?.notify("task", payload)
        }
        coordinator.onTaskChange = { events.changed($0) }
        registry.onChange = { [weak self] in
            self?.syncEngines()
            self?.onPluginsChanged?()
        }
    }

    /// After the installed or enabled plugins changed (the browsers refresh the scripts they let run).
    var onPluginsChanged: (() -> Void)?

    func candidates(for url: URL) -> [InstalledPlugin] { operations.candidates(for: url) }

    func resolve(_ request: TaskRequest, options: [String: JSONValue] = [:],
                 using plugin: InstalledPlugin? = nil) async throws -> PluginResolution? {
        try await operations.resolve(request, options: options, using: plugin)
    }

    /// A plugin page's `/api/…` request: to the daemon's runtime, or to the operation logic.
    func request(_ plugin: InstalledPlugin, _ request: PluginHTTPRequest) async -> PluginHTTPResponse {
        if plugin.manifest.type == .daemon {
            guard let daemon = daemons[plugin.id] else {
                return PluginHTTPResponse(status: 503, headers: ["content-type": "text/plain; charset=utf-8"],
                                          body: Data("this plugin is turned off".utf8))
            }
            return await daemon.request(request)
        }
        return await operationHost.request(plugin, request)
    }

    /// The Gopeed identity ("author@name") of a plugin, to release its blob URLs on uninstall.
    func gopeedIdentity(of plugin: InstalledPlugin) -> String? { plugin.manifest.gopeed?.identity }

    // MARK: Engines

    /// Registers an engine for each enabled plugin with an engine area and removes the others.
    /// Tasks of an engine registered now that were running when the app last ended start again.
    func syncEngines() {
        // Operation logic of a plugin that was turned off, removed, pulled or updated ends.
        let active = Dictionary(registry.enabledPlugins.map { ($0.id, $0.manifest.version) }, uniquingKeysWith: { a, _ in a })
        for (id, version) in operationVersions where active[id] != version { operationHost.stop(id) }
        operationVersions = active
        let wanted = Dictionary(registry.enabledPlugins.compactMap { plugin -> (String, InstalledPlugin)? in
            plugin.engineRef == nil ? nil : (plugin.id, plugin)
        }, uniquingKeysWith: { a, _ in a })
        for id in engineVersions.keys where wanted[id] == nil {
            daemons.removeValue(forKey: id)?.shutDown()
            coordinator.unregister(id)
            engineVersions[id] = nil
        }
        for (id, plugin) in wanted where engineVersions[id] != plugin.manifest.version {
            guard let declaration = EngineDeclaration.plugin(plugin), let engine = makeEngine(plugin) else { continue }
            daemons.removeValue(forKey: id)?.shutDown()
            if let daemon = engine as? DaemonRuntime { daemons[id] = daemon }
            coordinator.register(engine, declaration: declaration)
            engineVersions[id] = plugin.manifest.version
            coordinator.restartRunning(engine: id)
        }
    }

    /// The app is in front again (see `LinuxEnvironment.resume`).
    func resumeLinux() { linux?.resume() }

    private func makeLinuxEngine(_ plugin: InstalledPlugin, ref: EngineRef) -> DownloadEngine? {
        guard LinuxBackend.isAvailable else { return nil }
        let environment: LinuxEnvironment
        if let linux {
            environment = linux
        } else {
            environment = LinuxEnvironment(folder: linuxFolder)
            linux = environment
        }
        let engine = LinuxDaemonEngine(plugin: plugin, ref: ref, store: store, environment: environment,
                                       stateFolder: registry.stateFile("data", for: plugin.id).deletingLastPathComponent(),
                                       logger: { [weak registry] level, line in
                                           Task { @MainActor in registry?.log(plugin.id, "[\(level.rawValue)] \(line)") }
                                       })
        engine.coordinator = coordinator
        return engine
    }

    private func makeEngine(_ plugin: InstalledPlugin) -> DownloadEngine? {
        guard let ref = plugin.engineRef else { return nil }
        if plugin.manifest.type == .daemon {
            if plugin.manifest.runtime?.env == "linux" { return makeLinuxEngine(plugin, ref: ref) }
            guard plugin.manifest.runtime?.env == "js" else { return nil }
            let engine = DaemonEngine(plugin: plugin, ref: ref, store: store,
                                      dataFolder: registry.stateFile("data", for: plugin.id)) { [unowned self] in self.context(plugin) }
            engine.coordinator = coordinator
            engine.operations = operationHost
            return engine
        }
        guard let area = plugin.manifest.engine else { return nil }
        if plugin.manifest.isGopeedCompat {
            let engine = GopeedEngine(ref: ref, store: store, blobs: blobs,
                                      log: { [weak registry] line in registry?.log(plugin.id, line) },
                                      makeHost: { [weak self] in self?.gopeedHost(plugin) })
            engine.coordinator = coordinator
            return engine
        }
        switch area.env {
        case "js":
            let engine = ScriptEngine(ref: ref, area: area, store: store) { [unowned self] in self.context(plugin) }
            engine.coordinator = coordinator
            return engine
        case "wasm":
            let engine = WasmEngine(ref: ref, area: area, store: store) { [unowned self] in self.context(plugin) }
            engine.coordinator = coordinator
            return engine
        default:
            return nil
        }
    }

    // MARK: Runtimes

    private func logger(_ plugin: InstalledPlugin) -> PluginLogger {
        let id = plugin.id
        return { [weak registry] level, message in
            NSLog("[\(id)] \(level.rawValue): \(message)")
            let line = "\(level.rawValue): \(message)"
            Task { @MainActor in registry?.log(id, line) }
        }
    }

    func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id),
                            storage: registry.storage(for: plugin.id), transport: transport, logger: logger(plugin),
                            cookieJar: cookieJar?(plugin.id),
                            cookieSnapshots: CookieSnapshots(directory: registry.stateFile("jar", for: plugin.id)))
    }

    func gopeedHost(_ plugin: InstalledPlugin) -> GopeedExtensionHost? {
        guard let manifest = GopeedManifest(converted: plugin.manifest) else { return nil }
        return GopeedExtensionHost(
            directory: plugin.directory,
            manifest: manifest,
            settingOverrides: registry.settingValues(for: plugin.id).mapValues(\.any),
            storage: registry.storage(for: plugin.id),
            network: plugin.networkPolicy,
            logger: logger(plugin),
            hostVersion: BuildFlavor.appVersion,
            transport: transport,
            blobs: blobs,
            muxer: AVFoundationMuxer(),
            webViews: webPages,
            // The plugin's own website data store, deleted on uninstall like a page's.
            webProfile: registry.webDataStoreID(for: plugin.id))
    }
}

/// What the app asks of a daemon plugin's runtime, in QuickJS or in the Linux environment.
@MainActor
protocol DaemonRuntime: AnyObject {
    func add(_ request: TaskRequest, options: [String: JSONValue]) async throws -> PluginResolution?
    func request(_ request: PluginHTTPRequest) async -> PluginHTTPResponse
    func shutDown()
}

extension DaemonEngine: DaemonRuntime {}
extension LinuxDaemonEngine: DaemonRuntime {}
