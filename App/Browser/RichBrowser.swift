import UIKit
import WebKit
import DMCore
import DMApple
import DMRuntime
#if !STORE_BUILD
import DMMarket
#endif

/// A plugin's browser, drawn by the app (RichWebview, plan section 10 point 8): tabs, address bar,
/// back and forward. The plugin only declares it (`operation.browser`), its scripts and how
/// downloads in its pages are handled. One per plugin, kept while the app runs; the tabs are
/// saved in the plugin's state and come back after a relaunch.
/// A plugin whose screen is one website (`pages` with `url`, the external WebView of plan section 0)
/// uses the same class with `isSingle`: the first tab is the page, others are only its popups.
@MainActor
@Observable
final class RichBrowser {
    /// Its plugin; only the login mode changes while the browser lives (`AppModel.setCookieCustody`).
    private(set) var plugin: InstalledPlugin
    private(set) var tabs: [BrowserTab] = [] { didSet { holdProgram() } }
    private(set) var activeID: UUID?
    /// Downloads handed on from this browser since it opened (the badge on the downloads button).
    var capturedCount = 0
    /// A download the user has to confirm here (blob:, data:, POST: only this page has them).
    var confirmation: DownloadConfirmation?
    /// The browser is on screen (a confirmation can only be asked then).
    var isPresented = false
    /// Text on the plugin's toolbar buttons (`indium.browser.setBadge`).
    var badges: [String: String] = [:]
    /// The toolbar panel that is open (the user's tap or `indium.browser.openPanel`).
    var panel: PluginToolbarItem?
    /// MSE recording (`indium.browser.record`), as it was left the last time; nil: nobody has said.
    private(set) var recordsMedia: Bool?
    /// The plug-in hears of a video before it goes full screen (`indium.browser.detect`); nil: nobody has said.
    private(set) var detectsFullscreen: Bool?
    @ObservationIgnored private(set) lazy var videos = FullscreenHook(self)
    @ObservationIgnored private(set) lazy var mediaSources = MediaSourceHook(model: model) { [weak self] webView in
        self?.tab(of: webView)
    }
    /// Tabs a task owns now: not on screen and out of the user's reach. The operation logic and the scripts in
    /// their pages work with them as before, until the task lets go (`taskEnded`).
    @ObservationIgnored private(set) var taskTabs: [BrowserTab] = [] { didSet { holdProgram() } }
    /// Bumped by `indium.browser.present()`: the plugin's screen shows the browser.
    var presentRequests = 0
    /// Downloads waiting for the operation logic's answer, by the code it was given.
    @ObservationIgnored var requestRefs: [String: PluginRequestRef] = [:]
    /// Told when a `tasks.create` took the request of that code.
    @ObservationIgnored var whenTaken: [String: () -> Void] = [:]
    /// What the user set in the new-task window for a download only the page can make, until WebKit
    /// hands it over as a `WKDownload` (by its URL).
    /// Responses the background route gives back, by URL key, until when (`stash`).
    @ObservationIgnored var givenBack: [String: (given: GivenBack, until: Date)] = [:]
    /// Files only a page can make, until WebKit makes the download: the task that waits for it.
    @ObservationIgnored var pageDownloads: [(tab: UUID, url: URL?, task: UUID)] = []
    /// What the proxy sniffed in each tab, newest last (plan section 10, sniffing).
    @ObservationIgnored var sniffed: [UUID: [SniffedRequest]] = [:]
    @ObservationIgnored private var hold: InterfaceHold?
    /// The last event sent: the next one waits for it to be queued.
    @ObservationIgnored var eventChain: Task<Void, Never>?

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored let dataStore: WKWebsiteDataStore
    @ObservationIgnored var userAgent: String?
    @ObservationIgnored private let userScripts: [WKUserScript]
    /// Bumped when the scripts that run change, so the "Userscripts" menu redraws.
    private(set) var scriptsVersion = 0
    /// Random names of the page-world channels (`UserscriptChannel`), one per script while the app runs.
    @ObservationIgnored private var channelNames: [String: String] = [:]

    init(plugin: InstalledPlugin, model: AppModel) {
        self.plugin = plugin
        self.model = model
        dataStore = model.dataStore(for: plugin.id)
        userScripts = BrowserScripts.userScripts(for: plugin)
        restore()
    }

    var active: BrowserTab? { tabs.first { $0.id == activeID } }
    var web: WebPermissions { plugin.manifest.screen?.permissions.web ?? WebPermissions() }

    /// One website instead of a browser: no address bar, no tabs, no attached scripts.
    var isSingle: Bool { plugin.manifest.website != nil }
    /// The single page is showing a window it opened (a sign-in or payment popup).
    var popup: BrowserTab? { isSingle && activeID != tabs.first?.id ? active : nil }

    var homeURL: URL {
        plugin.manifest.website?.url ?? URL(string: plugin.manifest.screen?.browser?.home ?? "") ?? URL(string: "about:blank")!
    }

    // MARK: Tabs

    func makeConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.applicationNameForUserAgent = Self.safariUserAgentSuffix
        // As in Safari: a video stays in the page when the page says so (`playsinline`).
        config.allowsInlineMediaPlayback = true
        let controller = BrowserContentController()
        if hasOperationLogic {
            // `host.post` for the plugin's scripts: `message` events (plan section 10, point 3).
            HostPost.listen(on: controller, in: BrowserScripts.world(for: plugin)) { [weak self] webView, data, url, mainFrame in
                guard let self, let tab = tab(of: webView) else { return }
                send("message", ["tab": info(tab), "data": data, "url": url.map { .string($0.absoluteString) } ?? .null, "mainFrame": .bool(mainFrame)])
                tab.program?.onEvent?(.message(data, url: url, mainFrame: mainFrame))
            }
        }
        addUserScripts(to: controller)
        config.userContentController = controller
        return config
    }

    /// MSE recording, or the detection of full screen, on or off. It has to be there before the page's own scripts, so the
    /// page on screen loads again; other tabs have it from their next load on.
    func setRecordsMedia(_ on: Bool) { set(\.recordsMedia, on) }
    func setDetectsFullscreen(_ on: Bool) { set(\.detectsFullscreen, on) }

    private func set(_ key: ReferenceWritableKeyPath<RichBrowser, Bool?>, _ on: Bool) {
        let isNew = on != (self[keyPath: key] ?? false)
        self[keyPath: key] = on
        save()
        guard isNew else { return }
        refreshAttachedScripts()
        active?.webView?.reload()
    }

    // MARK: A tab moves into a task

    /// `record` of a page that is a program's: that one page only, from its next load on.
    func record(_ tab: BrowserTab, on: Bool, added: [WKUserScript], in webView: WKWebView) {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        addUserScripts(to: controller, recordsMedia: on)
        added.forEach(controller.addUserScript)
    }

    /// The plugin's program is there as long as a tab is, a task's too.
    private func holdProgram() {
        if tabs.isEmpty, taskTabs.isEmpty {
            hold?.end()
            hold = nil
        } else if hold == nil { hold = model?.pluginService.operationHost.hold(plugin) }
    }

    /// The tab a web view belongs to, a task's too.
    func tab(of webView: WKWebView?) -> BrowserTab? { (tabs + taskTabs).first { $0.webView === webView } }

    /// The task was made and owns the page, with its web view as it is: it decides how long the page lives.
    /// Ownership is moved, never copied (`TaskHandle`): the user does not see the page here any more. The
    /// operation logic and the scripts go on working with it, but can neither close it nor hand it over again.
    func handOver(_ tab: BrowserTab) {
        guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: i)
        taskTabs.append(tab)
        tab.isHandedOver = true
        send("tabTransferred", ["tab": info(tab)])
        // One website's screen is never without its page.
        if isSingle, i == 0 { open() }
        if activeID == tab.id || active == nil {
            let next = tab.opener.flatMap { o in tabs.first { $0.id == o.id } } ?? (tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)])
            activeID = nil
            if let next { activate(next) }
        }
        save()
    }

    /// The task is over: its page closes.
    func taskEnded(_ tab: BrowserTab) {
        guard taskTabs.contains(where: { $0 === tab }) else { return }
        send("tabClosed", ["tab": info(tab), "by": .string(CloseReason.task.rawValue)])
        model?.userscripts.tabClosed(tab, webView: tab.webView)
        taskTabs.removeAll { $0 === tab }
        sniffed[tab.id] = nil
    }

    /// The plugin's own scripts, `host.post`, then the script plugins that are on (plan section 14).
    private func addUserScripts(to controller: WKUserContentController, recordsMedia: Bool? = nil) {
        let asks = recordsMedia ?? self.recordsMedia ?? false, detects = recordsMedia == nil && detectsFullscreen == true
        if asks || detects {
            if let controller = controller as? BrowserContentController, !controller.hearsMediaSources {
                controller.hearsMediaSources = true
                mediaSources.listen(on: controller)
            }
            controller.addUserScript(mediaSources.script(asks: asks, keeps: detects))
        }
        if web.sniffs("fullscreen") {
            if let controller = controller as? BrowserContentController, !controller.hearsVideos {
                controller.hearsVideos = true
                videos.listen(on: controller)
            }
            controller.addUserScript(videos.script(asks: detects, media: mediaSources.name))
        }
        // Before the plug-in's own scripts, which use it from their first line.
        if hasOperationLogic {
            controller.addUserScript(HostPost.script(in: BrowserScripts.world(for: plugin)))
        }
        userScripts.forEach(controller.addUserScript)
        for script in attachableScripts where isOn(script) {
            let plugin = script.plugin
            var channel: BrowserScripts.Channel?
            if plugin.manifest.userscript != nil, BrowserScripts.needsChannel(plugin), let model {
                // `GM_*` through the app: a handler in the script's world, added once per controller.
                // Never removed and added again: pages that hold the old one would lose their channel.
                let world = BrowserScripts.world(for: plugin)
                let name = world == .page ? channelName(for: plugin.id) : UserscriptChannel.isolatedName
                if let controller = controller as? BrowserContentController,
                   controller.channels.insert(plugin.id).inserted {
                    controller.addScriptMessageHandler(UserscriptChannel(browser: self, scriptID: plugin.id),
                                                       contentWorld: world, name: name)
                }
                channel = BrowserScripts.Channel(name: name, values: UserscriptRules.snapshot(of: model.plugins.storage(for: plugin.id)))
            }
            BrowserScripts.userScripts(for: plugin, channel: channel).forEach(controller.addUserScript)
        }
    }

    /// A page-world channel's name: random, so the page cannot call it (it only sees the name if the
    /// script gives it away).
    private func channelName(for scriptID: String) -> String {
        if let name = channelNames[scriptID] { return name }
        let name = "indium" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.prefix(8)
        channelNames[scriptID] = name
        return name
    }

    /// Whether a script plugin is on in this browser.
    func runs(_ scriptID: String) -> Bool { attachableScripts.contains { $0.id == scriptID && isOn($0) } }

    /// Runs a `@run-at context-menu` script once on the active tab's page (the "Userscripts" menu). Its
    /// channel is the one `addUserScripts` put in the tab's controller when the script was turned on.
    func runMenuScript(_ script: AttachableScript) {
        guard isOn(script), let webView = active?.webView else { return }
        let plugin = script.plugin
        var channel: BrowserScripts.Channel?
        if plugin.manifest.userscript != nil, BrowserScripts.needsChannel(plugin), let model {
            let world = BrowserScripts.world(for: plugin)
            channel = BrowserScripts.Channel(name: world == .page ? channelName(for: plugin.id) : UserscriptChannel.isolatedName,
                                             values: UserscriptRules.snapshot(of: model.plugins.storage(for: plugin.id)))
        }
        guard let source = BrowserScripts.menuSource(for: plugin, channel: channel) else { return }
        webView.evaluateJavaScript(source, in: nil, in: BrowserScripts.world(for: plugin)) { _ in }
    }

    /// Menu commands came or went (`GM_registerMenuCommand`): the "Userscripts" menu redraws.
    func scriptsChanged() { scriptsVersion += 1 }

    // MARK: Script plugins (plan section 14, userscript compatibility)

    /// The enabled script plugins this browser lets run (`browser.attach`), on or off.
    var attachableScripts: [AttachableScript] {
        guard let model, plugin.manifest.screen?.browser?.attach != nil else { return [] }
        return ScriptAttachment.available(for: plugin, among: model.plugins.enabledPlugins,
                                          isRevoked: { model.plugins.isRevoked($0) })
    }

    /// The user's choice for one script in this browser; nil when they have not chosen.
    func choice(for script: AttachableScript) -> Bool? {
        model?.plugins.preference(ScriptAttachment.choiceKey(script.id), for: plugin.id)?.boolValue
    }

    func isOn(_ script: AttachableScript) -> Bool { script.isOn(choice: choice(for: script)) }

    /// Ticks or unticks a script in the "Userscripts" menu. A script that starts with the document cannot
    /// join a page that has loaded, so the active tab reloads; other tabs get it on their next load.
    func setScript(_ script: AttachableScript, on: Bool) {
        model?.plugins.setPreference(ScriptAttachment.choiceKey(script.id), .bool(on), for: plugin.id)
        refreshAttachedScripts()
        active?.webView?.reload()
    }

    /// Puts the current set of scripts into every open tab (for their next load): after a tick, or
    /// when script plugins were installed, removed, turned on or off.
    func refreshAttachedScripts() {
        var done = Set<ObjectIdentifier>()
        for tab in tabs {
            // Pop-ups made from a tab's configuration share its controller.
            guard let controller = tab.webView?.configuration.userContentController,
                  done.insert(ObjectIdentifier(controller)).inserted else { continue }
            controller.removeAllUserScripts()
            addUserScripts(to: controller)
        }
        scriptsVersion += 1
    }

    /// A new tab at the end (or after `opener`), loading `url` (the home page when nil).
    @discardableResult
    func open(_ url: URL? = nil, activate: Bool = true, opener: BrowserTab? = nil, reason: TabReason = .user) -> BrowserTab {
        let tab = BrowserTab(browser: self, webView: WKWebView(frame: .zero, configuration: makeConfiguration()))
        tab.opener = opener
        insert(tab, after: opener)
        tab.load(url ?? homeURL)
        tabCreated(tab, reason: reason, url: url ?? homeURL, opener: opener)
        if activate { self.activate(tab) }
        save()
        return tab
    }

    /// A page opened a window (`window.open`, `target=_blank`): a new tab next to it, made with the
    /// configuration WebKit gave, so the page keeps `window.opener` (sign-in and payment popups).
    func openPopup(configuration: WKWebViewConfiguration, opener: BrowserTab, url: URL?) -> WKWebView {
        let tab = BrowserTab(browser: self, webView: WKWebView(frame: .zero, configuration: configuration))
        tab.opener = opener
        tab.requestedURL = url
        insert(tab, after: opener)
        // The tab is made first: WebKit needs the web view now; the plugin hears about it after
        // (plan section 10, point 8, a new tab does not wait for the plugin).
        tabCreated(tab, reason: .window, url: url, opener: opener)
        activate(tab)
        save()
        return tab.webView!
    }

    private func insert(_ tab: BrowserTab, after opener: BrowserTab?) {
        if let opener, let i = tabs.firstIndex(where: { $0.id == opener.id }) {
            tabs.insert(tab, at: i + 1)
        } else {
            tabs.append(tab)
        }
    }

    func activate(_ tab: BrowserTab) {
        if let current = active, current.id != tab.id { current.takeSnapshot() }
        let changed = activeID != tab.id
        activeID = tab.id
        tab.wake()
        save()
        if changed { send("tabActivated", ["tab": info(tab)]) }
    }

    /// Closes a tab; the one that opened it (or the next one) becomes active. The last tab closed
    /// leaves an empty browser.
    func close(_ tab: BrowserTab, by reason: CloseReason = .user) {
        guard let i = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // The single page stays while the plugin is open; only its popups close.
        if isSingle, i == 0 { return }
        send("tabClosed", ["tab": info(tab), "by": .string(reason.rawValue)])
        model?.userscripts.tabClosed(tab, webView: tab.webView)
        tabs.remove(at: i)
        tab.tearDown()
        sniffed[tab.id] = nil // sniffed codes last until their tab closes
        if activeID == tab.id {
            let next = tab.opener.flatMap { o in tabs.first { $0.id == o.id } } ?? (tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)])
            activeID = next?.id
            next?.wake()
            if let next { send("tabActivated", ["tab": info(next)]) }
        }
        save()
    }

    /// The user changed the plugin's login mode: the proxy already keeps (or gave back) the cookies,
    /// so open pages go on as they are.
    func loginModeChanged(_ updated: InstalledPlugin) {
        guard updated.id == plugin.id else { return }
        plugin = updated
    }

    func closeAll() {
        tabs.forEach { model?.userscripts.tabClosed($0, webView: $0.webView) }
        tabs.forEach { $0.tearDown() }
        tabs = []
        activeID = nil
        save()
    }

    /// Address bar input: a URL, a bare host, or a search.
    func go(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var url = AddressInput.url(for: trimmed)
        if url == nil {
            var c = URLComponents(string: "https://www.google.com/search")!
            c.queryItems = [URLQueryItem(name: "q", value: trimmed)]
            url = c.url
        }
        guard let url else { return }
        if let active { active.load(url) } else { open(url) }
    }

    // MARK: Saved tabs

    private struct Saved: Codable {
        struct Tab: Codable { var url: String; var title: String }
        var tabs: [Tab]
        var active: Int?
        var mse: Bool?
        var fullscreen: Bool?
    }

    private var savedFile: URL? { model?.plugins.stateFile("browser.json", for: plugin.id) }

    func save() {
        guard let savedFile, !isSingle else { return }
        let saved = Saved(tabs: tabs.compactMap { tab in
            (tab.url ?? tab.restoreURL).flatMap { $0.scheme == "about" && $0.absoluteString != "about:blank" ? nil : $0 }
                .map { Saved.Tab(url: $0.absoluteString, title: tab.title) }
        }, active: tabs.firstIndex { $0.id == activeID }, mse: recordsMedia, fullscreen: detectsFullscreen)
        try? FileManager.default.createDirectory(at: savedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: savedFile, options: .atomic)
    }

    /// Tabs come back without a web view; each loads when it is first shown.
    private func restore() {
        guard !isSingle, let savedFile, let data = try? Data(contentsOf: savedFile),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        (recordsMedia, detectsFullscreen) = (saved.mse, saved.fullscreen)
        tabs = saved.tabs.compactMap { s in
            URL(string: s.url).map { BrowserTab(browser: self, restoring: $0, title: s.title) }
        }
        if let i = saved.active, tabs.indices.contains(i) { activeID = tabs[i].id } else { activeID = tabs.first?.id }
    }

    // MARK: Downloads (plan section 10)

    /// How a download from this source is handled, as declared: `off` leaves it, `event` leaves it to the
    /// operation logic (`tell`). Whatever is downloaded goes through the new-task window (plan
    /// section 7, new tasks always go through the user).
    func handling(_ source: WebDownloadSource) -> WebDownloadHandling {
        let h = web.handling(source)
        return h == .event && !hasOperationLogic ? .on : h
    }

    /// Looks like Safari, so sites (Google sign-in in particular) don't reject an "embedded" browser.
    static var safariUserAgentSuffix: String {
        let major = UIDevice.current.systemVersion.split(separator: ".").first ?? "17"
        return "Version/\(major).0 Mobile/15E148 Safari/604.1"
    }

    /// Signs out of every site: cookies, storage and caches of this plugin's browser. Open pages reload.
    func clearWebsiteData() async {
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        await model?.cookieJar(for: plugin.id).removeAll() // and those the proxy keeps
        model?.certificates.forget(plugin.id)
        for tab in tabs { tab.webView?.reload() }
        model?.showBanner(L("Website data of \"\(plugin.manifest.name)\" cleared"))
    }

    /// A download that can be made again outside the page (a GET, a magnet link): handed on with
    /// the page's cookies, User-Agent and Referer.
    /// `isTold`: the operation logic could not say, so the app's window asks.
    func capture(_ url: URL, name: String?, size: Int64?, source: WebDownloadSource, from tab: BrowserTab, isTold: Bool = false) async {
        guard let model else { return }
        let handling = handling(source)
        let origin = TaskSource(pluginID: plugin.id, originURL: tab.pageURL)
        if handling == .off {
            model.showBanner(L("\"\(plugin.manifest.name)\" doesn't download files from pages"))
            return
        }
        let request: TaskRequest
        // What a page makes of the bars in an ed2k link is undone.
        let url = Ed2kLink(url)?.url ?? url
        if Self.peerSchemes.contains(url.scheme?.lowercased() ?? "") {
            request = TaskRequest(url: url)
        } else {
            let cookies = await model.cookieJar(for: plugin.id).allCookies()
            if userAgent == nil, let webView = tab.webView {
                userAgent = try? await webView.evaluateJavaScript("navigator.userAgent") as? String
            }
            request = BrowserRequest.makeRequest(url: url, referer: tab.pageURL, userAgent: userAgent, cookies: cookies)
        }
        let line = EngineOffer(request, name: name, size: size)
        if handling == .event, !isTold, await tell(url, line: line, asked: true, source: source, method: "GET", from: tab) != .unanswered { return }
        // The window adds it (a plugin's own downloads go to the built-in engines under "Automatic", plan section 8).
        capturedCount += await model.askNewTask(NewTaskRequest(subject: .request(line, held: nil), source: origin)).count
    }

    /// Links a web view cannot open, which an engine takes.
    nonisolated static let peerSchemes: Set<String> = ["magnet", Ed2kLink.scheme]

    /// What WebKit asks about a response the proxy did not see (it is off, or WebKit had the answer itself): the page's,
    /// or a download.
    func decide(_ response: WKNavigationResponse, of request: URLRequest, from tab: BrowserTab) async -> WKNavigationResponsePolicy {
        guard let url = response.response.url else { return .allow }
        let head = PageResponse(response), handling = handling(.page)
        guard handling == .event || head.isFile else { return .allow }
        guard BrowserRequest.canReplay(request) else {
            // A form's answer: only WebKit has it.
            switch await pageOnlyDownload(url, source: .page, method: request.httpMethod ?? "GET", response: head, from: tab) {
            case true?: return .download
            case false?: return .cancel
            case nil: return head.canShow ? .allow : .cancel
            }
        }
        let name = response.response.suggestedFilename
        let size = response.response.expectedContentLength > 0 ? response.response.expectedContentLength : nil
        if handling == .event {
            // The login stays out of it: the engine reads the plugin's store when it asks. (WebKit waits for this answer:
            // nothing may be asked of the page here.)
            var again = BrowserRequest.makeRequest(url: url, referer: tab.pageURL, userAgent: userAgent, cookies: [])
            again.cookies = TaskRequest.jar
            switch await tell(url, line: EngineOffer(again, name: name, size: size), response: head, asked: false, source: .page, method: "GET", from: tab) {
            case .taken: return .cancel
            case .left: return head.canShow ? .allow : .cancel
            case .unanswered: guard head.isFile else { return .allow }
            }
        }
        Task { await capture(url, name: name, size: size, source: .page, from: tab, isTold: true) }
        return .cancel
    }

    /// A download only the page can make (blob:, data:, a form's POST): WebKit saves it. Returns
    /// whether to let it; nil: it is for the page to show (only for a `response`, which may be no file at all).
    func pageOnlyDownload(_ url: URL?, source: WebDownloadSource, method: String, response: PageResponse? = nil, from tab: BrowserTab) async -> Bool? {
        // A task waits for it already.
        if pageDownloads.contains(where: { $0.tab == tab.id && $0.url == url }) { return true }
        guard let model else { return false }
        let handling = handling(source)
        if handling == .off {
            model.showBanner(L("\"\(plugin.manifest.name)\" doesn't download files from pages"))
            return false
        }
        let held = HeldResponse.made(by: url, method: method)
        var isTaken = false
        if handling == .event {
            let answer = await tell(url ?? URL(string: "about:blank")!, line: nil, handle: held, response: response, asked: response == nil, source: source,
                                    method: method, from: tab)
            isTaken = answer == .taken
            if answer == .left || (answer == .unanswered && response?.isFile == false) { return nil }
        }
        if !isTaken {
            model.presentNewTask(NewTaskRequest(subject: .request(held.offer, held: held), source: TaskSource(pluginID: plugin.id, originURL: tab.pageURL)))
        }
        guard case .taken(let task, _) = await held.wait() else { return false }
        // WebKit makes the download once the policy says so; it is this task's.
        pageDownloads.append((tab.id, url, task))
        capturedCount += 1
        return true
    }

    struct ScriptDownloadError: Error {
        var code: String
        var message: String
    }

    /// What became of a `GM_download`: a task to follow, or handed to the user (the new-task window)
    /// or to a torrent, which the script does not follow.
    enum ScriptDownloadResult {
        case task(UUID)
        case handedOn
    }

    /// `GM_download` from a script plugin running here: handled like this browser's own downloads
    /// (`page`), with the page's cookies and User-Agent; the task's source is the script. The
    /// operation logic does not hear about it (`event` asks the user). `saveAs` asks too.
    func scriptDownload(_ url: URL, name: String?, headers: [String: String], userAgent: String?, saveAs: Bool,
                        script: InstalledPlugin, from tab: BrowserTab?) async -> Result<ScriptDownloadResult, ScriptDownloadError> {
        guard let model else { return .failure(ScriptDownloadError(code: "not_succeeded", message: L("The app is closed"))) }
        if handling(.page) == .off {
            model.showBanner(L("\"\(plugin.manifest.name)\" doesn't download files from pages"))
            return .failure(ScriptDownloadError(code: "not_permitted", message: L("This browser doesn't download files from pages")))
        }
        do { try model.requireForeground() } catch {
            return .failure(ScriptDownloadError(code: "not_permitted", message: error.localizedDescription))
        }
        let cookies = await model.cookieJar(for: plugin.id).allCookies()
        var request = BrowserRequest.makeRequest(url: url, referer: tab?.pageURL, userAgent: userAgent ?? self.userAgent,
                                                 cookies: cookies)
        for (key, value) in headers where !["host", "content-length"].contains(key.lowercased()) { request.headers[key] = value }
        let line = EngineOffer(request, name: name.flatMap { $0.isEmpty ? nil : $0 }, size: nil)
        let origin = TaskSource(pluginID: script.id, originURL: tab?.pageURL)
        // Every script download goes through the new-task window (`saveAs` or not); the script follows
        // the task the user made.
        let added = await model.askNewTask(NewTaskRequest(subject: .request(line, held: nil), source: origin))
        capturedCount += added.count
        if added.isEmpty { return .failure(ScriptDownloadError(code: "not_permitted", message: L("The user didn't agree"))) }
        return .success(added.count == 1 ? .task(added[0]) : .handedOn)
    }

    /// `GM_download` of a Blob or File: the bytes are the file. Saved at once (the browser's download
    /// setting still decides whether it may be).
    func scriptSave(_ data: Data, name: String, script: InstalledPlugin, from tab: BrowserTab?) async
        -> Result<ScriptDownloadResult, ScriptDownloadError> {
        guard let model else { return .failure(ScriptDownloadError(code: "not_succeeded", message: L("The app is closed"))) }
        if handling(.page) == .off {
            model.showBanner(L("\"\(plugin.manifest.name)\" doesn't download files from pages"))
            return .failure(ScriptDownloadError(code: "not_permitted", message: L("This browser doesn't download files from pages")))
        }
        do { try model.requireForeground() } catch {
            return .failure(ScriptDownloadError(code: "not_permitted", message: error.localizedDescription))
        }
        let held = HeldResponse(.bytes(data), request: TaskRequest(url: URL(string: "about:blank")!), name: FileNames.sanitize(name, fallback: "download"),
                                size: Int64(data.count), type: nil, resumable: true,
                                note: L("A file made by \"\(script.manifest.name)\" itself."))
        model.presentNewTask(NewTaskRequest(subject: .request(held.offer, held: held), source: TaskSource(pluginID: script.id, originURL: tab?.pageURL)))
        guard case .taken(let id, _) = await held.wait() else {
            return .failure(ScriptDownloadError(code: "not_permitted", message: L("The user didn't agree")))
        }
        capturedCount += 1
        return .success(.task(id))
    }

    /// WebKit made the download a task waits for.
    func adopt(_ download: WKDownload, from tab: BrowserTab) {
        let url = download.originalRequest?.url
        guard let i = pageDownloads.firstIndex(where: { $0.tab == tab.id && $0.url == url }) ?? pageDownloads.firstIndex(where: { $0.tab == tab.id })
        else { return download.cancel { _ in } } // nobody agreed to it
        model?.webObjectEngine.adopt(download, task: pageDownloads.remove(at: i).task)
    }

    func confirm(_ message: String) async -> Bool {
        guard isPresented else {
            model?.showBanner(L("Not downloaded: it has to be confirmed in \"\(plugin.manifest.name)\""))
            return false
        }
        return await withCheckedContinuation { continuation in
            confirmation = DownloadConfirmation(message: message) { [weak self] answer in
                self?.confirmation = nil
                continuation.resume(returning: answer)
            }
        }
    }
}

/// A tab's user content controller, which remembers the userscript channels it has (pop-ups share it).
final class BrowserContentController: WKUserContentController {
    var channels: Set<String> = []
    /// `MediaSourceHook` is there (added once, like the channels).
    var hearsMediaSources = false
    var hearsVideos = false
}

/// An alert waiting for the user: download or not.
struct DownloadConfirmation: Identifiable {
    let id = UUID()
    let message: String
    let answer: @MainActor (Bool) -> Void
}

/// One tab: a web view, or (restored, not shown yet) just the address it will load.
@MainActor
@Observable
final class BrowserTab: NSObject, Identifiable {
    let id = UUID()
    private(set) var webView: WKWebView?
    private(set) var url: URL?
    /// A thumbnail for the tab overview, taken while the page is still on screen.
    func takeSnapshot() {
        guard let webView, webView.window != nil else { return }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            MainActor.assumeIsolated { if let image { self?.snapshot = image } }
        }
    }

    /// The page on screen. `url` already shows where a navigation is going (a download link's own
    /// address, say), so a download's Referer and origin come from here.
    var pageURL: URL? { webView?.backForwardList.currentItem?.url ?? url }
    private(set) var title = "" {
        didSet {
            let new = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title != oldValue, !new.isEmpty { titled.values.forEach { $0(new) } }
        }
    }
    /// Who hears that the page got another title (a recording is named after it).
    @ObservationIgnored var titled: [ObjectIdentifier: (String) -> Void] = [:]
    private(set) var isLoading = false
    private(set) var progress = 0.0
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// For the tab overview.
    var snapshot: UIImage?
    /// Why the last navigation did not load; nil once another one starts.
    var failure: PageFailure?
    /// The last navigation stopped at a certificate the device does not trust: the warning is on screen.
    var certificateProblem: CertificateProblem?
    /// Restored from the saved tabs; loaded when the tab is first shown.
    private(set) var restoreURL: URL?

    @ObservationIgnored weak var opener: BrowserTab?
    /// Where the tab was sent before WebKit says where it is (a popup's first page).
    @ObservationIgnored var requestedURL: URL?
    @ObservationIgnored private weak var browser: RichBrowser?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Last request per URL, so a response can be matched back to its method (GET vs POST).
    @ObservationIgnored private var lastRequests: [URL: URLRequest] = [:]
    /// Responses that are the page's, by `BackgroundRoutes.key`: the plugin said so, or the user in the new-task window
    /// ("Cancel"). WebKit, which gets them next, is not to ask again.
    @ObservationIgnored private var givenBack: Set<String> = []
    func giveBack(_ url: URL) { givenBack.insert(BackgroundRoutes.key(url.absoluteString)) }
    private func wasGivenBack(_ url: URL) -> Bool { givenBack.remove(BackgroundRoutes.key(url.absoluteString)) != nil }
    /// Navigations whose response became a task (or went to another engine): the proxy cuts the page's
    /// connection then, which is no failure of the page.
    @ObservationIgnored var takenAway: [URL: Date] = [:]
    /// When the main frame's last navigation started (`UserscriptHub.pageChanged`).
    @ObservationIgnored var navigationStarted: Date?
    /// It belongs to a task now (`RecordingSession`, `program`), with its web view.
    @ObservationIgnored var isHandedOver = false
    /// The task's program works with it.
    @ObservationIgnored weak var program: TabPage?
    /// When the page on screen began to load: what was found since is its own.
    @ObservationIgnored private(set) var pageSince = Date.distantPast
    /// Where this page's requests were sent on to.
    @ObservationIgnored private(set) var redirects: [URL: URL] = [:]
    func sentOn(_ url: URL, to other: URL) { if redirects.count < 300 { redirects[url] = other } }

    init(browser: RichBrowser, webView: WKWebView) {
        self.browser = browser
        super.init()
        attach(webView)
    }

    init(browser: RichBrowser, restoring url: URL, title: String) {
        self.browser = browser
        restoreURL = url
        self.title = title
        super.init()
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        return (url ?? restoreURL)?.host ?? L("New Tab")
    }

    func load(_ url: URL) {
        requestedURL = url
        guard let webView = wake() else { return }
        webView.load(URLRequest(url: url))
    }

    /// Makes the web view of a restored tab and loads its address.
    @discardableResult
    func wake() -> WKWebView? {
        if let webView { return webView }
        guard let browser else { return nil }
        attach(WKWebView(frame: .zero, configuration: browser.makeConfiguration()))
        if let restoreURL {
            self.restoreURL = nil
            webView?.load(URLRequest(url: restoreURL))
        }
        return webView
    }

    func tearDown() { tearDown(keepsRecording: isHandedOver) }

    private func tearDown(keepsRecording: Bool) {
        if let webView {
            browser?.mediaSources.closed(webView, keep: keepsRecording)
            browser?.videos.pageChanged(webView)
        }
        observations = []
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    /// The page goes to a task and is no tab of the browser's any more. A program that has it hands it on to its
    /// subtask, and goes on working with it.
    func handOver() {
        if let program { program.isMoved = true; return }
        browser?.handOver(self)
        browser?.capturedCount += 1
    }

    /// The task does not need the page any more.
    func taskEnded() {
        if let program { program.close(by: "task") } else { closeForTask(keepsRecording: true) }
    }

    func closeForTask(keepsRecording: Bool) {
        browser?.taskEnded(self)
        tearDown(keepsRecording: keepsRecording)
    }

    /// "Download Link" from the long-press menu.
    func downloadLink(_ url: URL) {
        guard let browser else { return }
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            // The background route (plan section 10, the proxy's two routes): one request, asked about at its head.
            Task { await browser.downloadInBackground(url, source: .user, from: self) }
        } else if RichBrowser.peerSchemes.contains(url.scheme?.lowercased() ?? "") {
            Task { await browser.capture(url, name: nil, size: nil, source: .user, from: self) }
        } else {
            browser.model?.showBanner(L("This link can't be downloaded directly. Tap it in the page"))
        }
    }

    private func attach(_ webView: WKWebView) {
        self.webView = webView
        webView.allowsBackForwardNavigationGestures = true
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observations = [
            webView.observe(\.url) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    self?.url = wv.url
                    self?.browser?.model?.userscripts.urlChanged(wv)
                }
            },
            webView.observe(\.title) { [weak self] wv, _ in MainActor.assumeIsolated { self?.title = wv.title ?? "" } },
            webView.observe(\.isLoading) { [weak self] wv, _ in MainActor.assumeIsolated { self?.isLoading = wv.isLoading } },
            webView.observe(\.estimatedProgress) { [weak self] wv, _ in MainActor.assumeIsolated { self?.progress = wv.estimatedProgress } },
            webView.observe(\.canGoBack) { [weak self] wv, _ in MainActor.assumeIsolated { self?.canGoBack = wv.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] wv, _ in MainActor.assumeIsolated { self?.canGoForward = wv.canGoForward } },
        ]
    }
}

extension BrowserTab: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let browser, let url = action.request.url else { return .allow }
        lastRequests[url] = action.request
        let scheme = url.scheme?.lowercased() ?? ""
        if let program { return await decide(action, url, for: program) }
        // magnet: and other links a browser can't open but an engine takes.
        if RichBrowser.peerSchemes.contains(scheme) {
            // A page that is a task's asks nobody for new ones.
            if isHandedOver { return .cancel }
            Task { await browser.capture(url, name: nil, size: nil, source: .page, from: self) }
            return .cancel
        }
        if scheme == "http" || scheme == "https" {
            let navigate = browser.web.navigate
            if action.targetFrame?.isMainFrame ?? true, url.host != browser.plugin.manifest.website?.url?.host || !browser.isSingle,
               !navigate.contains(where: { $0.matches(host: url.host ?? "") }) {
                if isHandedOver { return .cancel }
                // A website's screen has no address bar to go elsewhere with: the system browser can.
                if browser.isSingle {
                    if await present(L("\"\(browser.plugin.manifest.name)\" shows only its own site. Open \(url.host ?? L("this link")) in your default browser?"),
                                     title: L("Leave This Site"),
                                     buttons: [(L("Cancel"), false), (L("Open"), true)]) { await UIApplication.shared.open(url) }
                    return .cancel
                }
                browser.model?.showBanner(L("\"\(browser.plugin.manifest.name)\" can't open \(url.host ?? L("this site"))"))
                return .cancel
            }
            #if !STORE_BUILD
            // A userscript: the app offers to install it (Tampermonkey's install page), after the user sees it.
            if !isHandedOver, action.targetFrame?.isMainFrame ?? true, UserscriptSideload.isUserscriptLink(url), let model = browser.model {
                model.userscriptInstaller.offer(url)
                // A tab opened only for it would stay empty.
                if webView.backForwardList.currentItem == nil, browser.tabs.count > 1 {
                    Task { @MainActor in browser.close(self) }
                }
                return .cancel
            }
            #endif
        } else if !["about", "blob", "data", "javascript"].contains(scheme) {
            // Another app's own scheme.
            if action.targetFrame?.isMainFrame ?? true, id == browser.activeID, await browser.mayLeave(for: url, from: self) {
                Task { await UIApplication.shared.open(url) }
            }
            return .cancel
        }
        guard action.shouldPerformDownload else {
            // WebKit tries other apps only for a whole page of another site.
            guard action.targetFrame?.isMainFrame ?? true, scheme == "http" || scheme == "https", url.host != pageURL?.host else { return .allowHere }
            return await browser.mayLeave(for: url, from: self) ? .allow : .allowHere
        }
        if isHandedOver { return .cancel }
        if BrowserRequest.canReplay(action.request) {
            // `<a download>`: the background route, like "Download Link". Never wait on the web view inside a
            // policy decision: WebKit is blocked until we answer.
            Task { await browser.downloadInBackground(url, source: .page, from: self) }
            return .cancel
        }
        return await browser.pageOnlyDownload(url, source: .page, method: action.request.httpMethod ?? "GET", from: self) == true
            ? .download : .cancel
    }

    /// A page of a program's: its whole pages go where the task's rules let them, too, and what it wants saved is its
    /// program's to say.
    private func decide(_ action: WKNavigationAction, _ url: URL, for program: TabPage) async -> WKNavigationActionPolicy {
        guard let webView else { return .cancel }
        let scheme = url.scheme?.lowercased() ?? ""
        let isWhole = action.targetFrame?.isMainFrame ?? true
        if ["http", "https"].contains(scheme) {
            if isWhole {
                do { try await program.check(url) } catch {
                    program.navigated("failed", error.localizedDescription)
                    return .cancel
                }
            }
        } else if !["about", "blob", "data", "javascript"].contains(scheme) {
            if isWhole { _ = await program.downloads.decide(action, in: webView) }
            return .cancel
        }
        let policy = await program.downloads.decide(action, in: webView)
        return policy == .allow ? .allowHere : policy
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if let program { return await program.downloads.decide(response, in: webView) }
        // The local proxy already took this download over (plan section 10): the page stays.
        if (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Indium-Taken") != nil { return .cancel }
        // An error is not a file, whatever the address looks like (WebKit takes a `.bin`'s "not found"
        // page for one): the page shows what the server said.
        if let status = (response.response as? HTTPURLResponse)?.statusCode, status >= 400 {
            if let url = response.response.url { _ = wasGivenBack(url) }
            return .allow
        }
        // It is not a download: WebKit shows what it can. What it can't, it would show as garbled text: the
        // page stays instead.
        if let url = response.response.url, wasGivenBack(url) { return response.canShowMIMEType ? .allow : .cancel }
        guard let browser, let url = response.response.url else { return .allow }
        if isHandedOver { return PageResponse(response).isFile ? .cancel : .allow }
        return await browser.decide(response, of: lastRequests[url] ?? URLRequest(url: url), from: self)
    }

    /// The local proxy ends TLS with its own leaf for each host; only this app's web views accept it.
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if let credential = browser?.model?.webProxy.credential(for: challenge) { return (.useCredential, credential) }
        // Not behind the proxy: a certificate the user accepted for this site.
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust, let browser,
           let model = browser.model, let leaf = CertificateStore.leaf(trust),
           model.certificates.hasAccepted(leaf, host: space.host, port: space.port, pluginID: browser.plugin.id) {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { began(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { began(download) }

    private func began(_ download: WKDownload) {
        if let program { program.downloads.began(download) } else { browser?.adopt(download, from: self) }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationStarted = Date()
        failure = nil
        certificateProblem = nil
    }

    /// Another page: the scripts of the last one are gone (their menu commands too).
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let since = navigationStarted ?? Date()
        browser?.model?.userscripts.pageChanged(webView, since: since)
        pageSince = since
        redirects = [:]
        browser?.mediaSources.pageChanged(webView)
        browser?.videos.pageChanged(webView)
        navigationStarted = nil
        browser?.navigated(self, "committed")
    }

    /// WebKit's process for the page is gone (out of memory, mostly).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard isHandedOver else { webView.reload(); return }
        browser?.model?.recordings.pageGone(self)
        program?.close(by: "page")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        browser?.save()
        browser?.navigated(self, "finished")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !wasTaken(error) else { return }
        show(error)
        browser?.navigated(self, "failed", error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // A download or a refused link ends the navigation too: not a failure of the page.
        if (error as NSError).domain == "WebKitErrorDomain" { program?.refused("this address is a download, not a page") }
        if (error as NSError).code == NSURLErrorCancelled || (error as NSError).domain == "WebKitErrorDomain" { return }
        guard !wasTaken(error) else { return }
        show(error)
        browser?.navigated(self, "failed", error: error)
    }

    private func wasTaken(_ error: Error) -> Bool {
        guard let url = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL,
              let when = takenAway.removeValue(forKey: url) else { return false }
        return Date().timeIntervalSince(when) < 15
    }

    /// The user is told why a page did not load: WebKit leaves the one before it on screen.
    private func show(_ error: Error) {
        let info = error as NSError
        guard info.code != NSURLErrorCancelled, info.domain != "WebKitErrorDomain",
              let url = info.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? requestedURL else { return }
        if let problem = certificateProblem(at: url, info) {
            certificateProblem = problem
            return
        }
        let failure = PageFailure(url: url, error: error, proxied: browser?.model?.webProxy.failure(for: url),
                                  method: lastRequests[url]?.httpMethod ?? "GET")
        self.failure = failure
        guard let browser, let proxy = browser.model?.webProxy, proxy.isProxied(browser.plugin.id), failure.canRetry else { return }
        // Perhaps not the site at all: the proxy's own sockets may be gone. Then the page is loaded again.
        Task { [weak self] in
            guard await proxy.restartIfDead(), let self, self.failure == failure else { return }
            self.load(url)
        }
    }

    /// The certificate a page failed on: what the proxy refused, or what WebKit did.
    private func certificateProblem(at url: URL, _ error: NSError) -> CertificateProblem? {
        guard url.scheme?.lowercased() == "https", let host = url.host, let browser, let model = browser.model else { return nil }
        let port = url.port ?? 443
        let found: (certificate: Data, reason: CertificateProblem.Reason)
        if let refused = model.certificates.lastRefused(host: host, port: port, pluginID: browser.plugin.id) {
            found = (refused.certificate, .init(trustError: refused.error))
        } else if let reason = CertificateProblem.Reason(urlError: error.code),
                  let peer = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey], CFGetTypeID(peer as CFTypeRef) == SecTrustGetTypeID(),
                  let leaf = CertificateStore.leaf(peer as! SecTrust) {
            // WebKit's own judgement: no proxy, or an address it does not send there.
            found = (leaf, reason)
        } else {
            return nil
        }
        return CertificateProblem(url: url, host: host, port: port, certificate: found.certificate, reason: found.reason,
                                  requiresSecure: model.webProxy.requiresSecure(host),
                                  changed: model.certificates.isAccepted(url, pluginID: browser.plugin.id))
    }

    /// "Continue Anyway" on the warning: the certificate is accepted for this site, and the page loaded again.
    func proceedPastWarning() {
        guard let problem = certificateProblem, let browser, let model = browser.model else { return }
        model.certificates.accept(problem, pluginID: browser.plugin.id)
        certificateProblem = nil
        load(problem.url)
    }

    /// A page opens a window: a new tab with WebKit's configuration (keeps `window.opener`).
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // A program drives one page at a time: a new window's address loads in it.
        if program != nil, action.targetFrame == nil { webView.load(action.request) }
        // A page that is a task's opens no windows here.
        guard let browser, !isHandedOver else { return nil }
        return browser.openPopup(configuration: configuration, opener: self, url: action.request.url)
    }

    /// `window.close()`.
    func webViewDidClose(_ webView: WKWebView) {
        browser?.close(self, by: .page)
    }

    /// The app's long-press menu: open in a new tab, the plugin's "Download Link" when declared, copy, share.
    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let browser, !isHandedOver, let link = elementInfo.linkURL else { return completionHandler(nil) }
        let scheme = link.scheme?.lowercased() ?? ""
        var actions: [UIMenuElement] = []
        if !browser.isSingle, scheme == "http" || scheme == "https" {
            actions.append(UIAction(title: L("Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                browser.open(link, activate: true, opener: self, reason: .link)
            })
        }
        if browser.web.offersLinkDownload, scheme == "http" || scheme == "https" || RichBrowser.peerSchemes.contains(scheme) {
            actions.append(UIAction(title: L("Download Link"), image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
                self?.downloadLink(link)
            })
        }
        // The plugin's own items: a `menu` event (plan section 10, point 3).
        for item in browser.customLinkMenu {
            actions.append(UIAction(title: item.title ?? item.id, image: UIImage(systemName: "puzzlepiece.extension")) { [weak self] _ in
                guard let self else { return }
                browser.send("menu", ["item": .string(item.id), "url": .string(link.absoluteString),
                                      "text": .null, "tab": browser.info(self)])
            })
        }
        actions.append(UIAction(title: L("Copy Link"), image: UIImage(systemName: "doc.on.doc")) { _ in
            UIPasteboard.general.url = link
        })
        completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: actions)
        })
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = await present(message, buttons: [(L("OK"), true)])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await present(message, buttons: [(L("Cancel"), false), (L("OK"), true)])
    }

    /// JS dialogs show the real site's host, so a page can't pass itself off as the app.
    private func present(_ message: String, title appTitle: String? = nil, buttons: [(String, Bool)]) async -> Bool {
        guard program == nil, let top = Screens.top else { return false }
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: appTitle ?? url?.host ?? L("Page"), message: message, preferredStyle: .alert)
            for (title, value) in buttons {
                alert.addAction(UIAlertAction(title: title, style: value ? .default : .cancel) { _ in
                    continuation.resume(returning: value)
                })
            }
            top.present(alert, animated: true)
        }
    }
}

extension BrowserTab: RecordablePage {
    /// The browser's own tabs, and those a task's program has, until a recording takes them.
    var mayMove: Bool {
        if let program { return !program.isMoved && !program.isOver }
        return !isHandedOver && webView != nil
    }

    func offer(_ handle: MediaSourceHandle) async {
        if let program { program.onEvent?(.mediaSource(handle)) } else if let browser { await browser.offer(handle, from: self) } else { handle.release() }
    }
}
