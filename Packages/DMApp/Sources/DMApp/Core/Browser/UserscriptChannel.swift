import Foundation
import DMCore
import DMWeb

/// The app's end of a userscript's `GM_*` (plan section 14, userscript compatibility). One listener per script and tab
/// configuration: in the script's own world under a fixed name, or in the page's world under a random name
/// (`RichBrowser.channelName`). Messages and replies are JSON text; what a script may do is decided by `UserscriptRules`.
@MainActor
enum UserscriptChannel {
    /// The listener's name in a script's own world (nothing else runs there).
    static let isolatedName = "indiumGM"

    static func listen(on content: any WebContent, _ name: String, in world: WebWorld, browser: RichBrowser, scriptID: String) {
        content.answer(name, in: world) { [weak browser] page, message, reply in
            guard let browser, let hub = browser.model?.userscripts else { return reply(nil, L("Indium: this browser is closed")) }
            hub.handle(message, from: page, scriptID: scriptID, browser: browser, reply: reply)
        }
    }
}

/// Where the channels meet: each running copy of a script (one per page and frame, an "instance"),
/// the events waiting for it, the menu commands it registered and the requests it is making.
@MainActor
final class UserscriptHub {
    typealias Reply = @MainActor (Any?, String?) -> Void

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
        weak var page: (any BrowserPage)?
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

        init(key: String, scriptID: String, browser: RichBrowser, page: any BrowserPage, mainFrame: Bool, url: URL?) {
            self.key = key
            self.scriptID = scriptID
            self.browser = browser
            self.page = page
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

    func handle(_ message: WebMessage, from page: any BrowserPage, scriptID: String, browser: RichBrowser, reply: @escaping Reply) {
        guard let text = message.body as? String,
              let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let name = object["cmd"] as? String, let command = UserscriptRules.Command(rawValue: name),
              let instanceID = object["instance"] as? String, (1...64).contains(instanceID.count) else {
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
        let instance = self.instance(scriptID + ":" + instanceID, scriptID: scriptID, browser: browser, page: page,
                                     frame: message.frame)
        let tab = browser.tab(of: page) // a task's page too: its scripts go on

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
            let pageHost = message.frame.host
            guard UserscriptRules.allowsConnection(to: url, network: network, pageHost: pageHost) else {
                return reply(answer(["error": "error", "message":
                    L("\"\(script.manifest.name)\" isn't allowed to connect to \(url.host ?? request.url) (@connect)")]), nil)
            }
            let key = instance.key + ":" + request.id
            let store = browser.profile
            // The page's network: through the proxy when it keeps the host's cookies (they go along,
            // the script never sees them). Without cookies there is nothing to keep.
            // The script's own rules, and those of the plugin whose page it runs in.
            let policy = NetworkPolicy(layers: []).adding(script.pagePolicy.layers).adding(browser.plugin.pagePolicy.layers)
            let route: WebProxyService.Route = browser.model?.webProxy
                .route(login: request.anonymous == true ? nil : browser.plugin, under: policy) ?? .unavailable
            var events: (@MainActor ([String: Any]) -> Void)?
            if request.events == true || request.stream == true {
                events = { [weak self, weak instance] (event: [String: Any]) in
                    guard let self, let instance else { return }
                    self.send(event, to: instance)
                }
            }
            requests[key] = Task { [weak self] in
                let result = await model.platform.fetch(ScriptFetch(request: request, url: url, profile: store, route: route, policy: policy, network: network,
                                                                    pageHost: pageHost, events: events))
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
            guard message.frame.isMain, let tab else { return reply(nil, L("window.close: only the page itself can close its tab")) }
            guard !tab.isHandedOver else { return reply(nil, L("window.close: this page belongs to a task")) }
            guard browser.tabs.count > 1 else { return reply(nil, L("window.close: the last tab can't be closed")) }
            browser.close(tab, by: .plugin)
            reply(nil, nil)
        case .focusSelf:
            if let tab, !tab.isHandedOver { browser.activate(tab) }
            reply(nil, nil)
        case .cookie:
            cookie(args, script: script, page: message.frame.url ?? instance.url, browser: browser, reply: reply)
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
            audio(args, instance: instance, page: page, reply: reply)
        case .clipboard:
            let data = String((args["data"] as? String ?? "").prefix(1 << 20))
            model.platform.copy(data, html: args["type"] as? String == "html")
            reply(nil, nil)
        }
    }

    private func instance(_ key: String, scriptID: String, browser: RichBrowser, page: any BrowserPage,
                          frame: PageFrame) -> Instance {
        if let existing = instances[key], existing.page === page { return existing }
        let created = Instance(key: key, scriptID: scriptID, browser: browser, page: page,
                               mainFrame: frame.isMain, url: frame.isMain ? page.url : nil)
        instances[key] = created
        return created
    }

    private func decode<T: Decodable>(_ type: T.Type, _ args: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: args) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// `GM_audio`: the tab's mute state, kept here; the copies of scripts with `GM_audio` in the tab
    /// mute their pages' media (`start` tells a new page). Audible: WebKit says the tab plays media.
    private func audio(_ args: [String: Any], instance: Instance, page: any BrowserPage, reply: @escaping Reply) {
        let tab = ObjectIdentifier(page)
        switch args["action"] as? String {
        case "start":
            instance.hearsAudio = true
            reply(answer(["muted": mutedTabs.contains(tab)]), nil)
        case "setMute":
            guard let muted = args["isMuted"] as? Bool else { return reply(nil, L("GM_audio.setMute: isMuted is missing")) }
            if muted != mutedTabs.contains(tab) {
                if muted { mutedTabs.insert(tab) } else { mutedTabs.remove(tab) }
                broadcastAudio(["muted": muted ? "extension" : false], in: page)
            }
            reply(nil, nil)
        case "getState":
            let muted = mutedTabs.contains(tab)
            Task {
                let playing = await page.isPlaying()
                var state: [String: Any] = ["isMuted": muted, "isAudible": playing]
                if muted { state["muteReason"] = "extension" }
                reply(answer(state), nil)
            }
        case "check":
            reply(nil, nil)
            Task {
                let playing = await page.isPlaying()
                guard self.audible[tab] != playing else { return }
                self.audible[tab] = playing
                self.broadcastAudio(["audible": playing], in: page)
            }
        default:
            reply(nil, L("GM_audio: unknown action"))
        }
    }

    private func broadcastAudio(_ change: [String: Any], in page: any BrowserPage) {
        var event = change
        event["type"] = "audio"
        for instance in instances.values where instance.page === page && instance.hearsAudio { send(event, to: instance) }
    }

    /// `GM_cookie`: the cookies of the browser's web views (`UserscriptCookies` says which).
    private func cookie(_ args: [String: Any], script: InstalledPlugin, page: URL?, browser: RichBrowser, reply: @escaping Reply) {
        let rules = script.manifest.attachedScripts
        let applies = { (url: URL) in rules.contains { $0.applies(to: url) } }
        let object = args["details"] as? [String: Any] ?? [:]
        let details = UserscriptCookies.Details(object)
        let store = browser.profile
        Task {
            switch args["action"] as? String {
            case "list":
                let found = UserscriptCookies.list(await store.cookies(), details: details, page: page, applies: applies)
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
                for cookie in UserscriptCookies.deleting(await store.cookies(), details: details, page: page, applies: applies) {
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
            if instance.page == nil { end(instance); continue }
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
        model.showBanner(text.isEmpty ? title : L("\(title): \(text)"), about: browser.plugin.id, seconds: seconds, onTap: onTap, onDone: onDone)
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

    /// What a script registered on a page (every frame), in order.
    func menuCommands(script scriptID: String, in page: (any BrowserPage)?) -> [MenuCommand] {
        guard let page else { return [] }
        return instances.values.filter { $0.scriptID == scriptID && $0.page === page }
            .sorted { $0.created < $1.created }.flatMap(\.menus)
    }

    func run(_ command: MenuCommand) {
        guard let instance = instances[command.instance] else { return }
        send(["type": "menu", "id": command.id], to: instance)
    }

    // MARK: Pages and tabs

    /// A web view loaded another page: copies of scripts that started before `since` are gone.
    func pageChanged(_ page: any BrowserPage, since: Date) {
        var browsers: [RichBrowser] = []
        for instance in Array(instances.values) where instance.page === page && instance.created < since {
            if !instance.menus.isEmpty, let browser = instance.browser { browsers.append(browser) }
            end(instance)
        }
        browsers.forEach { $0.scriptsChanged() }
    }

    /// A tab's address changed. Without a new page (`history.pushState`, the hash) the scripts on the
    /// page stay, and those that asked (`window.onurlchange`) hear it. A new page's scripts start again
    /// (`pageChanged`): the address only counts once it is the page's (the back-forward list's).
    func urlChanged(_ page: any BrowserPage) {
        guard let url = page.url, page.documentURL == url else { return }
        for instance in instances.values where instance.page === page && instance.mainFrame && instance.url != url {
            instance.url = url
            guard let script = model?.plugins.enabledPlugins.first(where: { $0.id == instance.scriptID }),
                  script.manifest.userscript?.grants.contains("window.onurlchange") == true else { continue }
            send(["type": "urlchange", "url": url.absoluteString], to: instance)
        }
    }

    /// A tab closed: its scripts end, and a script that opened it hears about it.
    func tabClosed(_ tab: BrowserTab) {
        for scriptID in Array(tabData.keys) {
            tabData[scriptID]?[tab.id] = nil
            if tabData[scriptID]?.isEmpty == true { tabData[scriptID] = nil }
        }
        if let page = tab.page {
            for instance in Array(instances.values) where instance.page === page { end(instance) }
            mutedTabs.remove(ObjectIdentifier(page))
            audible[ObjectIdentifier(page)] = nil
        }
        if let opener = openedBy.removeValue(forKey: tab.id), let instance = instances[opener] {
            send(["type": "tabClosed", "tab": tab.id.uuidString], to: instance)
        }
    }
}
