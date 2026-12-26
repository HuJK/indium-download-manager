import Foundation
import Observation
import UIKit
import WebKit
import DMApple
import DMMedia
import DMCore
import DMRuntime
#if HAS_BITTORRENT
import TorrentKit
#endif
#if HAS_ED2K
import Ed2kKit
#endif

enum AppTab: Hashable {
    case downloads, plugins, settings
}

/// `indium://install?list=...&id=...`: a plugin in a market list, by the list's URL.
struct MarketFocus: Hashable {
    let list: URL
    let pluginID: String
}

/// App-wide state and the actions the UI and plugins use.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let layout: StorageLayout
    let store: TaskStore
    /// Owns the task list: picks engines, starts and stops them (DMCore).
    let coordinator: TaskCoordinator
    let urlEngine: URLSessionEngine
    let webObjectEngine: WebObjectEngine
    /// HLS and DASH (plan section 11): segments as delegated transfers, joined when the app runs.
    let streamEngine: StreamEngine
    /// HTTP with a proxy, a browser's fingerprint or any certificate. Foreground only.
    let curlEngine: ForegroundHTTPEngine
    /// Web pages that moved into tasks and are recorded while they play (MSE recording).
    let recordings: RecordingEngine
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
    /// Pages plugins open (Gopeed runtime.webview) and what puts them on screen.
    let webPages: PluginWebPages
    private let webPagePresenter = WebPagePresenter()
    /// Pages plugins' programs open for themselves, and what those ask the user.
    let programPages = ProgramPages()
    let promptPresenter = PromptPresenter()
    let plugins: PluginRegistry
    /// Resolving links with plugins and the engines of task plugins.
    let pluginService: PluginService
    let markets: MarketService
    #if STORE_BUILD
    /// The unlocks, through In-App Purchase.
    let purchases = Purchases()
    #endif
    /// How much this edition lets the user download (user decision 2026-12-24): what they bought in the App
    /// Store build, no limits in the full one.
    var allowance: Allowance {
        #if STORE_BUILD
        purchases.allowance
        #else
        .unlimited
        #endif
    }
    let backgroundSessionIdentifier: String
    /// Delegated transfers (plan section 5) on a background URLSession of their own.
    let transfers: BackgroundTransferService
    /// Those, and the app's own for tasks that save on another disk.
    private let transfersByPlace: TransfersByPlace
    /// iOS 26's continued processing task for engines that stop with the app (plan section 12).
    let permits: BackgroundPermitService
    /// The downloads Live Activity.
    let liveActivity: LiveActivityService
    var liveActivityEnabled: Bool = true {
        didSet { liveActivity.isEnabled = liveActivityEnabled }
    }
    /// The downloads over other apps (Picture in Picture).
    let downloadsWindow = DownloadsWindow()
    let player = FilePlayer()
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
    var transferSessionIdentifier: String { backgroundSessionIdentifier.replacingOccurrences(of: ".downloads", with: ".transfers") }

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
    /// Whether the app is on screen (scene phase): new tasks are made only then.
    var isInForeground = true
    /// Whether the app was really suspended while in the background.
    @ObservationIgnored private let suspension = SuspensionWatch()
    /// The page that is open. Downloads opened from elsewhere are all of them, so that the new one is seen (WideView).
    var selectedTab: AppTab = .downloads { didSet { if selectedTab == .downloads { taskFilter = .all } } }
    /// Which tasks the list has on a wide screen.
    var taskFilter: TaskFilter = .all
    /// The pages open in the Downloads tab. On a wide screen the first is the task beside the list.
    var downloadsPath: [DownloadRoute] = []
    /// What was changed in a plug-in's settings beside their list, and not saved yet; by plug-in.
    var settingsDrafts: [String: [String: JSONValue]] = [:]
    /// The plugin a market page's install link asked for; the Plugins tab opens the market on it.
    var marketFocus: MarketFocus?
    #if !STORE_BUILD
    /// The Add Source window (Settings > Sources, or a directory page's link).
    var addingSource: AddSourceRequest?
    #endif
    /// The plugin whose UI is open full screen (one at a time).
    var runningPlugin: InstalledPlugin?
    /// Short message shown at the bottom of the screen.
    var banner: String?
    /// Whether tapping the banner does something (a script's `GM_notification` with `onclick`).
    private(set) var bannerTappable = false
    @ObservationIgnored private var bannerID = UUID()
    @ObservationIgnored private var bannerTap: (@MainActor () -> Void)?
    @ObservationIgnored private var bannerDone: (@MainActor (_ clicked: Bool) -> Void)?
    /// Each plugin's browser (RichWebview), kept while the app runs so tabs and page-only downloads
    /// survive closing the plugin's screen.
    @ObservationIgnored private var browsers: [String: RichBrowser] = [:]
    /// Userscripts' channels to the app (plan section 14).
    @ObservationIgnored let userscripts = UserscriptHub()
    /// One website data store object per plugin (its browser, login window and pages share it).
    @ObservationIgnored var webDataStores: [String: WKWebsiteDataStore] = [:]
    /// Each plugin's login data (its website data's cookies) for DMKit; see `cookieJar(for:)`.
    @ObservationIgnored var cookieJars: [String: CookieJar] = [:]
    /// Whether each account is signed in ("<plugin id>/<account id>"), read from the plugin's cookies.
    /// Missing: not read yet, or the plugin declared no `doneWhenCookie`.
    var accountStates: [String: Bool] = [:]
    /// The new-task window, when open, with the text it opened with.
    var newTask: NewTaskRequest?
    /// Windows asked for while one was open (`presentNewTask`), shown one after another.
    @ObservationIgnored private var queuedNewTasks: [NewTaskRequest] = []
    #if !STORE_BUILD
    /// A side-loaded userscript waiting for the user's yes (plan section 14).
    var userscriptInstall: UserscriptInstallRequest?
    @ObservationIgnored let userscriptInstaller = UserscriptInstaller()
    #endif

    /// How the app ended the last time, and what that changed.
    @ObservationIgnored let lastRun: RunWatch
    var crashNotice: CrashNotice?
    /// What the app has to say that belongs to no plug-in.
    let log: LogFile
    @ObservationIgnored let systemReports = SystemReports()

    private init() {
        // Before anything connects: downloads and torrents from last time start again below.
        Firewall.shared.apply(Self.savedFirewall(), fixed: BuildFlavor.current.fixedFirewallRules)
        let layout = StorageLayout.standard()
        self.layout = layout
        let place = layout.supportRoot.appendingPathComponent("Log", isDirectory: true)
        log = LogFile(place.appendingPathComponent("log.jsonl"))
        lastRun = RunWatch(folder: place, about: "Indium \(BuildFlavor.appVersion) \(BuildFlavor.current), iOS \(UIDevice.current.systemVersion)")
        do { try lastRun.begin() } catch { NSLog("[crash] nothing can be written down: \(error)") }
        let store = TaskStore(fileURL: layout.tasksFile)
        self.store = store
        let wanted = UserDefaults.standard.object(forKey: Self.maxConcurrentKey) as? Int ?? Self.defaultMaxConcurrent
        let coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: wanted)
        self.coordinator = coordinator
        maxConcurrent = wanted
        let files = UserDefaults.standard.object(forKey: Self.filesPerTaskKey) as? Int ?? Self.defaultFilesPerTask
        coordinator.filesPerTask = files
        filesPerTask = files
        Self.removePickedFiles()
        backgroundSessionIdentifier = (Bundle.main.bundleIdentifier ?? "org.hujk.indium") + ".downloads"
        transfers = BackgroundTransferService(
            ledger: TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers.json")),
            identifier: (Bundle.main.bundleIdentifier ?? "org.hujk.indium") + ".transfers", stagingDir: layout.stagingDir)
        permits = BackgroundPermitService(coordinator: coordinator)
        coordinator.backgroundPermits = permits
        liveActivity = LiveActivityService(store: store, coordinator: coordinator)
        urlEngine = URLSessionEngine(store: store, layout: layout, identifier: backgroundSessionIdentifier)
        webObjectEngine = WebObjectEngine(store: store, layout: layout)
        streamEngine = StreamEngine(store: store, tools: AppleStreamTools(media: FFmpeg()))
        streamEngine.coordinator = coordinator
        recordings = RecordingEngine(store: store, layout: layout, coordinator: coordinator)
        let plugins = PluginRegistry(
            layout: layout,
            builtinDirectory: Bundle.main.resourceURL?.appendingPathComponent("BuiltinPlugins"),
            preinstalled: Bundle.main.resourceURL.map {
                .init(directory: $0.appendingPathComponent("PreinstalledPlugins"), namespace: OfficialSource.store.id)
            },
            secrets: KeychainSecrets(service: (Bundle.main.bundleIdentifier ?? "org.hujk.indium") + ".plugin-secrets"),
            // These only declare their engine's settings: no engine, no plugin.
            excludedBuiltins: Set((BuildFlavor.hasBitTorrent ? [] : ["libtorrent"]) + (BuildFlavor.hasEd2k ? [] : ["ed2k"])))
        self.plugins = plugins
        let settled = Self.settle(lastRun, plugins, store, log)
        crashNotice = settled.notice
        certificates = CertificateStore { plugins.stateFile("certificates.json", for: $0) }
        let blobs = GopeedBlobRegistry(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginBlobs", isDirectory: true))
        self.blobs = blobs
        let webPages = PluginWebPages()
        self.webPages = webPages
        pluginService = PluginService(registry: plugins, coordinator: coordinator, store: store,
                                      blobs: blobs, webPages: webPages,
                                      linuxFolder: layout.supportRoot.appendingPathComponent("Linux", isDirectory: true))
        let direct = HTTPTransferService(ledger: TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers-outside.json")),
                                         transport: pluginService.curl) { [store] job in store.task(job.taskID).map(layout.staging) ?? layout.stagingDir }
        transfersByPlace = TransfersByPlace(own: transfers, outside: direct) { [store] in store.task($0)?.outside != nil }
        coordinator.transfers = transfersByPlace
        markets = MarketService(layout: layout, plugins: plugins)
        #if HAS_BITTORRENT
        do {
            Self.applyTorrentFirewall(plugins)
            torrentEngine = try TorrentEngine(store: store, layout: layout, options: Self.torrentOptions(plugins))
        } catch {
            NSLog("[torrent] cannot start libtorrent: \(error)")
            torrentEngine = nil
        }
        torrentEngine?.restore(without: settled.held)
        #endif
        #if HAS_ED2K
        Self.applyEd2kFirewall(plugins)
        ed2kEngine = Ed2kEngine(store: store, layout: layout, settings: Self.ed2kSettings(plugins))
        #endif
        curlEngine = ForegroundHTTPEngine(store: store, layout: layout, transport: pluginService.curl, ref: .libcurl)
        // Before a queued task could start.
        coordinator.maxConcurrent = concurrentDownloads
        #if STORE_BUILD
        purchases.onChange = { [weak self] in
            guard let self else { return }
            self.coordinator.maxConcurrent = self.concurrentDownloads
        }
        #endif
        urlEngine.transport = pluginService.curl
        coordinator.register(urlEngine)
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
        // Streams that were downloading: their segments may have gone on while the app was away.
        coordinator.restartRunning(engine: EngineRef.hls.id)
        webProxy.model = self
        // Pages a plugin opens itself use its browser's data store, so the same proxy.
        webPages.prepare = { [weak self] profile, store in
            guard let self, let plugin = self.plugins.plugins.first(where: { self.plugins.webDataStoreID(for: $0.id) == profile }) else { return }
            store.proxyConfigurations = self.dataStore(for: plugin.id).proxyConfigurations
        }
        webPages.trust = { [weak self] in self?.webProxy.credential(for: $0) }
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
        webPages.presenter = webPagePresenter
        programPages.model = self
        promptPresenter.model = self
        pluginService.desk.openPage = { [programPages] in try programPages.open($0) }
        pluginService.desk.prompter = promptPresenter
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
        liveActivity.systemShows = { [permits] in permits.isGranted }
        liveActivityEnabled = liveActivity.isEnabled
        permits.runsAnyway = { [downloadsWindow, player] in downloadsWindow.isOpen || player.keepsRunning }
        downloadsWindow.begin(self)
        player.model = self
        watchRun()
    }

    // MARK: Tasks

    func engine(for ref: EngineRef) -> DownloadEngine? { coordinator.engine(for: ref) }

    /// Engines that only run in the foreground stop when the app leaves it and pick up when it returns.
    func scenePhaseChanged(active: Bool) {
        isInForeground = active
        lastRun.onScreen(active)
        measureRates(showsDownloads)
        let suspended = active && suspension.enteredForeground()
        if !active { suspension.enteredBackground() }
        if suspended { socketsMayBeTakenBack() }
        if active { pluginService.resumeLinux(afterSuspension: suspended) } else { pluginService.saveLinux() }
        if active { coordinator.appWillEnterForeground() } else { coordinator.appDidEnterBackground() }
        // Before iOS suspends the app: what stays on the Lock Screen has to be true.
        if !active { liveActivity.refresh() }
        if active { pluginService.desk.enterForeground() }
        if active { downloadsWindow.appEnteredForeground() }
        #if STORE_BUILD
        if active { Task { await purchases.catchUp() } }
        #endif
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
        FFmpeg.socketsMayBeTakenBack()
        player.socketsMayBeTakenBack()
        pluginService.forgetConnections()
    }

    /// Whether the user can see how fast the downloads are.
    private var showsDownloads: Bool {
        isInForeground || downloadsWindow.isOpen
    }

    /// The Picture in Picture window opened or closed, or the player began or stopped to play. In the background the app
    /// goes on only while one of them does.
    func backgroundRunningChanged() {
        measureRates(showsDownloads)
        if permits.runsAnyway() { coordinator.backgroundPermitBegan() } else { coordinator.backgroundPermitEnded() }
    }

    /// Every second while one of them does. iOS may still suspend the app in between, when it hides the window (a
    /// locked screen): what that breaks is put right as soon as the app runs again.
    func runsOnInBackground() {
        guard !isInForeground, suspension.resumedInBackground() else { return }
        socketsMayBeTakenBack()
        pluginService.resumeLinux(afterSuspension: true)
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
        if let warning = markets.revocationMessage(plugin) { showBanner(L("\"\(plugin.manifest.name)\": \(warning)")) }
        runningPlugin = plugin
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

    /// Closes the running plugin. Its tasks keep going: they belong to the downloader.
    func exitPlugin(showDownloads: Bool) {
        runningPlugin = nil
        if showDownloads { selectedTab = .downloads }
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
        webDataStores[plugin.id] = nil
        cookieJars[plugin.id] = nil
        webProxy.forget(plugin.id)
        certificates.forget(plugin.id)
        accountStates = accountStates.filter { !$0.key.hasPrefix(plugin.id + "/") }
        do {
            if let storeID = try plugins.uninstall(plugin.id) {
                // A store still used by a web view cannot be removed: close the plugin's pages first
                // and give WebKit a moment to let go of them.
                webPages.closePages(profile: storeID)
                Task {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await WebDataStores.remove(storeID)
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
    /// magnet:?xt=..., ed2k://|file|...        the new-task window with the link filled in
    /// file:///.../x.torrent, x.emulecollection   a file opened with the app
    func handleOpenURL(_ url: URL) {
        if url.scheme?.lowercased() == "indium", url.host == "install" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let list = items.first(where: { $0.name == "list" })?.value.flatMap(URL.init(string:)),
                  ["https", "http"].contains(list.scheme?.lowercased() ?? ""),
                  let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty, id.count <= 200
            else { return }
            selectedTab = .plugins
            runningPlugin = nil
            newTask = nil
            marketFocus = MarketFocus(list: list, pluginID: id)
            return
        }
        if url.scheme?.lowercased() == "indium", url.host == "source" {
            #if STORE_BUILD
            showBanner(L("Indium SE can't add sources"))
            #else
            selectedTab = .settings
            runningPlugin = nil
            newTask = nil
            addingSource = AddSourceRequest(text: url.absoluteString)
            #endif
            return
        }
        switch url.scheme?.lowercased() {
        case "magnet":
            // Opened from another app: the new-task window, filled in; the user starts it.
            selectedTab = .downloads
            runningPlugin = nil
            newTask = NewTaskRequest(subject: .links(url.absoluteString))
            return
        case Ed2kLink.scheme:
            guard let link = Ed2kLink(url) else { return showBanner(L("Only ed2k file links can be downloaded")) }
            selectedTab = .downloads
            runningPlugin = nil
            newTask = NewTaskRequest(subject: .links(link.text))
            return
        case "file":
            openFile(url)
            return
        default:
            break
        }
        // Every `url=` item, in order (indium://add takes several: one line each).
        let targets = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .filter { $0.name == "url" }.compactMap { $0.value.flatMap { LinkText.url($0) } }
            .filter { ["http", "https", "magnet", Ed2kLink.scheme].contains($0.scheme?.lowercased() ?? "")
                || pluginSchemes.contains($0.scheme?.lowercased() ?? "") }
        guard url.scheme?.lowercased() == "indium", let target = targets.first
        else { return }
        switch url.host {
        case "add":
            selectedTab = .downloads
            runningPlugin = nil
            newTask = NewTaskRequest(subject: .links(targets.map(LinkText.text(of:)).joined(separator: "\n")))
        case "browse":
            let browsing = plugins.enabledPlugins.filter { $0.manifest.screen?.browser != nil }
            guard ["http", "https"].contains(target.scheme?.lowercased() ?? ""),
                  let plugin = browsing.first(where: { $0.id == OfficialSource.store.id + "/webdownload" }) ?? browsing.first else { return }
            newTask = nil
            browser(for: plugin).open(target)
            if runningPlugin?.id != plugin.id {
                runningPlugin = nil
                runningPlugin = plugin
            }
        default:
            break
        }
    }

    func showBanner(_ text: String) { showBanner(text, seconds: 2.5) }

    /// A banner that can be tapped (`onTap`) and says when it goes (`onDone`: tapped, or not).
    /// A newer banner replaces it.
    func showBanner(_ text: String, seconds: Double, onTap: (@MainActor () -> Void)? = nil,
                    onDone: (@MainActor (_ clicked: Bool) -> Void)? = nil) {
        let previous = bannerDone
        bannerDone = nil
        previous?(false)
        let id = UUID()
        bannerID = id
        banner = text
        bannerTap = onTap
        bannerTappable = onTap != nil
        bannerDone = onDone
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(min(max(seconds, 1), 60)))
            if self?.bannerID == id { self?.dismissBanner(clicked: false) }
        }
    }

    /// `onTap` first, then `onDone(true)`: a script hears `onclick` before `ondone` (as in Tampermonkey).
    /// The banner goes first, so what `onTap` shows (another banner) stays.
    func tapBanner() {
        let tap = bannerTap, done = bannerDone
        bannerDone = nil
        dismissBanner(clicked: true)
        tap?()
        done?(true)
    }

    private func dismissBanner(clicked: Bool) {
        let done = bannerDone
        bannerDone = nil
        bannerTap = nil
        bannerTappable = false
        banner = nil
        done?(clicked)
    }
}

extension AppModel {
    /// Opens the new-task window and waits until it closes; returns the tasks it added (none: the
    /// user cancelled).
    func askNewTask(_ request: NewTaskRequest) async -> [UUID] {
        var request = request
        return await withCheckedContinuation { (reply: CheckedContinuation<[UUID], Never>) in
            request.onClose = { reply.resume(returning: $0) }
            presentNewTask(request)
        }
    }

    /// Opens the new-task window, or queues the request while one is open: a page's download must
    /// not replace the window the user is filling in.
    func presentNewTask(_ request: NewTaskRequest) {
        withdrawGone()
        if newTask == nil { newTask = request } else { queuedNewTasks.append(request) }
    }

    /// Queued windows about something that is no more (a page that loads itself again and again asks
    /// each time) are not shown: as if the user had cancelled them.
    private func withdrawGone() {
        let gone = queuedNewTasks.filter(\.isGone)
        queuedNewTasks.removeAll(where: \.isGone)
        gone.forEach { $0.cancel() }
    }

    /// The window is closing.
    func newTaskClosed() { newTask = nil }

    /// The window is gone from the screen: the next queued one opens. Not before: a sheet that is still
    /// closing would take the next request over, and end it with its own.
    func openQueuedNewTask() {
        withdrawGone()
        guard newTask == nil, !queuedNewTasks.isEmpty else { return }
        newTask = queuedNewTasks.removeFirst()
    }
}
