import Foundation
import Observation
import DMCore
import DMRuntime
import DMWeb
#if HAS_BITTORRENT
import TorrentKit
#endif
#if HAS_ED2K
import Ed2kKit
#endif

/// `indium://install?list=...&id=...`: a plugin in a market list, by the list's URL.
struct MarketFocus: Hashable {
    let list: URL
    let pluginID: String
}

/// The app without its windows: the tasks, the plugins, their browsers, the settings. What is open where is its `shell`'s.
@MainActor
@Observable
final class AppModel {
    let platform: any Platform
    /// Who has the windows; set by the app once this is made.
    @ObservationIgnored var shell: (any Shell)!
    var web: any WebEngine { platform.web }

    let layout: StorageLayout
    let store: TaskStore
    /// Owns the task list: picks engines, starts and stops them (DMCore).
    let coordinator: TaskCoordinator
    let fileEngine: any WebFileEngine
    let webObjectEngine: WebObjectEngine
    /// HLS and DASH (plan section 11): segments as delegated transfers, joined when the app runs.
    let streamEngine: StreamEngine
    /// HTTP with a proxy, a browser's fingerprint or any certificate. Foreground only.
    let curlEngine: ForegroundHTTPEngine
    /// Web pages that moved into tasks and are recorded while they play (MSE recording).
    let recordings: RecordingEngine
    /// A page an engine shows; who draws the app may show it another way (`showEnginePage`).
    var enginePage: EnginePage?
    @ObservationIgnored var onEnginePage: ((EnginePage) -> Void)?
    private func showEnginePage(_ page: EnginePage) { if let onEnginePage { onEnginePage(page) } else { enginePage = page } }
    /// The web area's local proxy (plan section 10): sniffing and taking downloads over.
    let webProxy = WebProxyService()
    /// Certificates the user accepted in the plugins' browsers.
    let certificates: CertificateStore
    #if HAS_BITTORRENT
    /// BitTorrent (libtorrent), full build only. Foreground only. Nil if libtorrent could not start a session.
    let torrentEngine: TorrentEngine?
    /// Applies changed settings of `builtin/libtorrent` once typing pauses.
    @ObservationIgnored var torrentSettingsTask: Task<Void, Never>?
    #endif
    #if HAS_ED2K
    /// ed2k and Kad (njMule's engine), full build only. Foreground only; it runs while there are tasks for it.
    let ed2kEngine: Ed2kEngine
    #endif
    let blobs: GopeedBlobRegistry
    /// Pages plugins open (Gopeed runtime.webview); the app sets what puts them on screen.
    let webPages: PluginWebPages
    /// Pages plugins' programs open for themselves.
    let programPages = ProgramPages()
    let plugins: PluginRegistry
    /// Resolving links with plugins and the engines of task plugins.
    let pluginService: PluginService
    let markets: MarketService
    /// How much this edition lets the user download (user decision 2026-12-24): what they bought in the App
    /// Store build, no limits in the full one.
    var allowance: Allowance { platform.allowance }
    /// Delegated transfers (plan section 5).
    let transfers: any TransferService
    /// Those, and the app's own for tasks that save on another disk.
    private let transfersByPlace: TransfersByPlace
    @ObservationIgnored private(set) var player: (any FilePlaying)!
    /// Firewall settings: the user's rules, after the build's fixed ones (`BuildFlavor.fixedFirewallRules`).
    static let firewallKey = "firewallRules"
    var firewall: FirewallRules = AppModel.savedFirewall() {
        didSet {
            guard firewall != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(firewall), forKey: Self.firewallKey)
            Firewall.shared.apply(firewall, fixed: BuildFlavor.current.fixedFirewallRules)
            webProxy.rulesChanged()
        }
    }

    private static func savedFirewall() -> FirewallRules {
        guard let data = UserDefaults.standard.data(forKey: firewallKey) else { return FirewallRules() }
        do {
            return try JSONDecoder().decode(FirewallRules.self, from: data)
        } catch {
            NSLog("[firewall] the saved rules cannot be read: \(error)")
            return FirewallRules()
        }
    }
    /// Manage Plug-ins (Settings > Plug-ins): whether a search also finds plugins that are not installed, and whether they
    /// are listed without one (user decision 2026-12-22).
    static let searchesUninstalledKey = "searchesUninstalledPlugins"
    static let showsUninstalledKey = "showsUninstalledPlugins"
    var searchesUninstalled: Bool = UserDefaults.standard.object(forKey: AppModel.searchesUninstalledKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(searchesUninstalled, forKey: Self.searchesUninstalledKey) }
    }
    var showsUninstalled: Bool = UserDefaults.standard.bool(forKey: AppModel.showsUninstalledKey) {
        didSet { UserDefaults.standard.set(showsUninstalled, forKey: Self.showsUninstalledKey) }
    }
    /// How many tasks the user wants to download at once (Settings > Simultaneous Downloads); 0 means no limit. Kept as chosen
    /// even where less is unlocked: `concurrentDownloads` is what applies.
    static let maxConcurrentKey = "maxConcurrentDownloads"
    static let defaultMaxConcurrent = 5
    var maxConcurrent: Int = AppModel.defaultMaxConcurrent {
        didSet {
            coordinator.maxConcurrent = concurrentDownloads
            UserDefaults.standard.set(maxConcurrent, forKey: Self.maxConcurrentKey)
        }
    }
    var concurrentDownloads: Int { allowance.concurrent(wanted: maxConcurrent) }

    /// How many files of one task download at once; 0 means no limit (user decision 2026-12-24).
    static let filesPerTaskKey = "filesPerTask"
    static let defaultFilesPerTask = 16
    var filesPerTask: Int = AppModel.defaultFilesPerTask {
        didSet {
            coordinator.filesPerTask = filesPerTask
            UserDefaults.standard.set(filesPerTask, forKey: Self.filesPerTaskKey)
        }
    }

    /// Speed of the running tasks (`rateText`), sampled once a second while the app is on screen.
    let meter = TransferMeter()
    @ObservationIgnored var rateTicker: Task<Void, Never>?
    /// Whether the user sees the app: new tasks are made only then.
    var isInForeground: Bool { shell?.isInForeground ?? true }
    /// Each plugin's browser (RichWebview), kept while the app runs so tabs and page-only downloads
    /// survive closing the plugin's screen.
    @ObservationIgnored private var browsers: [String: RichBrowser] = [:]
    /// Userscripts' channels to the app (plan section 14).
    @ObservationIgnored let userscripts = UserscriptHub()
    /// One set of website data per plugin (its browser, login window and pages share it).
    @ObservationIgnored var webProfiles: [String: any WebProfile] = [:]
    /// Each plugin's login data (its website data's cookies) for DMKit; see `cookieJar(for:)`.
    @ObservationIgnored var cookieJars: [String: CookieJar] = [:]
    /// Whether each account is signed in ("<plugin id>/<account id>"), read from the plugin's cookies.
    /// Missing: not read yet, or the plugin declared no `doneWhenCookie`.
    var accountStates: [String: Bool] = [:]
    #if !STORE_BUILD
    @ObservationIgnored let userscriptInstaller = UserscriptInstaller()
    #endif

    /// How the app ended the last time.
    @ObservationIgnored let lastRun: RunWatch
    var notice: AppNotice?
    /// What the app has to say that belongs to no plug-in.
    let log: LogFile

    init(_ platform: any Platform) {
        self.platform = platform
        // Before anything connects: downloads and torrents from last time start again below.
        Firewall.shared.apply(Self.savedFirewall(), fixed: BuildFlavor.current.fixedFirewallRules)
        let layout = platform.layout
        self.layout = layout
        let place = layout.supportRoot.appendingPathComponent("Log", isDirectory: true)
        log = LogFile(place.appendingPathComponent("log.jsonl"))
        lastRun = RunWatch(folder: place, about: "Indium \(BuildFlavor.versionText) \(BuildFlavor.current), \(platform.systemName)", engines: BuildFlavor.engines)
        do { try lastRun.begin() } catch { NSLog("[crash] nothing can be written down: \(error)") }
        let store = TaskStore(fileURL: layout.tasksFile)
        self.store = store
        let wanted = UserDefaults.standard.object(forKey: Self.maxConcurrentKey) as? Int ?? Self.defaultMaxConcurrent
        let coordinator = TaskCoordinator(store: store, layout: layout, declarations: BuildFlavor.engines, maxConcurrent: wanted)
        self.coordinator = coordinator
        maxConcurrent = wanted
        let files = UserDefaults.standard.object(forKey: Self.filesPerTaskKey) as? Int ?? Self.defaultFilesPerTask
        coordinator.filesPerTask = files
        filesPerTask = files
        Self.removePickedFiles()
        transfers = platform.transfers(TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers.json")), layout)
        fileEngine = platform.files(store, layout)
        webObjectEngine = WebObjectEngine(store: store, layout: layout)
        streamEngine = StreamEngine(store: store, tools: platform.streamTools)
        streamEngine.coordinator = coordinator
        recordings = RecordingEngine(store: store, layout: layout, coordinator: coordinator)
        let plugins = PluginRegistry(
            layout: layout,
            builtinDirectory: platform.resources?.appendingPathComponent("BuiltinPlugins"),
            preinstalled: platform.resources.map {
                .init(directory: $0.appendingPathComponent("PreinstalledPlugins"), namespace: OfficialSource.store.id)
            },
            secrets: platform.secrets,
            // The built-in ones are the settings of engines: no engine, no plug-in.
            engines: Set(BuildFlavor.engines.map(\.ref.id)))
        self.plugins = plugins
        let settled = Self.settle(lastRun, plugins, store, log)
        notice = settled.notice
        certificates = CertificateStore { plugins.stateFile("certificates.json", for: $0) }
        let blobs = GopeedBlobRegistry(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginBlobs", isDirectory: true))
        self.blobs = blobs
        let webPages = PluginWebPages(platform.web)
        self.webPages = webPages
        pluginService = PluginService(platform, registry: plugins, coordinator: coordinator, store: store,
                                      blobs: blobs, webPages: webPages,
                                      linuxFolder: layout.supportRoot.appendingPathComponent("Linux", isDirectory: true))
        let direct = HTTPTransferService(ledger: TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers-outside.json")),
                                         transport: platform.curl) { [store] job in store.task(job.taskID).map(layout.staging) ?? layout.stagingDir }
        transfersByPlace = TransfersByPlace(own: transfers, outside: direct) { [store] in store.task($0)?.outside != nil }
        coordinator.transfers = transfersByPlace
        #if canImport(Darwin)
        markets = MarketService(layout: layout, plugins: plugins)
        #else
        // Foundation's own is not the app's HTTP there.
        markets = MarketService(layout: layout, plugins: plugins, transport: platform.http)
        #endif
        #if HAS_BITTORRENT
        do {
            Self.applyTorrentFirewall(plugins)
            torrentEngine = try TorrentEngine(store: store, layout: layout, options: Self.torrentOptions(plugins))
        } catch {
            NSLog("[torrent] cannot start libtorrent: \(error)")
            torrentEngine = nil
            coordinator.register(.libtorrent, failed: error)
        }
        torrentEngine?.restore(without: settled.held)
        #endif
        #if HAS_ED2K
        Self.applyEd2kFirewall(plugins)
        ed2kEngine = Ed2kEngine(store: store, layout: layout, settings: Self.ed2kSettings(plugins))
        #endif
        curlEngine = ForegroundHTTPEngine(store: store, layout: layout, transport: platform.curl, ref: .libcurl)
        // Before a queued task could start.
        coordinator.maxConcurrent = concurrentDownloads
        platform.allowanceChanged = { [weak self] in
            guard let self else { return }
            self.coordinator.maxConcurrent = self.concurrentDownloads
        }
        coordinator.register(fileEngine)
        coordinator.register(curlEngine)
        coordinator.register(webObjectEngine)
        coordinator.register(streamEngine)
        #if HAS_ED2K
        ed2kEngine.onBroken = { [plugins] why in plugins.log(EngineRef.ed2k.id, LogLine(by: .app, level: .error, why)) }
        coordinator.register(ed2kEngine)
        ed2kEngine.restore()
        coordinator.restartRunning(engine: EngineRef.ed2k.id, ownOnly: true)
        #endif
        coordinator.register(recordings)
        recordings.show = { [weak self] page in self?.showEnginePage(page) }
        // Streams that were downloading: their segments may have gone on while the app was away.
        coordinator.restartRunning(engine: EngineRef.hls.id)
        webProxy.model = self
        // Pages a plugin opens itself use its browser's data store, so the same proxy.
        webPages.prepare = { [weak self] profile, store in
            guard let self, let plugin = self.plugins.plugins.first(where: { self.plugins.webDataStoreID(for: $0.id) == profile }) else { return }
            store.route = self.webProfile(for: plugin.id).route
        }
        webPages.trust = { [weak self] in self?.webProxy.trusts($0) }
        #if !STORE_BUILD
        userscriptInstaller.model = self
        #endif
        webProxy.start()
        pluginService.onPluginsChanged = { [weak self] in
            self?.browsers.values.forEach { $0.refreshAttachedScripts() }
        }
        userscripts.model = self
        #if HAS_BITTORRENT
        if let torrentEngine {
            coordinator.register(torrentEngine)
            // `restore` did the others.
            coordinator.restartRunning(engine: EngineRef.libtorrent.id, ownOnly: true)
        }
        #endif
        programPages.model = self
        pluginService.desk.openPage = { [programPages] in try programPages.open($0) }
        pluginService.desk.isForeground = { [weak self] in self?.isInForeground == true }
        // Login data (plan section 9): tasks with `cookies: "jar"` and plugin code with
        // `permissions.cookies` use the plugin's own website data, where its login window signs in.
        coordinator.cookieJar = { [weak self] id in self?.cookieJar(for: id) }
        #if HAS_BITTORRENT
        torrentEngine?.fetchTorrent = { [weak self] request, policy in
            guard let self else { throw UserFacingError(L("The app is closing")) }
            return try await self.fetchTorrentFile(request, within: policy)
        }
        #endif
        // A subtask is held to the rules of the plugin whose task asked for it: its engine's, else the one that
        // proposed the task.
        coordinator.pluginRules = { [weak self] task in
            guard let self else { return [] }
            if task.engine == .gopeed { return [self.pluginService.gopeedRules(task)] }
            guard let id = task.engine.id.hasPrefix("builtin/") ? task.source.pluginID : task.engine.id else { return [] }
            return self.plugins.plugin(id).map { [$0.firewall] } ?? []
        }
        pluginService.cookieJar = { [weak self] id in self?.cookieJar(for: id) }
        pluginService.operationHost.mine = { [weak self] plugin in self?.tasksSummary(of: plugin) ?? [] }
        pluginService.operationHost.create = { [weak self] proposal in
            guard let self else { throw UserFacingError(L("The app is closing")) }
            return try await self.createTask(proposal)
        }
        pluginService.operationHost.handle = { [weak self] plugin, action, id, args in
            guard let self else { throw UserFacingError(L("The app is closing")) }
            return try self.taskHandles.call(plugin, action: action, id: id, args: args)
        }
        // The plugin's RichWebview for its operation logic (plan section 10, point 8).
        pluginService.operationHost.browser = { [weak self] plugin, action, args in
            guard let self else { throw UserFacingError(L("The app is closing")) }
            return try await self.browser(for: plugin).perform(action, args)
        }
        pluginService.operationHost.takeRequest = { [weak self] plugin, ref in try self?.browsers[plugin.id]?.takeRequest(ref) }
        plugins.onSettingChange = { [weak self] id, change in
            #if HAS_BITTORRENT
            if id == EngineRef.libtorrent.id { self?.torrentSettingsChanged() }
            #endif
            #if HAS_ED2K
            if id == EngineRef.ed2k.id { self.map { $0.ed2kEngine.apply(Self.ed2kSettings($0.plugins)) } }
            #endif
            self?.pluginService.settingsChanged(id, change)
        }
        plugins.onFirewallChange = { [weak self] id in
            #if HAS_BITTORRENT
            if id == EngineRef.libtorrent.id { self.map { Self.applyTorrentFirewall($0.plugins) } }
            #endif
            #if HAS_ED2K
            if id == EngineRef.ed2k.id { self.map { Self.applyEd2kFirewall($0.plugins) } }
            #endif
            self?.pluginService.firewallChanged(id)
            self?.coordinator.pluginRulesChanged()
            self?.webProxy.rulesChanged()
        }
        coordinator.restartRunning(engine: EngineRef.gopeed.id)
        // Task plugins' engines; their tasks that were running pick up again.
        pluginService.syncEngines()
        try? FileManager.default.createDirectory(at: layout.downloadsRoot, withIntermediateDirectories: true)
        // Tasks that were waiting for a slot when the app last ended.
        coordinator.pumpQueue()
        Records.shared.onTrouble = { [weak self] why in Task { @MainActor in self?.notice = AppNotice(what: .unsaved(why)) } }
        player = platform.makePlayer(self)
        lastRun.onScreen(true)
    }

    // MARK: Tasks

    func engine(for ref: EngineRef) -> DownloadEngine? { coordinator.engine(for: ref) }

    /// What an engine declares for the user, a plug-in in its manifest and any other in its declaration.
    func fields(_ place: PluginFieldPlace, of engine: EngineRef) -> [PluginField] {
        if let plugin = plugins.plugin(engine.id) { return plugin.manifest.fields(place) }
        let declared = coordinator.selector.declaration(for: engine.id)
        switch place {
        case .taskOptions: return declared?.taskOptions ?? []
        case .taskInfo: return declared?.taskInfo ?? []
        case .settings, .newTask: return []
        }
    }

    /// The fields of a task the user can use now, and what its engine says of it.
    func options(of task: DownloadTask) -> [(field: PluginField, isEnabled: Bool)] { task.usable(fields(.taskOptions, of: task.engine)) }
    func info(of task: DownloadTask) -> [(field: PluginField, value: JSONValue)] { task.info(fields(.taskInfo, of: task.engine), live: store.liveProgress[task.id]) }

    /// The user uses one of them.
    func use(_ field: PluginField, _ value: JSONValue, of task: UUID) {
        var value = value
        if field.kind == .number, let number = value.numberValue {
            // The user is still writing.
            if let min = field.min, number < min { return }
            value = .number(field.fitting(number))
        }
        coordinator.update(task, field.kind == .action ? .action(field.name) : .options([field.name: value]))
    }

    /// The user sees the app: at its start, and again whenever they come back to it.
    /// - Parameter afterSuspension: the system had stopped the app meanwhile.
    func cameBack(afterSuspension: Bool = false) {
        lastRun.onScreen(true)
        if afterSuspension { socketsMayBeTakenBack() }
        pluginService.resumeLinux(afterSuspension: afterSuspension)
        coordinator.appWillEnterForeground()
        pluginService.desk.enterForeground()
        webProxy.cameBack()
    }

    /// The app is not on screen any more, and may be stopped at any time.
    func left() {
        lastRun.onScreen(false)
        pluginService.saveLinux()
        coordinator.appDidEnterBackground()
    }

    /// The app, or the device, slept while nobody looked.
    func wokeUp() {
        socketsMayBeTakenBack()
        coordinator.reconnect()
        pluginService.resumeLinux(afterSuspension: true)
    }

    /// iOS may take a suspended app's sockets back (docs/architecture-next.md, "reclaimed sockets"). The libraries' sockets
    /// that listen or receive UDP are put back the next time each library waits for them; libcurl makes new
    /// connections; Linux is done in `resumeLinux`. Only after a real suspension: leaving for a moment changes nothing.
    private func socketsMayBeTakenBack() {
        #if HAS_BITTORRENT
        TorrentSession.socketsMayBeTakenBack()
        #endif
        #if HAS_ED2K
        Ed2kEngine.socketsMayBeTakenBack()
        #endif
        platform.socketsMayBeTakenBack()
        player.socketsMayBeTakenBack()
    }

    /// New tasks need the user (plan section 7, new tasks always go through the user): in the background nothing new is
    /// made, only tasks that exist are updated.
    func requireForeground() throws {
        guard isInForeground else { throw UserFacingError(L("The app is in the background, so no new task can be made; existing tasks can still be updated")) }
    }

    /// Fetches a .torrent file (small) with the request's method and headers, which a resolver
    /// may have filled in (cookies, Referer).
    func fetchTorrentFile(_ request: TaskRequest, within policy: NetworkPolicy = .allowAll) async throws -> Data {
        let sent = HTTPRequest(url: request.url, method: request.method, headers: request.headers.map { HTTPHeader($0.key, $0.value) },
                               body: request.body.map { Data($0.utf8) }, policy: policy)
        let (response, _) = try await pluginService.transport.send(sent)
        guard response.status < 400 else {
            response.body.cancel()
            throw UserFacingError(L("Couldn't download the torrent file: HTTP \(response.status)"))
        }
        return try await response.body.collect(limit: 64 << 20)
    }

    func pause(_ id: UUID) { coordinator.pause(id) }

    func resume(_ id: UUID) { coordinator.resume(id) }

    func delete(_ id: UUID, deleteFiles: Bool) { coordinator.delete(id, deleteFiles: deleteFiles) }

    // MARK: Plugins

    /// Opens the plugin. One its market pulled still runs, with a warning (user decision 2026-12-21).
    func run(_ plugin: InstalledPlugin) {
        if let warning = markets.revocationMessage(plugin) { showBanner(L("\"\(plugin.manifest.name)\": \(warning)"), about: plugin.id) }
        shell.show(plugin)
    }

    /// The plugin's browser, made on first use.
    /// The plugin's browser if it has been opened since launch (the proxy asks; it never makes one).
    func existingBrowser(for pluginID: String) -> RichBrowser? { browsers[pluginID] }

    /// Browsers running any of these script plugins make their user scripts again (new values for
    /// `GM_getValue`, plan section 14).
    func refreshBrowsers(running scriptIDs: Set<String>) {
        for browser in browsers.values where scriptIDs.contains(where: browser.runs) {
            browser.refreshAttachedScripts()
        }
    }

    func browser(for plugin: InstalledPlugin) -> RichBrowser {
        // A view may hold the plugin from before the user changed its login mode: the registry's is current.
        let plugin = plugins.plugin(plugin.id) ?? plugin
        if let existing = browsers[plugin.id], existing.plugin.manifest == plugin.manifest { return existing }
        browsers[plugin.id]?.closeAll()
        let browser = RichBrowser(plugin: plugin, model: self)
        browsers[plugin.id] = browser
        return browser
    }

    /// The user's switch. Turned off, its task handles go (plan section 7).
    func setEnabled(_ plugin: InstalledPlugin, _ on: Bool) {
        if !on { coordinator.releaseHandles(of: plugin.id) }
        plugins.setEnabled(plugin.id, on)
    }

    func uninstall(_ plugin: InstalledPlugin) {
        coordinator.releaseHandles(of: plugin.id)
        if let identity = pluginService.gopeedIdentity(of: plugin) { blobs.release(owner: identity) }
        if let browser = browsers.removeValue(forKey: plugin.id) {
            browser.closeAll()
            browser.taskTabs.forEach { $0.program?.close(by: "page") }
            try? FileManager.default.removeItem(at: plugins.stateFile("browser.json", for: plugin.id))
        }
        webProfiles[plugin.id] = nil
        cookieJars[plugin.id] = nil
        webProxy.forget(plugin.id)
        certificates.forget(plugin.id)
        accountStates = accountStates.filter { !$0.key.hasPrefix(plugin.id + "/") }
        do {
            if let storeID = try plugins.uninstall(plugin.id) {
                // Data still used by a page cannot be removed: close the plugin's pages first
                // and give the engine a moment to let go of them.
                webPages.closePages(profile: storeID)
                Task { [web] in
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await web.removeProfile(storeID)
                }
            }
            showBanner(L("Plug-in removed: \(plugin.manifest.name)"))
        } catch {
            showBanner(error.localizedDescription)
        }
    }

    // MARK: Misc

    /// indium://add?url=<encoded URL>     the new-task window with the link filled in (magnet: links too;
    ///                                     several url= items give one line each)
    /// indium://browse?url=<encoded URL>  open the page in a plug-in's browser (Web Downloads, if it is there)
    /// indium://install?list=<signed list URL>&id=<plugin id>
    ///                                     a directory page's "Install": Manage Plug-ins with that plugin on top
    ///                                     (only sources already added; the user taps "Install")
    /// indium://source?url=<encoded address>    a directory page's "Add Source": the Add Source window, filled
    ///                                     in (full build); the user looks and adds it
    /// file:///...                          a file opened with the app
    /// any other (project.yml says which the app gets)   the new-task window with the link filled in
    func handleOpenURL(_ url: URL) {
        if url.scheme?.lowercased() == "indium", url.host == "install" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let list = items.first(where: { $0.name == "list" })?.value.flatMap(URL.init(string:)),
                  ["https", "http"].contains(list.scheme?.lowercased() ?? ""),
                  let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty, id.count <= 200
            else { return }
            return shell.showPlugins(MarketFocus(list: list, pluginID: id))
        }
        if url.scheme?.lowercased() == "indium", url.host == "source" {
            #if STORE_BUILD
            showBanner(L("Indium SE can't add sources"))
            #else
            shell.showSources(adding: AddSourceRequest(text: url.absoluteString))
            #endif
            return
        }
        if url.isFileURL { return openFile(url) }
        // Any other link the system gives the app.
        guard url.scheme?.lowercased() == "indium" else { return askForLinks(LinkText.text(of: url)) }
        // Every `url=` item, in order (indium://add takes several: one line each).
        let targets = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .filter { $0.name == "url" }.compactMap { $0.value.flatMap { LinkText.url($0) } }
        guard let target = targets.first else { return }
        switch url.host {
        case "add":
            askForLinks(targets.map(LinkText.text(of:)).joined(separator: "\n"))
        case "browse":
            let browsing = plugins.enabledPlugins.filter { $0.manifest.screen?.browser != nil }
            guard ["http", "https"].contains(target.scheme?.lowercased() ?? ""),
                  let plugin = browsing.first(where: { $0.id == OfficialSource.store.id + "/webdownload" }) ?? browsing.first else { return }
            shell.overlay(for: nil).newTask = nil
            browser(for: plugin).open(target)
            shell.show(plugin)
        default:
            break
        }
    }

    /// Opened from another app: the new-task window, filled in instead of whatever it had; the user starts it.
    private func askForLinks(_ text: String) {
        shell.showDownloads()
        shell.overlayInFront(for: nil).newTask = NewTaskRequest(subject: .links(text))
    }

    /// - Parameter about: the plug-in it concerns: it is said where the user has that open.
    func showBanner(_ text: String, about pluginID: String? = nil) { shell.overlay(for: pluginID).say(text) }

    /// A message that can be tapped (`onTap`) and says when it goes (`onDone`: tapped, or not).
    func showBanner(_ text: String, about pluginID: String? = nil, seconds: Double, onTap: (@MainActor () -> Void)? = nil, onDone: (@MainActor (_ clicked: Bool) -> Void)? = nil) {
        shell.overlay(for: pluginID).say(text, seconds: seconds, onTap: onTap, onDone: onDone)
    }

    // MARK: The new-task window

    /// Opens the new-task window and waits until it closes; returns the tasks it added (none: the user cancelled).
    func askNewTask(_ request: NewTaskRequest) async -> [UUID] {
        var request = request
        return await withCheckedContinuation { (reply: CheckedContinuation<[UUID], Never>) in
            // The first answer counts: a plug-in's window that goes answers for the form in it, which closes a moment later.
            var waiting: CheckedContinuation? = reply
            request.onClose = {
                waiting?.resume(returning: $0)
                waiting = nil
            }
            presentNewTask(request)
        }
    }

    /// Opens the new-task window where the request comes from, after those that are open there.
    func presentNewTask(_ request: NewTaskRequest) { shell.overlayInFront(for: request.source?.pluginID).present(request) }
}
