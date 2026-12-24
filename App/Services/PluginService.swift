import Foundation
import DMApple
import DMCore
import DMCurl
import DMLinux
import DMMedia
import DMRuntime
import DMWasm

/// The app side of plugins (plan sections 4-6): one engine per enabled plugin with an engine area - a ScriptEngine (`js`) or WasmEngine (`wasm`) for plugins written for Indium - or
/// a DaemonEngine for a daemon plugin (its one runtime also answers its pages), or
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
    /// The operation logic behind the plugins' pages (`/api/...`) and their task proposals.
    private(set) var operationHost: OperationLogicHost!
    /// Web pages, and questions to the user, for all plugins' programs.
    let desk: ProgramDesk
    /// Plugin id -> the version whose operation logic may be running.
    private var operationVersions: [String: String] = [:]
    /// Plugin id -> the version its registered engine was made from.
    private var engineVersions: [String: String] = [:]
    /// Daemon plugins' runtimes, by plugin id.
    private var daemons: [String: DaemonRuntime] = [:]
    /// The Linux environment: one for the app, made when the first Linux plugin is turned on.
    private let linuxFolder: URL
    private var linux: LinuxEnvironment?
    /// libcurl behind the firewall: for requests with a proxy, a browser's fingerprint or any certificate.
    let curl: any HTTPTransport
    /// What plugins fetch, behind the firewall.
    let transport: any HTTPTransport
    /// The plugin's login data (its website data's cookies); set by the app model.
    var cookieJar: ((String) -> CookieJar?)?

    init(registry: PluginRegistry, coordinator: TaskCoordinator, store: TaskStore,
         blobs: GopeedBlobRegistry, webPages: PluginWebPages, linuxFolder: URL) {
        curl = CurlTransport.guarded(.init(systemProxy: { SystemProxy.address(for: $0) }))
        transport = ConnectionTransport(plain: FirewallTransport(URLSessionTransport.shared, byAddress: FirewallTunnelTransport()), special: curl)
        self.registry = registry
        self.linuxFolder = linuxFolder
        self.coordinator = coordinator
        self.store = store
        self.blobs = blobs
        self.webPages = webPages
        desk = ProgramDesk(coordinator: coordinator)
        desk.plugin = { [weak registry] in registry?.plugin($0) }
        operationHost = OperationLogicHost(context: { [unowned self] in self.context($0) })
        operationHost.desk = desk
        // The Task every Gopeed extension shares; which of them have a say is asked for each event.
        let gopeed = GopeedEngine(store: store, blobs: blobs) { [weak self] in
            self.map { service in registry.gopeedExtensions.compactMap(service.gopeedHost) } ?? []
        }
        gopeed.coordinator = coordinator
        gopeed.desk = desk
        coordinator.register(gopeed)
        // `indium.on('task', ...)`: a plugin's tasks as they change state.
        let events = PluginTaskEvents(store: store) { [weak self] id, payload in
            self?.operationHost.notify(id, "task", payload)
            (self?.daemons[id] as? DaemonEngine)?.notify("task", payload)
        }
        coordinator.onTaskChange = { [desk] in
            events.changed($0)
            desk.taskChanged($0)
        }
        registry.onChange = { [weak self] in
            self?.syncEngines()
            self?.onPluginsChanged?()
        }
    }

    /// After the installed or enabled plugins changed (the browsers refresh the scripts they let run).
    var onPluginsChanged: (() -> Void)?

    /// A plugin page's `/api/...` request: to the daemon's runtime, or to the operation logic.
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
        coordinator.declare(.gopeed(registry.gopeedExtensions))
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

    /// The user saved a plugin's settings: its interface and its engine hear of it, if they run and asked.
    /// A daemon is both, and hears of it once.
    func settingsChanged(_ id: String, _ change: SettingsChange) {
        guard let plugin = registry.plugin(id) else { return }
        operationHost.settingsChanged(plugin, change)
        if let ref = plugin.engineRef, coordinator.isRegistered(ref) { coordinator.engine(for: ref)?.settingsChanged(change) }
    }

    /// The app is in front again (see `LinuxEnvironment.resume`).
    func resumeLinux(afterSuspension: Bool) { linux?.resume(afterSuspension: afterSuspension) }

    /// The app was suspended: connections libcurl kept for reuse may be gone (docs/architecture-next.md, "reclaimed
    /// sockets").
    func forgetConnections() { CurlTransport.forgetConnections() }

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
                                       settings: { [weak registry] in registry?.settingValues(for: plugin.id) ?? [:] },
                                       logger: { [weak registry] level, line in
                                           Task { @MainActor in registry?.log(plugin.id, "[\(level.rawValue)] \(line)") }
                                       })
        engine.coordinator = coordinator
        engine.desk = desk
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
            engine.desk = desk
            engine.operations = operationHost
            return engine
        }
        guard let area = plugin.manifest.engine else { return nil }
        switch area.env {
        case "js":
            let engine = ScriptEngine(ref: ref, area: area, store: store) { [unowned self] in self.context(plugin) }
            engine.coordinator = coordinator
            engine.desk = desk
            return engine
        case "wasm":
            let engine = WasmEngine(ref: ref, area: area, store: store) { [unowned self] in self.context(plugin) }
            engine.coordinator = coordinator
            engine.desk = desk
            return engine
        default:
            return nil
        }
    }

    /// The user changed a plugin's rules. The runtimes read them from the registry's `LivePolicy`; a container has
    /// a table of its own.
    func firewallChanged(_ id: String) {
        guard let plugin = registry.plugin(id) else { return }
        (daemons[id] as? LinuxDaemonEngine)?.firewallChanged(plugin.userFirewall)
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
        let plugin = registry.plugin(plugin.id) ?? plugin
        return PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id),
                            storage: registry.storage(for: plugin.id), transport: transport, logger: logger(plugin),
                            cookieJar: cookieJar?(plugin.id),
                            cookieSnapshots: CookieSnapshots(directory: registry.stateFile("jar", for: plugin.id)),
                            policy: registry.policy(of: plugin.id), media: FFmpeg())
    }

    /// The firewall of a Gopeed task: that of the extension it came from and of those that take part in it, together.
    func gopeedRules(_ task: DownloadTask) -> FirewallRules {
        .shared(registry.gopeedExtensions.filter { plugin in
            plugin.id == task.source.pluginID
                || task.entries.contains { plugin.manifest.gopeed?.scripts(GopeedCompat.taskEvents, for: $0.request).isEmpty == false }
        }.map(\.firewall))
    }

    func gopeedHost(_ plugin: InstalledPlugin) -> GopeedExtensionHost? {
        guard let manifest = GopeedManifest(converted: plugin.manifest) else { return nil }
        return GopeedExtensionHost(
            directory: plugin.directory,
            manifest: manifest,
            settingOverrides: registry.settingValues(for: plugin.id).mapValues(\.any),
            storage: registry.storage(for: plugin.id),
            network: registry.policy(of: plugin.id).current,
            logger: logger(plugin),
            hostVersion: BuildFlavor.appVersion,
            transport: transport,
            blobs: blobs,
            media: FFmpeg(),
            webViews: webPages,
            // The plugin's own website data store, deleted on uninstall like a page's.
            webProfile: registry.webDataStoreID(for: plugin.id),
            plugin: plugin)
    }
}

/// What the app asks of a daemon plugin's runtime, in QuickJS or in the Linux environment.
@MainActor
protocol DaemonRuntime: AnyObject {
    func request(_ request: PluginHTTPRequest) async -> PluginHTTPResponse
    func shutDown()
}

extension DaemonEngine: DaemonRuntime {}
extension LinuxDaemonEngine: DaemonRuntime {}
