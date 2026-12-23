import Foundation
import Observation
import UIKit
import WebKit
import DMApple
import DMCore
import DMRuntime
#if HAS_BITTORRENT
import TorrentKit
#endif

enum AppTab: Hashable {
    case downloads, plugins, settings
}

/// `indium://install?list=…&id=…`: a plugin in a market list, by the list's URL.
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
    let webKitEngine: WebKitEngine
    /// HLS and DASH (plan section 11): segments as delegated transfers, joined when the app runs.
    let streamEngine: StreamEngine
    /// Web pages that moved into tasks and are recorded while they play (MSE 錄製).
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
    /// The .torrent file last opened with the app, by the line that stands for it in the new-task window.
    @ObservationIgnored var openedTorrents: [URL: Data] = [:]
    let blobs: GopeedBlobRegistry
    /// Pages plugins open (Gopeed runtime.webview) and what puts them on screen.
    let webPages: PluginWebPages
    private let webPagePresenter = WebPagePresenter()
    let plugins: PluginRegistry
    /// Resolving links with plugins and the engines of task plugins.
    let pluginService: PluginService
    let markets: MarketService
    #if STORE_BUILD
    /// Tips through In-App Purchase; nothing is unlocked by them.
    let tipJar = TipJar()
    #endif
    let backgroundSessionIdentifier: String
    /// Delegated transfers (plan section 5) on a background URLSession of their own.
    let transfers: BackgroundTransferService
    /// iOS 26's continued processing task for engines that stop with the app (plan section 12).
    let permits: BackgroundPermitService
    /// The downloads Live Activity.
    let liveActivity: LiveActivityService
    var liveActivityEnabled: Bool = true {
        didSet { liveActivity.isEnabled = liveActivityEnabled }
    }
    /// 防火牆設定: the user's rules, after the build's fixed ones (`BuildFlavor.fixedFirewallRules`).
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
    /// 插件管理 (設定 → 插件): whether a search also finds plugins that are not installed, and whether they
    /// are listed without one (user decision 2026-12-22).
    static let searchesUninstalledKey = "searchesUninstalledPlugins"
    static let showsUninstalledKey = "showsUninstalledPlugins"
    var searchesUninstalled: Bool = UserDefaults.standard.object(forKey: AppModel.searchesUninstalledKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(searchesUninstalled, forKey: Self.searchesUninstalledKey) }
    }
    var showsUninstalled: Bool = UserDefaults.standard.bool(forKey: AppModel.showsUninstalledKey) {
        didSet { UserDefaults.standard.set(showsUninstalled, forKey: Self.showsUninstalledKey) }
    }
    /// How the browser tells a download from a page (設定 → 網頁下載的判斷; plan section 10).
    static let downloadGuessKey = "downloadGuess"
    var downloadGuess: DownloadGuess = UserDefaults.standard.data(forKey: AppModel.downloadGuessKey)
        .flatMap { try? JSONDecoder().decode(DownloadGuess.self, from: $0) } ?? DownloadGuess() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(downloadGuess), forKey: Self.downloadGuessKey) }
    }
    var transferSessionIdentifier: String { backgroundSessionIdentifier.replacingOccurrences(of: ".downloads", with: ".transfers") }

    /// How many tasks download at once (設定 → 同時下載數); 0 means no limit.
    static let maxConcurrentKey = "maxConcurrentDownloads"
    static let defaultMaxConcurrent = 5
    var maxConcurrent: Int = AppModel.defaultMaxConcurrent {
        didSet {
            coordinator.maxConcurrent = maxConcurrent
            UserDefaults.standard.set(maxConcurrent, forKey: Self.maxConcurrentKey)
        }
    }

    /// Speed of the running tasks (`rateText`), sampled once a second while the app is on screen.
    let meter = TransferMeter()
    @ObservationIgnored var rateTicker: Task<Void, Never>?
    /// Whether the app is on screen (scene phase): new tasks are made only then.
    var isInForeground = true
    var selectedTab: AppTab = .downloads
    /// The plugin a market page's install link asked for; the Plugins tab opens the market on it.
    var marketFocus: MarketFocus?
    #if !STORE_BUILD
    /// The 新增更新源 window (設定 → 更新源, or a directory page's link).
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

    private init() {
        // Before anything connects: downloads and torrents from last time start again below.
        Firewall.shared.apply(Self.savedFirewall(), fixed: BuildFlavor.current.fixedFirewallRules)
        let layout = StorageLayout.standard()
        self.layout = layout
        let store = TaskStore(fileURL: layout.tasksFile)
        self.store = store
        let saved = UserDefaults.standard.object(forKey: Self.maxConcurrentKey) as? Int
        let coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: saved ?? Self.defaultMaxConcurrent)
        self.coordinator = coordinator
        maxConcurrent = coordinator.maxConcurrent
        backgroundSessionIdentifier = (Bundle.main.bundleIdentifier ?? "org.hujk.indium") + ".downloads"
        transfers = BackgroundTransferService(
            ledger: TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers.json")),
            identifier: (Bundle.main.bundleIdentifier ?? "org.hujk.indium") + ".transfers", stagingDir: layout.stagingDir)
        coordinator.transfers = transfers
        permits = BackgroundPermitService(coordinator: coordinator)
        coordinator.backgroundPermits = permits
        liveActivity = LiveActivityService(store: store, coordinator: coordinator)
        urlEngine = URLSessionEngine(store: store, layout: layout, identifier: backgroundSessionIdentifier)
        webKitEngine = WebKitEngine(store: store, layout: layout)
        streamEngine = StreamEngine(store: store, tools: AppleStreamTools())
        streamEngine.coordinator = coordinator
        recordings = RecordingEngine(store: store, layout: layout, coordinator: coordinator)
        let plugins = PluginRegistry(
            layout: layout,
            builtinDirectory: Bundle.main.resourceURL?.appendingPathComponent("BuiltinPlugins"),
            secrets: KeychainSecrets(service: (Bundle.main.bundleIdentifier ?? "org.hujk.indium") + ".plugin-secrets"),
            // builtin/libtorrent only declares the BitTorrent engine's settings: no engine, no plugin.
            excludedBuiltins: BuildFlavor.hasBitTorrent ? [] : ["libtorrent"])
        self.plugins = plugins
        certificates = CertificateStore { plugins.stateFile("certificates.json", for: $0) }
        let blobs = GopeedBlobRegistry(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginBlobs", isDirectory: true))
        self.blobs = blobs
        let webPages = PluginWebPages()
        self.webPages = webPages
        pluginService = PluginService(registry: plugins, coordinator: coordinator, store: store,
                                      blobs: blobs, webPages: webPages,
                                      linuxFolder: layout.supportRoot.appendingPathComponent("Linux", isDirectory: true))
        markets = MarketService(layout: layout, plugins: plugins)
        #if HAS_BITTORRENT
        do {
            torrentEngine = try TorrentEngine(store: store, layout: layout, options: Self.torrentOptions(plugins))
        } catch {
            NSLog("[torrent] cannot start libtorrent: \(error)")
            torrentEngine = nil
        }
        torrentEngine?.restore()
        #endif
        coordinator.register(urlEngine)
        coordinator.register(webKitEngine)
        coordinator.register(streamEngine)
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
        if let torrentEngine { coordinator.register(torrentEngine) }
        #endif
        webPages.presenter = webPagePresenter
        // Login data (plan section 9): tasks with `cookies: "jar"` and plugin code with
        // `permissions.cookies` use the plugin's own website data, where its login window signs in.
        coordinator.cookieJar = { [weak self] id in self?.cookieJar(for: id) }
        pluginService.cookieJar = { [weak self] id in self?.cookieJar(for: id) }
        pluginService.operationHost.mine = { [weak self] plugin in self?.tasksSummary(of: plugin) ?? [] }
        pluginService.operationHost.create = { [weak self] proposal in
            guard let self else { throw UserFacingError("app 正在結束") }
            return try await self.createTask(proposal)
        }
        pluginService.operationHost.handle = { [weak self] plugin, action, id, args in
            guard let self else { throw UserFacingError("app 正在結束") }
            return try self.taskHandles.call(plugin, action: action, id: id, args: args)
        }
        // The plugin's RichWebview for its operation logic (plan section 10, point 8).
        pluginService.operationHost.browser = { [weak self] plugin, action, args in
            guard let self else { throw UserFacingError("app 正在結束") }
            return try await self.browser(for: plugin).perform(action, args)
        }
        pluginService.operationHost.takeRequest = { [weak self] plugin, ref in self?.browsers[plugin.id]?.takeRequest(ref) }
        #if HAS_BITTORRENT
        plugins.onSettingChange = { [weak self] id in
            if id == EngineRef.libtorrent.id { self?.torrentSettingsChanged() }
        }
        #endif
        // Task plugins' engines; their tasks that were running pick up again.
        pluginService.syncEngines()
        try? FileManager.default.createDirectory(at: layout.downloadsRoot, withIntermediateDirectories: true)
        // Tasks that were waiting for a slot when the app last ended.
        coordinator.pumpQueue()
        liveActivityEnabled = liveActivity.isEnabled
    }

    // MARK: Tasks

    func engine(for ref: EngineRef) -> DownloadEngine? { coordinator.engine(for: ref) }

    /// Engines that only run in the foreground stop when the app leaves it and pick up when it returns.
    func scenePhaseChanged(active: Bool) {
        isInForeground = active
        measureRates(active)
        if active { pluginService.resumeLinux() }
        if active { coordinator.appWillEnterForeground() } else { coordinator.appDidEnterBackground() }
    }

    /// New tasks need the user (plan section 7, 新任務一律經過使用者): in the background nothing new is
    /// made, only tasks that exist are updated.
    func requireForeground() throws {
        guard isInForeground else { throw UserFacingError("App 在背景，不能建立新任務；只能更新已有的任務") }
    }

    /// Adds a task and starts it right away.
    func addTask(_ task: DownloadTask) {
        coordinator.add(task)
        showBanner("已加入下載：\(task.title)")
    }

    /// A single task, or a group with one task per file.
    func addBatch(_ batch: TaskBatch) {
        guard !batch.tasks.isEmpty else { return }
        coordinator.add(batch)
        showBanner("已加入下載：\(batch.title)")
    }

    /// Creates tasks from a URL as the new-task window's 「自動」 does: the plugins whose `accepts`
    /// take it first, then the built-in engines (see NewTask.swift).
    func addURL(_ url: URL, source: TaskSource = TaskSource()) async throws {
        let plan = try await plan(url, engine: .auto)
        try await add(plan, origin: source.originURL ?? url)
    }

    /// Fetches a .torrent file (small) with the request's method and headers, which a resolver
    /// may have filled in (cookies, Referer).
    func fetchTorrentFile(_ request: TaskRequest) async throws -> Data {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if let body = request.body { urlRequest.httpBody = Data(body.utf8) }
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw UserFacingError("無法下載種子檔：HTTP \(http.statusCode)")
        }
        return data
    }

    func pause(_ id: UUID) { coordinator.pause(id) }

    func resume(_ id: UUID) { coordinator.resume(id) }

    func delete(_ id: UUID, deleteFiles: Bool) { coordinator.delete(id, deleteFiles: deleteFiles) }

    func pauseGroup(_ id: UUID) { coordinator.pauseGroup(id) }

    func resumeGroup(_ id: UUID) { coordinator.resumeGroup(id) }

    func deleteGroup(_ id: UUID, deleteFiles: Bool) { coordinator.deleteGroup(id, deleteFiles: deleteFiles) }

    // MARK: Plugins

    /// Opens the plugin. One its market pulled still runs, with a warning (user decision 2026-12-21).
    func run(_ plugin: InstalledPlugin) {
        if let warning = markets.revocationMessage(plugin) { showBanner("「\(plugin.manifest.name)」\(warning)") }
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
            showBanner("已移除插件：\(plugin.manifest.name)")
        } catch {
            showBanner(error.localizedDescription)
        }
    }

    // MARK: Misc

    /// indium://add?url=<encoded URL>     the new-task window with the link filled in (magnet: links too;
    ///                                     several url= items give one line each)
    /// indium://browse?url=<encoded URL>  open the page in the built-in browser
    /// indium://install?list=<signed list URL>&id=<plugin id>
    ///                                     a directory page's 「安裝」: 插件管理 with that plugin on top
    ///                                     (only sources already added; the user taps 安裝)
    /// indium://source?url=<encoded address>    a directory page's 「加入更新源」: the 新增更新源 window, filled
    ///                                     in (full build); the user looks and adds it
    /// magnet:?xt=...                          the new-task window with the link filled in
    /// file:///.../x.torrent                   .torrent opened with the app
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
            showBanner("App Store 版不能新增更新源")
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
            newTask = NewTaskRequest(text: url.absoluteString)
            return
        case "file" where url.pathExtension.lowercased() == "torrent":
            openTorrentFile(url)
            return
        default:
            break
        }
        // Every `url=` item, in order (indium://add takes several: one line each).
        let targets = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .filter { $0.name == "url" }.compactMap { $0.value.flatMap(URL.init(string:)) }
            .filter { ["http", "https", "magnet"].contains($0.scheme?.lowercased() ?? "")
                || pluginSchemes.contains($0.scheme?.lowercased() ?? "") }
        guard url.scheme?.lowercased() == "indium", let target = targets.first
        else { return }
        switch url.host {
        case "add":
            selectedTab = .downloads
            runningPlugin = nil
            newTask = NewTaskRequest(text: targets.map(\.absoluteString).joined(separator: "\n"))
        case "browse":
            guard target.scheme?.lowercased() != "magnet", let plugin = plugins.plugin("builtin/webdownload") else { return }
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

    private func openTorrentFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard BuildFlavor.hasBitTorrent else { return showBanner(BuildFlavor.bitTorrentUnavailable.localizedDescription) }
        do {
            // The file may be gone once the window is answered (an inbox copy, another app's folder).
            let name = FileNames.sanitize(url.lastPathComponent, fallback: "torrent.torrent")
            guard let line = URL(string: "file:///opened/\(UUID().uuidString)/")?.appendingPathComponent(name) else { return }
            openedTorrents = [line: try Data(contentsOf: url)]
            // Like a magnet link: the new-task window, filled in; the user starts it.
            selectedTab = .downloads
            runningPlugin = nil
            newTask = NewTaskRequest(text: line.absoluteString, prepared: [line.absoluteString: NewTaskLine(TaskRequest(url: line))])
        } catch {
            showBanner(error.localizedDescription)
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

/// Opens the new-task window, optionally filled in (`indium://add`, a magnet link from another app,
/// a download in a plugin's browser that the user confirms).
struct NewTaskRequest: Identifiable {
    let id = UUID()
    var text = ""
    /// What a browser saw for these lines (cookies, Referer, suggested name), keyed by the line.
    var prepared: [String: NewTaskLine] = [:]
    var source: TaskSource?
    /// A plugin's files (`tasks.create`): shown as they are, engines chosen.
    var proposal: PluginResolution?
    /// The task name the window starts with (a plugin's `title`); nil: the file's.
    var title: String?
    /// A daemon's `tasks.create`: the files become one folder task on one engine, with a handle.
    var single: SingleTaskProposal?
    /// Runs once when the window closes (`askNewTask` waits for it).
    var onClose: (@MainActor () -> Void)?
    /// A page's download the proxy holds until the user answers (its line is `text`).
    var held: HeldResponse?
}

extension AppModel {
    /// Opens the new-task window and waits until it closes; returns the tasks it added (none: the
    /// user cancelled).
    func askNewTask(_ request: NewTaskRequest) async -> [UUID] {
        let before = Set(store.tasks.map(\.id))
        var request = request
        let closed = request.onClose
        return await withCheckedContinuation { (reply: CheckedContinuation<[UUID], Never>) in
            final class Once { var done = false }
            let once = Once()
            request.onClose = { [weak self] in
                closed?()
                guard !once.done else { return }
                once.done = true
                reply.resume(returning: self?.store.tasks.map(\.id).filter { !before.contains($0) } ?? [])
            }
            presentNewTask(request)
        }
    }

    /// Opens the new-task window, or queues the request while one is open: a page's download must
    /// not replace the window the user is filling in.
    func presentNewTask(_ request: NewTaskRequest) {
        if newTask == nil { newTask = request } else { queuedNewTasks.append(request) }
    }

    /// The window closed: the next queued one opens once the sheet is gone.
    func newTaskClosed() {
        newTask = nil
        guard !queuedNewTasks.isEmpty else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard newTask == nil, !queuedNewTasks.isEmpty else { return }
            newTask = queuedNewTasks.removeFirst()
        }
    }
}
