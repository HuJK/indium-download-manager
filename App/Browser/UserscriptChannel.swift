import UIKit
import UniformTypeIdentifiers
import WebKit
import DMCore
import DMSniff

/// The app's end of a userscript's `GM_*` (plan section 14, userscript compatibility). One handler per script
/// and tab configuration: in the script's own world under a fixed name, or in the page's world under a
/// random name (`RichBrowser.channelName`). Messages and replies are JSON text; what a script may do is
/// decided by `UserscriptRules`.
final class UserscriptChannel: NSObject, WKScriptMessageHandlerWithReply {
    /// The handler's name in a script's own world (nothing else runs there).
    static let isolatedName = "indiumGM"

    weak var browser: RichBrowser?
    let scriptID: String

    init(browser: RichBrowser, scriptID: String) {
        self.browser = browser
        self.scriptID = scriptID
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            guard let browser, let hub = browser.model?.userscripts else {
                replyHandler(nil, L("Indium: this browser is closed"))
                return
            }
            hub.handle(message, scriptID: scriptID, browser: browser, reply: replyHandler)
        }
    }
}

/// Where the channels meet: each running copy of a script (one per page and frame, an "instance"),
/// the events waiting for it, the menu commands it registered and the requests it is making.
@MainActor
final class UserscriptHub {
    typealias Reply = @MainActor @Sendable (Any?, String?) -> Void

    struct MenuCommand: Identifiable, Hashable {
        let instance: String
        let id: String
        let caption: String
        let title: String?
    }

    final class Instance {
        let key: String
        let scriptID: String
        let created = Date()
        weak var browser: RichBrowser?
        weak var webView: WKWebView?
        var events: [[String: Any]] = []
        var waiting: Reply?
        var waitingSince = Date()
        var menus: [MenuCommand] = []
        /// The main frame's copy hears `urlchange` (frames keep their own address).
        let mainFrame: Bool
        /// The address it last saw.
        var url: URL?
        /// It listens for messages from the script's other copies (`tampermonkey:message`).
        var hearsMessages = false
        /// It has `GM_audio`: it mutes its page's media while the tab is muted.
        var hearsAudio = false

        init(key: String, scriptID: String, browser: RichBrowser, webView: WKWebView, mainFrame: Bool, url: URL?) {
            self.key = key
            self.scriptID = scriptID
            self.browser = browser
            self.webView = webView
            self.mainFrame = mainFrame
            self.url = url
        }
    }

    weak var model: AppModel?
    private var instances: [String: Instance] = [:]
    private var requests: [String: Task<Void, Never>] = [:]
    /// Tabs a script opened (`GM_openInTab`), and which instance: it may close them and hears when they close.
    private var openedBy: [UUID: String] = [:]
    private var sweeper: Task<Void, Never>?
    private var refreshing: Set<String> = []
    /// `GM_saveTab`: each script's data per tab (JSON text), until the tab closes.
    private var tabData: [String: [UUID: String]] = [:]
    /// `GM_download`s being followed: the instance's key and the script's id -> the task.
    private var downloads: [String: (instance: String, task: UUID)] = [:]
    private var follower: Task<Void, Never>?
    /// `GM_audio`: the tabs scripts muted, and whether each tab played media when last asked (by web view).
    private var mutedTabs: Set<ObjectIdentifier> = []
    private var audible: [ObjectIdentifier: Bool] = [:]

    // MARK: Messages

    func handle(_ message: WKScriptMessage, scriptID: String, browser: RichBrowser, reply: @escaping Reply) {
        guard let text = message.body as? String,
              let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let name = object["cmd"] as? String, let command = UserscriptRules.Command(rawValue: name),
              let instanceID = object["instance"] as? String, (1...64).contains(instanceID.count),
              let webView = message.webView else {
            return reply(nil, L("Indium: message not understood"))
        }
        guard let model, let script = model.plugins.enabledPlugins.first(where: { $0.id == scriptID }),
              let info = script.manifest.userscript else {
            return reply(nil, L("Indium: this script has been disabled or deleted"))
        }
        guard UserscriptRules.isAllowed(command, grants: info.grants, permissions: script.manifest.permissions) else {
            return reply(nil, L("Indium: \"\(script.manifest.name)\" doesn't declare this function (@grant)"))
        }
        let args = object["args"] as? [String: Any] ?? [:]
        let instance = self.instance(scriptID + ":" + instanceID, scriptID: scriptID, browser: browser, webView: webView,
                                     frame: message.frameInfo)
        let tab = browser.tab(of: webView) // a task's page too: its scripts go on

        switch command {
        case .poll:
            poll(instance, reply: reply)
        case .setValues:
            setValues(args, script: script, from: instance, reply: reply)
        case .xhr:
            guard let request = decode(UserscriptRequest.self, args), let url = URL(string: request.url) else {
                return reply(answer(["error": "error", "message": L("GM_xmlhttpRequest: bad URL")]), nil)
            }
            let network = script.manifest.permissions.network
            let pageHost = message.frameInfo.securityOrigin.host
            guard UserscriptRules.allowsConnection(to: url, network: network, pageHost: pageHost) else {
                return reply(answer(["error": "error", "message":
                    L("\"\(script.manifest.name)\" isn't allowed to connect to \(url.host ?? request.url) (@connect)")]), nil)
            }
            let key = instance.key + ":" + request.id
            let store = browser.dataStore.httpCookieStore
            // The page's network: through the proxy when it keeps the host's cookies (they go along,
            // the script never sees them). Without cookies there is nothing to keep.
            // The script's own rules, and those of the plugin whose page it runs in.
            let policy = NetworkPolicy(layers: []).adding(script.pagePolicy.layers).adding(browser.plugin.pagePolicy.layers)
            let route: WebProxyService.Route = browser.model?.webProxy
                .route(login: request.anonymous == true ? nil : browser.plugin, under: policy) ?? .unavailable
            var events: UserscriptFetch.Events?
            if request.events == true || request.stream == true {
                events = { [weak self, weak instance] (event: [String: Any]) in
                    guard let self, let instance else { return }
                    self.send(event, to: instance)
                }
            }
            requests[key] = Task { [weak self] in
                let result = await UserscriptFetch.perform(request, url: url, cookieStore: store, route: route, policy: policy,
                                                           network: network, pageHost: pageHost, events: events)
                self?.requests[key] = nil
                reply(result, nil)
            }
        case .abort:
            if let id = args["id"] as? String { requests[instance.key + ":" + id]?.cancel() }
            reply(nil, nil)
        case .download:
            guard let download = decode(UserscriptDownload.self, args) else {
                return reply(answer(["error": "not_supported", "message": L("GM_download: download not understood")]), nil)
            }
            Task {
                let result: Result<RichBrowser.ScriptDownloadResult, RichBrowser.ScriptDownloadError>
                if let base64 = download.data {
                    guard let data = Data(base64Encoded: base64), data.count <= UserscriptDownload.maxDataBytes else {
                        return reply(answer(["error": "not_succeeded",
                                             "message": L("The file is larger than \(UserscriptDownload.maxDataBytes >> 20) MB")]), nil)
                    }
                    let name = download.name.flatMap { $0.isEmpty ? nil : $0 } ?? "download"
                    result = await browser.scriptSave(data, name: name, script: script, from: tab)
                } else {
                    guard let url = URL(string: download.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                        return reply(answer(["error": "not_supported", "message": L("GM_download can only download http and https URLs")]), nil)
                    }
                    result = await browser.scriptDownload(url, name: download.name, headers: download.headers ?? [:],
                                                          userAgent: download.userAgent, saveAs: download.saveAs == true,
                                                          script: script, from: tab)
                }
                switch result {
                case .failure(let error):
                    reply(answer(["error": error.code, "message": error.message]), nil)
                case .success(.handedOn):
                    reply(answer(["handedOn": true]), nil)
                case .success(.task(let task)):
                    if let id = download.id { self.follow(task, id: id, instance: instance) }
                    reply(answer(["task": task.uuidString]), nil)
                }
            }
        case .abortDownload:
            // Only a download this copy of the script started.
            if let id = args["id"] as? String, let followed = downloads[instance.key + ":" + id] {
                downloads[instance.key + ":" + id] = nil
                model.coordinator.delete(followed.task, deleteFiles: true)
            }
            reply(nil, nil)
        case .openTab:
            guard let url = UserscriptRules.tabURL(args["url"] as? String ?? "") else {
                return reply(answer(["error": "error", "message": L("GM_openInTab can only open http and https URLs")]), nil)
            }
            if args["incognito"] as? Bool == true {
                return reply(answer(["error": "not_supported", "message": L("GM_openInTab: Indium has no private tabs")]), nil)
            }
            // `insert` (default): right after this tab; else at the end. `setParent` (default): closing it
            // comes back to this tab.
            let opened = browser.open(url, activate: args["active"] as? Bool ?? true,
                                      opener: args["insert"] as? Bool == false ? nil : tab, reason: .plugin)
            opened.opener = args["setParent"] as? Bool == false ? nil : tab
            openedBy[opened.id] = instance.key
            reply(answer(["tab": opened.id.uuidString]), nil)
        case .closeTab:
            if let id = (args["tab"] as? String).flatMap(UUID.init(uuidString:)), openedBy[id] == instance.key,
               let opened = browser.tabs.first(where: { $0.id == id }) {
                browser.close(opened, by: .plugin)
            }
            reply(nil, nil)
        case .menu:
            menu(args, instance: instance, browser: browser)
            reply(nil, nil)
        case .notify:
            notify(args, script: script, instance: instance, browser: browser, tab: tab)
            reply(nil, nil)
        case .getTab:
            reply(answer(["data": tab.flatMap { tabData[scriptID]?[$0.id] } ?? NSNull()]), nil)
        case .saveTab:
            guard let tab, let text = args["data"] as? String, text.utf8.count <= UserscriptRules.maxTabDataBytes,
                  (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil else {
                return reply(nil, L("GM_saveTab: this data can't be saved (limit: \(UserscriptRules.maxTabDataBytes >> 20) MB)"))
            }
            var saved = tabData[scriptID] ?? [:]
            guard saved[tab.id] != nil || saved.count < UserscriptRules.maxTabsWithData else {
                return reply(nil, L("GM_saveTab: this script has saved data for too many tabs"))
            }
            saved[tab.id] = text
            tabData[scriptID] = saved
            reply(nil, nil)
        case .getTabs:
            let saved = tabData[scriptID] ?? [:]
            reply(answer(["tabs": Dictionary(uniqueKeysWithValues: saved.map { ($0.key.uuidString, $0.value) })]), nil)
        case .closeSelf:
            // Only the page itself (not a frame), and never the browser's last tab (as Tampermonkey).
            guard message.frameInfo.isMainFrame, let tab else { return reply(nil, L("window.close: only the page itself can close its tab")) }
            guard !tab.isHandedOver else { return reply(nil, L("window.close: this page belongs to a task")) }
            guard browser.tabs.count > 1 else { return reply(nil, L("window.close: the last tab can't be closed")) }
            browser.close(tab, by: .plugin)
            reply(nil, nil)
        case .focusSelf:
            if let tab, !tab.isHandedOver { browser.activate(tab) }
            reply(nil, nil)
        case .cookie:
            cookie(args, script: script, page: message.frameInfo.request.url ?? instance.url, browser: browser, reply: reply)
        case .message:
            // Between copies of one script, in its own world (in the page's, the page could send as it).
            guard BrowserScripts.world(for: script) != .page else { return reply(nil, L("Indium: this script runs in the page's own context and can't send messages")) }
            if args["listen"] as? Bool == true {
                instance.hearsMessages = true
                return reply(nil, nil)
            }
            guard let target = (args["to"] as? String).flatMap(UserscriptRules.MessageTarget.init),
                  let data = args["data"] as? String else { return reply(nil, L("Indium: message not understood")) }
            guard data.utf8.count <= UserscriptRules.maxMessageBytes else {
                return reply(nil, L("Indium: the message is larger than \(UserscriptRules.maxMessageBytes >> 20) MB"))
            }
            let event: [String: Any] = ["type": "message", "data": data, "source": instanceID]
            switch target {
            case .all:
                for other in instances.values where other.scriptID == scriptID && other !== instance && other.hearsMessages {
                    send(event, to: other)
                }
            case .copy(let id):
                if let other = instances[scriptID + ":" + id], other.hearsMessages { send(event, to: other) }
            }
            reply(nil, nil)
        case .audio:
            audio(args, instance: instance, webView: webView, reply: reply)
        case .clipboard:
            let data = String((args["data"] as? String ?? "").prefix(1 << 20))
            if args["type"] as? String == "html" {
                UIPasteboard.general.setItems([[UTType.html.identifier: data, UTType.plainText.identifier: data]])
            } else {
                UIPasteboard.general.string = data
            }
            reply(nil, nil)
        }
    }

    private func instance(_ key: String, scriptID: String, browser: RichBrowser, webView: WKWebView,
                          frame: WKFrameInfo) -> Instance {
        if let existing = instances[key], existing.webView === webView { return existing }
        let created = Instance(key: key, scriptID: scriptID, browser: browser, webView: webView,
                               mainFrame: frame.isMainFrame, url: frame.isMainFrame ? webView.url : nil)
        instances[key] = created
        return created
    }

    private func decode<T: Decodable>(_ type: T.Type, _ args: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: args) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// `GM_audio`: the tab's mute state, kept here; the copies of scripts with `GM_audio` in the tab
    /// mute their pages' media (`start` tells a new page). Audible: WebKit says the tab plays media.
    private func audio(_ args: [String: Any], instance: Instance, webView: WKWebView, reply: @escaping Reply) {
        let tab = ObjectIdentifier(webView)
        switch args["action"] as? String {
        case "start":
            instance.hearsAudio = true
            reply(answer(["muted": mutedTabs.contains(tab)]), nil)
        case "setMute":
            guard let muted = args["isMuted"] as? Bool else { return reply(nil, L("GM_audio.setMute: isMuted is missing")) }
            if muted != mutedTabs.contains(tab) {
                if muted { mutedTabs.insert(tab) } else { mutedTabs.remove(tab) }
                broadcastAudio(["muted": muted ? "extension" : false], in: webView)
            }
            reply(nil, nil)
        case "getState":
            let muted = mutedTabs.contains(tab)
            Task {
                let playing = await webView.requestMediaPlaybackState() == .playing
                var state: [String: Any] = ["isMuted": muted, "isAudible": playing]
                if muted { state["muteReason"] = "extension" }
                reply(answer(state), nil)
            }
        case "check":
            reply(nil, nil)
            Task {
                let playing = await webView.requestMediaPlaybackState() == .playing
                guard self.audible[tab] != playing else { return }
                self.audible[tab] = playing
                self.broadcastAudio(["audible": playing], in: webView)
            }
        default:
            reply(nil, L("GM_audio: unknown action"))
        }
    }

    private func broadcastAudio(_ change: [String: Any], in webView: WKWebView) {
        var event = change
        event["type"] = "audio"
        for instance in instances.values where instance.webView === webView && instance.hearsAudio { send(event, to: instance) }
    }

    /// `GM_cookie`: the cookies of the browser's web views (`UserscriptCookies` says which).
    private func cookie(_ args: [String: Any], script: InstalledPlugin, page: URL?, browser: RichBrowser, reply: @escaping Reply) {
        let rules = script.manifest.attachedScripts
        let applies = { (url: URL) in rules.contains { $0.applies(to: url) } }
        let object = args["details"] as? [String: Any] ?? [:]
        let details = UserscriptCookies.Details(object)
        let store = browser.dataStore.httpCookieStore
        Task {
            switch args["action"] as? String {
            case "list":
                let found = UserscriptCookies.list(await store.allCookies(), details: details, page: page, applies: applies)
                reply(answer(["cookies": found.map(UserscriptCookies.object)]), nil)
            case "set":
                switch UserscriptCookies.make(object, page: page, applies: applies) {
                case .success(let cookie):
                    await store.setCookie(cookie)
                    reply(nil, nil)
                case .failure(let error):
                    reply(nil, error.message)
                }
            case "delete":
                for cookie in UserscriptCookies.deleting(await store.allCookies(), details: details, page: page, applies: applies) {
                    await store.deleteCookie(cookie)
                }
                reply(nil, nil)
            default:
                reply(nil, L("GM_cookie: unknown action"))
            }
        }
    }

    private func answer(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // MARK: Events (`poll`)

    /// Answers at once when events are waiting, else holds the reply until one comes or
    /// `UserscriptRules.pollSeconds` pass. Every reply is answered: WebKit requires it.
    private func poll(_ instance: Instance, reply: @escaping Reply) {
        if !instance.events.isEmpty {
            let events = instance.events
            instance.events = []
            return reply(answer(["events": events]), nil)
        }
        instance.waiting?(answer(["events": []]), nil)
        instance.waiting = reply
        instance.waitingSince = Date()
        startSweeper()
    }

    private func send(_ event: [String: Any], to instance: Instance) {
        if let waiting = instance.waiting {
            instance.waiting = nil
            waiting(answer(["events": [event]]), nil)
        } else if instance.events.count < 500 {
            instance.events.append(event)
        }
    }

    /// Ends an instance: its page is gone. A waiting poll is told to stop.
    private func end(_ instance: Instance) {
        instance.waiting?(answer(["events": [], "stop": true]), nil)
        instance.waiting = nil
        instances[instance.key] = nil
        for (key, task) in requests where key.hasPrefix(instance.key + ":") { task.cancel() }
    }

    private func startSweeper() {
        guard sweeper == nil else { return }
        sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                if self.sweep() { self.sweeper = nil; return }
            }
        }
    }

    /// Answers polls held too long and drops instances whose web view is gone. True when nothing waits.
    private func sweep() -> Bool {
        let now = Date()
        for instance in Array(instances.values) {
            if instance.webView == nil { end(instance); continue }
            if let waiting = instance.waiting, now.timeIntervalSince(instance.waitingSince) >= UserscriptRules.pollSeconds {
                instance.waiting = nil
                waiting(answer(["events": []]), nil)
            }
        }
        return !instances.values.contains { $0.waiting != nil }
    }

    // MARK: Values

    private func setValues(_ args: [String: Any], script: InstalledPlugin, from sender: Instance, reply: @escaping Reply) {
        guard let model, let values = args["values"] as? [String: Any] else { return reply(nil, L("GM_setValue: value not understood")) }
        var changes: [String: String?] = [:]
        for (key, value) in values {
            if value is NSNull { changes.updateValue(nil, forKey: key) } else if let text = value as? String { changes[key] = text }
            else { return reply(nil, L("GM_setValue: value not understood")) }
        }
        do {
            let changed = try UserscriptRules.apply(changes, to: model.plugins.storage(for: script.id))
            for change in changed {
                for other in instances.values where other.scriptID == script.id && other !== sender {
                    send(["type": "value", "key": change.key, "value": change.new ?? NSNull()], to: other)
                }
            }
            if !changed.isEmpty { refreshSoon(script.id) }
            reply(nil, nil)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    /// Pages loaded later start with the new values: the user scripts are made again (once per turn).
    private func refreshSoon(_ scriptID: String) {
        guard refreshing.insert(scriptID).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ids = self.refreshing
            self.refreshing = []
            self.model?.refreshBrowsers(running: ids)
        }
    }

    // MARK: Downloads (`GM_download`)

    /// Sends the task's progress to the script while it downloads, then `load` or `error` (as
    /// Tampermonkey: `onload` when the file is there).
    private func follow(_ task: UUID, id: String, instance: Instance) {
        downloads[instance.key + ":" + id] = (instance.key, task)
        guard follower == nil else { return }
        follower = Task { [weak self] in
            var last: [String: Int64] = [:]
            while !Task.isCancelled {
                guard let self, !self.downloads.isEmpty, let model = self.model else { break }
                for (key, followed) in self.downloads {
                    let id = String(key.dropFirst(followed.instance.count + 1))
                    guard let instance = self.instances[followed.instance] else { self.downloads[key] = nil; continue }
                    guard let task = model.store.task(followed.task) else {
                        self.downloads[key] = nil
                        self.send(["type": "download", "id": id, "state": "error", "error": "not_succeeded", "message": L("The download task was deleted")], to: instance)
                        continue
                    }
                    let loaded = task.entries.reduce(0) { $0 + $1.receivedBytes }
                    let total = task.expectedBytes ?? 0 // 0: unknown
                    switch TaskState.combined(task.entries.map(\.state)) {
                    case .completed, .seeding:
                        self.downloads[key] = nil
                        self.send(["type": "download", "id": id, "state": "load", "loaded": loaded, "total": total], to: instance)
                    case .failed:
                        self.downloads[key] = nil
                        self.send(["type": "download", "id": id, "state": "error", "error": "not_succeeded",
                                   "message": task.entries.compactMap(\.error).first ?? L("Download Failed")], to: instance)
                    default:
                        if last[key] != loaded {
                            last[key] = loaded
                            self.send(["type": "download", "id": id, "state": "progress", "loaded": loaded, "total": total], to: instance)
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
            self?.follower = nil
        }
    }

    // MARK: Notifications (`GM_notification`)

    /// The app's banner. Tapping it: `onclick` (with `url`, a new tab; with `highlight`, this tab);
    /// `ondone` when it goes. Indium has no system notifications yet, so only while the app is open.
    private func notify(_ args: [String: Any], script: InstalledPlugin, instance: Instance, browser: RichBrowser, tab: BrowserTab?) {
        guard let model else { return }
        let text = String((args["text"] as? String ?? "").prefix(300))
        let title = (args["title"] as? String).map { String($0.prefix(80)) } ?? script.manifest.name
        let id = String((args["id"] as? String ?? "").prefix(64))
        let url = (args["url"] as? String).flatMap(UserscriptRules.tabURL)
        let highlight = args["highlight"] as? Bool == true
        let clickable = args["clickable"] as? Bool == true || url != nil || highlight
        let seconds = (args["timeout"] as? Double).map { $0 / 1000 } ?? 4
        let key = instance.key
        var onTap: (@MainActor () -> Void)?
        if clickable {
            onTap = { [weak self, weak browser, weak tab] in
                if let browser {
                    if let url {
                        browser.open(url, activate: true, opener: tab, reason: .plugin)
                    } else if highlight, let tab {
                        browser.activate(tab)
                    }
                }
                guard let self, let instance = self.instances[key] else { return }
                self.send(["type": "notification", "id": id, "event": "click"], to: instance)
            }
        }
        let onDone: @MainActor (Bool) -> Void = { [weak self] clicked in
            guard let self, let instance = self.instances[key] else { return }
            self.send(["type": "notification", "id": id, "event": "done", "clicked": clicked], to: instance)
        }
        model.showBanner(text.isEmpty ? title : L("\(title): \(text)"), seconds: seconds, onTap: onTap, onDone: onDone)
    }

    // MARK: Menu commands

    private func menu(_ args: [String: Any], instance: Instance, browser: RichBrowser) {
        guard let id = args["id"] as? String, id.count <= 100 else { return }
        instance.menus.removeAll { $0.id == id }
        if args["op"] as? String == "register", instance.menus.count < 50 {
            let caption = String((args["caption"] as? String ?? "").prefix(100))
            instance.menus.append(MenuCommand(instance: instance.key, id: id, caption: caption.isEmpty ? id : caption,
                                              title: (args["title"] as? String).map { String($0.prefix(200)) }))
        }
        browser.scriptsChanged()
    }

    /// What a script registered on the page a web view shows (every frame), in order.
    func menuCommands(script scriptID: String, in webView: WKWebView?) -> [MenuCommand] {
        guard let webView else { return [] }
        return instances.values.filter { $0.scriptID == scriptID && $0.webView === webView }
            .sorted { $0.created < $1.created }.flatMap(\.menus)
    }

    func run(_ command: MenuCommand) {
        guard let instance = instances[command.instance] else { return }
        send(["type": "menu", "id": command.id], to: instance)
    }

    // MARK: Pages and tabs

    /// A web view loaded another page: copies of scripts that started before `since` are gone.
    func pageChanged(_ webView: WKWebView, since: Date) {
        var browsers: [RichBrowser] = []
        for instance in Array(instances.values) where instance.webView === webView && instance.created < since {
            if !instance.menus.isEmpty, let browser = instance.browser { browsers.append(browser) }
            end(instance)
        }
        browsers.forEach { $0.scriptsChanged() }
    }

    /// A tab's address changed. Without a new page (`history.pushState`, the hash) the scripts on the
    /// page stay, and those that asked (`window.onurlchange`) hear it. A new page's scripts start again
    /// (`pageChanged`): the address only counts once it is the page's (the back-forward list's).
    func urlChanged(_ webView: WKWebView) {
        guard let url = webView.url, webView.backForwardList.currentItem?.url == url else { return }
        for instance in instances.values where instance.webView === webView && instance.mainFrame && instance.url != url {
            instance.url = url
            guard let script = model?.plugins.enabledPlugins.first(where: { $0.id == instance.scriptID }),
                  script.manifest.userscript?.grants.contains("window.onurlchange") == true else { continue }
            send(["type": "urlchange", "url": url.absoluteString], to: instance)
        }
    }

    /// A tab closed: its scripts end, and a script that opened it hears about it.
    func tabClosed(_ tab: BrowserTab, webView: WKWebView?) {
        for scriptID in Array(tabData.keys) {
            tabData[scriptID]?[tab.id] = nil
            if tabData[scriptID]?.isEmpty == true { tabData[scriptID] = nil }
        }
        if let webView {
            for instance in Array(instances.values) where instance.webView === webView { end(instance) }
            mutedTabs.remove(ObjectIdentifier(webView))
            audible[ObjectIdentifier(webView)] = nil
        }
        if let opener = openedBy.removeValue(forKey: tab.id), let instance = instances[opener] {
            send(["type": "tabClosed", "tab": tab.id.uuidString], to: instance)
        }
    }
}

/// `GM_xmlhttpRequest` made by the app: the host browser's cookies (unless `anonymous`), redirects
/// only to hosts the script may reach, cookies the site sets go back to the host browser. With
/// `events`, the response's head and progress go to the script while it comes; with `stream`, the
/// body too, in pieces, and the end is an event after the last piece (the call's own reply comes
/// on another path and may arrive first).
enum UserscriptFetch {
    typealias Events = @MainActor ([String: Any]) -> Void

    @MainActor
    static func perform(_ request: UserscriptRequest, url: URL, cookieStore: WKHTTPCookieStore, route: WebProxyService.Route,
                        policy: NetworkPolicy, network: [HostPattern], pageHost: String?, events: Events?) async -> String {
        let anonymous = request.anonymous == true
        let configuration = URLSessionConfiguration.ephemeral
        var proxyKey: WebProxyKey?
        switch route {
        case .direct: break
        case let .proxy(proxy, key):
            configuration.proxyConfigurations = [proxy]
            proxyKey = key
        case .unavailable:
            return encode(["error": "error", "message": L("The local proxy isn't running. Try again later")])
        }
        // Said here because the direct way does not ask, and loopback never goes through a proxy.
        if case .refuse(let error) = Firewall.shared.screen(url, within: policy) {
            return encode(["error": "error", "message": error.localizedDescription])
        }
        let cookies = anonymous ? [] : await cookieStore.allCookies()
        guard let urlRequest = request.urlRequest(cookieHeader: BrowserRequest.cookieHeader(for: url, from: cookies)) else {
            return encode(["error": "error", "message": L("GM_xmlhttpRequest: bad URL")])
        }
        let redirects = RedirectGuard(mode: request.redirect ?? "follow", policy: policy, network: network, pageHost: pageHost,
                                      cookies: cookies, anonymous: anonymous,
                                      scriptCookie: request.headers?.keys.contains { $0.lowercased() == "cookie" } == true,
                                      origin: url)
        let stream = request.stream == true
        let id = request.id
        let transfer = Transfer(redirects: redirects, keepBody: !stream, limit: UserscriptRules.maxResponseBytes)
        transfer.proxyKey = proxyKey
        if let events {
            // Delivered in order on the main queue; the end below is queued after them.
            transfer.onHead = { http, finalURL in
                let head: [String: Any] = ["type": "xhr", "id": id, "phase": "head", "status": http.statusCode,
                                           "statusText": UserscriptRules.statusText(http.statusCode),
                                           "finalUrl": finalURL.absoluteString, "headers": UserscriptRequest.headerText(http)]
                DispatchQueue.main.async { MainActor.assumeIsolated { events(head) } }
            }
            transfer.onProgress = { loaded, total, chunk in
                var progress: [String: Any] = ["type": "xhr", "id": id, "phase": "progress", "loaded": loaded, "total": total]
                if stream, let chunk { progress["chunk"] = chunk.base64EncodedString() }
                DispatchQueue.main.async { MainActor.assumeIsolated { events(progress) } }
            }
            transfer.streaming = stream
        }
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: urlRequest)
        task.delegate = transfer
        let (data, response, failure) = await withTaskCancellationHandler {
            await transfer.run(task)
        } onCancel: {
            task.cancel()
        }

        func finish(_ object: [String: Any]) -> String {
            if stream, let events, transfer.sentHead {
                var end = object
                end["type"] = "xhr"; end["id"] = id; end["phase"] = "end"
                events(end)
                return encode(["stream": true])
            }
            return encode(object)
        }
        if let blocked = redirects.blocked {
            return finish(["error": "error", "message": L("Redirected to \(blocked.host ?? L("other sites")), which the script isn't allowed to connect to (@connect)")])
        }
        if transfer.tooLarge {
            return finish(["error": "error", "message": L("The response is larger than \(UserscriptRules.maxResponseBytes >> 20) MB")])
        }
        if let error = failure as? URLError {
            switch error.code {
            case .cancelled: return finish(["error": "abort", "message": "aborted"])
            case .timedOut: return finish(["error": "timeout", "message": "timeout"])
            default: return finish(["error": "error", "message": error.localizedDescription])
            }
        } else if let failure {
            return finish(["error": "error", "message": failure.localizedDescription])
        }
        guard let http = response as? HTTPURLResponse else { return finish(["error": "error", "message": L("Not an HTTP response")]) }
        if redirects.mode == "error", (300..<400).contains(http.statusCode) {
            return finish(["error": "error", "message": L("The server asked for a redirect (redirect: error)")])
        }
        if !anonymous {
            let set = redirects.setCookies + HTTPCookie.cookies(withResponseHeaderFields: stringHeaders(http), for: http.url ?? url)
            for cookie in set { await cookieStore.setCookie(cookie) }
        }
        return finish(["status": http.statusCode, "statusText": UserscriptRules.statusText(http.statusCode),
                       "finalUrl": (http.url ?? url).absoluteString, "headers": UserscriptRequest.headerText(http),
                       "body": stream ? "" : data.base64EncodedString()])
    }

    static func stringHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String { out[key] = "\(value)" }
        }
        return out
    }

    static func encode(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// One request on its own task: collects the body (or hands it on in pieces), says when the head
    /// came and how far it is, and leaves redirects to `RedirectGuard`. Calls come on the session's
    /// serial delegate queue.
    final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let redirects: RedirectGuard
        let keepBody: Bool
        let limit: Int
        var onHead: ((HTTPURLResponse, URL) -> Void)?
        var onProgress: ((Int64, Int64, Data?) -> Void)?
        var streaming = false
        /// Through the proxy: its own certificates (it reads HTTPS) are the ones to accept.
        var proxyKey: WebProxyKey?
        private let lock = NSLock()
        private var body = Data()
        private var pending = Data()
        private var loaded: Int64 = 0
        private var total: Int64 = -1
        private var lastProgress = Date.distantPast
        private var response: URLResponse?
        private var _tooLarge = false
        private var _sentHead = false
        private var continuation: CheckedContinuation<(Data, URLResponse?, Error?), Never>?

        init(redirects: RedirectGuard, keepBody: Bool, limit: Int) {
            self.redirects = redirects
            self.keepBody = keepBody
            self.limit = limit
        }

        var tooLarge: Bool { lock.withLock { _tooLarge } }
        var sentHead: Bool { lock.withLock { _sentHead } }

        func run(_ task: URLSessionDataTask) async -> (Data, URLResponse?, Error?) {
            await withCheckedContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            await redirects.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let proxyKey,
               let trust = challenge.protectionSpace.serverTrust, proxyKey.carries(trust) {
                return (.useCredential, URLCredential(trust: trust))
            }
            return (.performDefaultHandling, nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
            lock.withLock {
                self.response = response
                total = response.expectedContentLength
                _sentHead = onHead != nil
            }
            if let http = response as? HTTPURLResponse { onHead?(http, http.url ?? dataTask.originalRequest?.url ?? URL(string: "about:blank")!) }
            return .allow
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let report: (Int64, Int64, Data?)? = lock.withLock {
                loaded += Int64(data.count)
                if keepBody {
                    if body.count + data.count > limit { _tooLarge = true; return nil }
                    body.append(data)
                }
                if streaming { pending.append(data) }
                let now = Date()
                guard now.timeIntervalSince(lastProgress) >= 0.25 || pending.count >= 256 << 10 else { return nil }
                lastProgress = now
                defer { pending = Data() }
                return (loaded, total, streaming ? pending : nil)
            }
            if tooLarge { dataTask.cancel(); return }
            if let report { onProgress?(report.0, report.1, report.2) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (rest, continuation, body, response): (Data?, CheckedContinuation<(Data, URLResponse?, Error?), Never>?, Data, URLResponse?) = lock.withLock {
                let rest: Data? = streaming || loaded > 0 ? pending : nil
                pending = Data()
                defer { self.continuation = nil }
                return (rest, self.continuation, self.body, self.response)
            }
            if let rest, error == nil, onProgress != nil {
                let (loaded, total) = lock.withLock { (self.loaded, self.total) }
                onProgress?(loaded, total, streaming ? rest : nil)
            }
            continuation?.resume(returning: (body, response, error))
        }
    }

    /// Follows redirects only to hosts the script may reach, and sends each host only its own cookies.
    final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let mode: String
        let policy: NetworkPolicy
        let network: [HostPattern]
        let pageHost: String?
        let anonymous: Bool
        let scriptCookie: Bool
        let origin: URL
        private let lock = NSLock()
        private var cookies: [HTTPCookie]
        private var _blocked: URL?
        private var _setCookies: [HTTPCookie] = []

        init(mode: String, policy: NetworkPolicy, network: [HostPattern], pageHost: String?, cookies: [HTTPCookie], anonymous: Bool,
             scriptCookie: Bool, origin: URL) {
            self.mode = mode
            self.policy = policy
            self.network = network
            self.pageHost = pageHost
            self.cookies = cookies
            self.anonymous = anonymous
            self.scriptCookie = scriptCookie
            self.origin = origin
        }

        var blocked: URL? { lock.withLock { _blocked } }
        var setCookies: [HTTPCookie] { lock.withLock { _setCookies } }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard mode == "follow" else { return nil }
            var refused = false
            if let next = request.url, case .refuse = Firewall.shared.screen(next, within: policy) { refused = true }
            guard !refused, let next = request.url, UserscriptRules.allowsConnection(to: next, network: network, pageHost: pageHost) else {
                lock.withLock { _blocked = request.url }
                return nil
            }
            var redirected = request
            let sameHost = next.host?.lowercased() == origin.host?.lowercased()
            if !sameHost { redirected.setValue(nil, forHTTPHeaderField: "Authorization") }
            if anonymous {
                redirected.setValue(nil, forHTTPHeaderField: "Cookie")
            } else if scriptCookie {
                // The script's own Cookie header goes to its own host only.
                if !sameHost { redirected.setValue(nil, forHTTPHeaderField: "Cookie") }
            } else {
                let header: String? = lock.withLock {
                    let set = HTTPCookie.cookies(withResponseHeaderFields: UserscriptFetch.stringHeaders(response),
                                                 for: response.url ?? next)
                    _setCookies += set
                    cookies += set
                    return BrowserRequest.cookieHeader(for: next, from: cookies)
                }
                redirected.setValue(header, forHTTPHeaderField: "Cookie")
            }
            return redirected
        }
    }
}
