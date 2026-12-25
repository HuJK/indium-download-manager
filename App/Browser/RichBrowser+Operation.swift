import Foundation
import WebKit
import DMApple
import DMCore
import DMRuntime

/// The plugin's operation logic and its RichWebview (plan section 10, points 3, 4 and 8): events
/// from the tabs, and `indium.browser` / the tab objects' calls back. Plugins without operation
/// logic get no events and work as declared.
extension RichBrowser {
    /// How tabs come to be (`tabCreated`'s `reason`).
    enum TabReason: String { case user, window, link, plugin }
    /// Who closed a tab (`tabClosed`'s `by`).
    enum CloseReason: String {
        case user, page, plugin
        /// The task that owned its page is over.
        case task
    }

    var hasOperationLogic: Bool {
        guard let area = plugin.manifest.operation else { return false }
        return area.env == "js" && area.entry != nil
    }

    var toolbar: [PluginToolbarItem] { plugin.manifest.operation?.browser?.toolbar ?? [] }

    /// Sends an event; the answer is not waited for. Events keep their order (`post`, one at a time).
    func send(_ event: String, _ payload: [String: JSHostValue]) {
        guard hasOperationLogic, let host = model?.pluginService.operationHost else { return }
        let plugin = plugin
        let previous = eventChain
        eventChain = Task {
            await previous?.value
            await host.post(plugin, event, .object(payload))
        }
    }

    /// A tab as the operation logic sees it (it becomes a tab object there).
    func info(_ tab: BrowserTab) -> JSHostValue {
        var object: [String: JSHostValue] = [
            "id": .string(tab.id.uuidString), "title": .string(tab.title), "loading": .bool(tab.isLoading),
            "active": .bool(tab.id == activeID), "progress": .number(tab.progress), "discarded": .bool(tab.webView == nil),
            "task": .bool(tab.isHandedOver),
        ]
        object["url"] = (tab.pageURL ?? tab.restoreURL ?? tab.requestedURL).map { .string($0.absoluteString) } ?? .null
        return .object(object)
    }

    func tabCreated(_ tab: BrowserTab, reason: TabReason, url: URL?, opener: BrowserTab?) {
        var payload: [String: JSHostValue] = ["tab": info(tab), "reason": .string(reason.rawValue)]
        payload["url"] = url.map { .string($0.absoluteString) } ?? .null
        payload["opener"] = opener.map(info) ?? .null
        send("tabCreated", payload)
    }

    /// `navigation`: a page finished loading or failed.
    func navigated(_ tab: BrowserTab, _ state: String, error: Error? = nil) {
        var payload: [String: JSHostValue] = ["tab": info(tab), "state": .string(state)]
        if let error { payload["error"] = .string(error.localizedDescription) }
        send("navigation", payload)
        tab.program?.navigated(state, error?.localizedDescription)
    }

    /// A toolbar button without a panel.
    func pressed(_ item: PluginToolbarItem) {
        send("toolbar", ["button": .string(item.id), "tab": active.map(info) ?? .null])
    }

    /// The plugin's own long-press items (`linkMenu` entries other than the app's `download`).
    var customLinkMenu: [PluginLinkMenuItem] {
        guard hasOperationLogic else { return [] }
        return (web.linkMenu ?? []).filter { $0.id != "download" && ($0.contexts?.contains("link") ?? true) }
    }

    // MARK: Download events (plan section 10, point 4)

    /// What the operation logic did about a `download` event.
    enum DownloadAnswer {
        /// It asked for a task: its window has the request now.
        case taken
        /// It made none: not a download, for the page.
        case left
        /// It could not say (no handler, an error, too slow, the app is in the background): the app goes by what every
        /// browser does.
        case unanswered
    }

    /// Tells the operation logic about a download, or about a response that might be one (`asked` false), which is for
    /// it to say: it makes a task with the event's `ref`, or none.
    func tell(_ url: URL, line: EngineOffer?, handle: HeldResponse? = nil, response head: PageResponse? = nil, resumable: Bool? = nil,
              asked: Bool, source: WebDownloadSource, method: String, from tab: BrowserTab) async -> DownloadAnswer {
        // No task can be asked for from the background: the app's own window waits for the user to be back.
        guard hasOperationLogic, let model, model.isInForeground, let host = model.pluginService.operationHost else { return .unanswered }
        let ref = "r_" + UUID().uuidString.prefix(8).lowercased()
        let reissue = line != nil && method == "GET"
        requestRefs[ref] = PluginRequestRef(request: line?.request ?? handle?.request ?? TaskRequest(url: url), name: line?.name ?? handle?.name, size: line?.size,
                                            engine: line == nil ? handle?.engine.id : nil, handle: handle, reissue: reissue)
        let scheme = url.scheme?.lowercased() ?? ""
        var response: [String: JSHostValue] = [:]
        if let name = line?.name { response["name"] = .string(name) }
        if let size = line?.size { response["size"] = .number(Double(size)) }
        if let head {
            response["status"] = .number(Double(head.status))
            response["type"] = head.type.map { .string($0) }
            response["attachment"] = .bool(head.isAttachment)
            response["canShow"] = .bool(head.canShow)
        }
        let resume = resumable ?? (line != nil)
        var headers: [String: JSHostValue] = [:]
        if let referer = tab.pageURL { headers["Referer"] = .string(referer.absoluteString) }
        let payload: [String: JSHostValue] = [
            "ref": .string(ref), "kind": .string("download"), "asked": .bool(asked), "by": .string(source.rawValue),
            "content": .string(["http", "https"].contains(scheme) ? "http" : ["blob", "data"].contains(scheme) ? scheme : "other"),
            "url": .string(scheme == "data" ? "data:" : url.absoluteString), "method": .string(method), "headers": .object(headers),
            "response": .object(response), "tab": info(tab),
            "from": .object(["page": .string(tab.id.uuidString), "url": tab.pageURL.map { .string($0.absoluteString) } ?? .null]),
            "can": .object(["reissue": .bool(reissue), "resume": .bool(resume), "background": .bool(resume)]),
        ]
        let plugin = plugin
        final class Once {
            var answer: CheckedContinuation<Bool, Never>?
            func finish(_ heard: Bool) {
                answer?.resume(returning: heard)
                answer = nil
            }
        }
        let heard = await withCheckedContinuation { answer in
            let once = Once()
            once.answer = answer
            // A task was asked for: whether the user agrees is for its window, however long that takes.
            whenTaken[ref] = { once.finish(true) }
            Task { @MainActor in once.finish(await host.heard(plugin, "download", .object(payload))) }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.downloadEventWait))
                once.finish(false)
            }
        }
        whenTaken[ref] = nil
        // The code lasts until the answer (plan section 10, point 4).
        if requestRefs.removeValue(forKey: ref) == nil { return .taken }
        return heard ? .left : .unanswered
    }

    static let downloadEventWait: Double = 5

    /// Whether a page may leave for another app that takes this link (`web.openApps`). `openApp`: the operation logic says;
    /// WebKit waits for it, so not for long.
    func mayLeave(for url: URL, from tab: BrowserTab) async -> Bool {
        guard !tab.isHandedOver else { return false }
        switch web.leaving {
        case .off: return false
        case .on: return true
        case .event:
            guard hasOperationLogic, let host = model?.pluginService.operationHost else { return false }
            let plugin = plugin, payload: JSHostValue = .object(["url": .string(url.absoluteString), "tab": info(tab)])
            return await withCheckedContinuation { answer in
                var waiting: CheckedContinuation<Bool, Never>? = answer
                func finish(_ yes: Bool) {
                    waiting?.resume(returning: yes)
                    waiting = nil
                }
                Task { @MainActor in finish(await host.dispatch(plugin, "openApp", payload)?.boolValue == true) }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(Self.downloadEventWait))
                    finish(false)
                }
            }
        }
    }

    /// `mediaSource`: a page wants to play through a media source while MSE recording is on. The operation
    /// logic makes a task with its code, or does not; then the page plays by itself.
    func offer(_ handle: MediaSourceHandle, from tab: BrowserTab) async {
        guard hasOperationLogic, let host = model?.pluginService.operationHost else { return handle.release() }
        let ref = "m_" + UUID().uuidString.prefix(8).lowercased()
        requestRefs[ref] = PluginRequestRef(request: handle.request, name: MediaSourceHandle.file(handle.title),
                                            engine: handle.engine.id, handle: handle, reissue: false)
        await host.dispatch(plugin, "mediaSource", .object([
            "ref": .string(ref), "kind": .string("mediaSource"), "title": .string(handle.title), "tab": info(tab),
            "url": tab.pageURL.map { .string($0.absoluteString) } ?? .null,
        ]))
        if requestRefs.removeValue(forKey: ref) != nil { handle.release() }
    }

    /// `fullscreen`: a video is about to go full screen, and waits. The operation logic makes a task with its code, or does
    /// not. Whether there is one.
    func offer(_ request: PluginRequestRef, media: String, url: URL? = nil, type: String? = nil, size: Int64? = nil, title: String?,
               duration: Double?, position: Double?, from tab: BrowserTab) async -> Bool {
        guard hasOperationLogic, let model, model.isInForeground, let host = model.pluginService.operationHost else {
            request.handle?.release()
            return false
        }
        let ref = "f_" + UUID().uuidString.prefix(8).lowercased(), plugin = plugin
        var response: [String: JSHostValue] = [:]
        if let type { response["type"] = .string(type) }
        if let size { response["size"] = .number(Double(size)) }
        let title = [title, tab.title].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        let payload: JSHostValue = .object([
            "ref": .string(ref), "kind": .string("fullscreen"), "media": .string(media), "url": url.map { .string($0.absoluteString) } ?? .null,
            "title": .string(title ?? ""), "duration": duration.map { .number($0) } ?? .null, "currentTime": position.map { .number($0) } ?? .null,
            "response": .object(response), "tab": info(tab),
        ])
        return await withCheckedContinuation { answer in
            var waiting: CheckedContinuation<Bool, Never>? = answer
            func finish(_ isMade: Bool) {
                waiting?.resume(returning: isMade)
                waiting = nil
            }
            var request = request
            request.answered = { finish($0) }
            requestRefs[ref] = request
            Task { @MainActor in
                await host.dispatch(plugin, "fullscreen", payload)
                // Nobody wanted it. Taken, the task's window answers.
                guard let left = requestRefs.removeValue(forKey: ref) else { return }
                left.handle?.release()
                finish(false)
            }
        }
    }

    /// For `tasks.create({ files: [{ ref }] })`: a download event's request, once, or a sniffed request
    /// (until its tab closes).
    func takeRequest(_ ref: String) throws -> PluginRequestRef? {
        if ref.hasPrefix("tab:") { return try page(String(ref.dropFirst(4))) }
        if let kept = requestRefs.removeValue(forKey: ref) {
            whenTaken[ref]?()
            return kept
        }
        return sniffedRequest(ref)
    }

    /// `{ webview: tab }`: the page itself, for the plugin's own engine.
    private func page(_ id: String) throws -> PluginRequestRef {
        guard let engine = plugin.engineRef, EngineDeclaration.plugin(plugin)?.form(with: .webview) != nil else {
            throw JSHostError.typeError("this plugin's engine takes no web pages (\"webview\" in its parameters)")
        }
        guard let tab = tabs.first(where: { $0.id.uuidString == id }) else {
            throw JSHostError("MessageError", "the tab is closed, or a task has it already")
        }
        guard tab.webView != nil, tab.pageURL != nil else { throw JSHostError("MessageError", "the tab's page is not loaded") }
        let handle = WebViewHandle(tab, browser: self, engine: engine)
        return PluginRequestRef(request: handle.request, name: FileNames.sanitize(handle.title, fallback: "download"), engine: engine.id, handle: handle, reissue: false)
    }

    // MARK: indium.browser

    func perform(_ action: String, _ args: JSHostValue) async throws -> JSHostValue {
        func tab() throws -> BrowserTab {
            guard let id = args["tab"]?.stringValue, let tab = (tabs + taskTabs).first(where: { $0.id.uuidString == id }) else {
                throw JSHostError("MessageError", "the tab is closed")
            }
            return tab
        }
        /// For what is the owner's to do: a task's page is neither closed nor shown by the plugin.
        func ownTab() throws -> BrowserTab {
            let tab = try tab()
            guard !tab.isHandedOver else { throw JSHostError("MessageError", "this page belongs to a task") }
            return tab
        }
        func webURL(_ value: JSHostValue?) throws -> URL {
            guard let text = value?.stringValue, let url = URL(string: text),
                  ["http", "https", "about"].contains(url.scheme?.lowercased() ?? "") else {
                throw JSHostError.typeError("an http(s) URL is needed")
            }
            return url
        }
        func button() throws -> PluginToolbarItem {
            guard let id = args["button"]?.stringValue, let item = toolbar.first(where: { $0.id == id }) else {
                throw JSHostError.typeError("no such toolbar button")
            }
            return item
        }
        switch action {
        case "backgroundRoute":
            // The next navigation of the plugin's pages goes to the background session (plan section 10,
            // the proxy's two routes): once, for a while; a page's pictures, scripts and streams are not touched.
            guard let model else { throw JSHostError("MessageError", L("The app is closing")) }
            guard args["on"]?.boolValue != false else {
                model.webProxy.armBackgroundRoute(plugin.id, until: nil)
                return .bool(false)
            }
            guard model.webProxy.isProxied(plugin.id) else {
                throw JSHostError("MessageError", L("This plug-in's pages don't go through the local proxy (it has to declare page downloads or sniffing), so the background route can't be used"))
            }
            let seconds = min(max(args["timeout"]?.doubleValue ?? 60, 5), 600)
            model.webProxy.armBackgroundRoute(plugin.id, until: Date().addingTimeInterval(seconds))
            return .bool(true)
        case "tabs":
            return .array((tabs + taskTabs).map(info))
        case "requests":
            // `tab.requests()`: what the proxy found on the tab's page, newest last.
            let tab = try tab(), playing = tab.webView.map { videos.playing(in: $0) } ?? []
            let now = Set(playing.compactMap { found($0, in: tab)?.ref })
            return .array(sniffedHere(tab).map { item in
                guard case .object(var value) = item.value else { return item.value }
                value["playing"] = .bool(now.contains(item.ref))
                return .object(value)
            })
        case "open":
            guard !isSingle else { throw JSHostError("MessageError", "this plugin's screen is one website: it has no tabs to open") }
            let url = try args["url"].flatMap { $0.isNull ? nil : $0 }.map { try webURL($0) }
            return info(open(url, activate: args["active"]?.boolValue ?? true, reason: .plugin))
        case "record":
            guard args["kind"]?.stringValue == "mse" else { throw JSHostError.typeError("indium.browser.record: \"mse\" is the only kind") }
            guard web.sniffs("mse") else { throw JSHostError.typeError("this plugin did not declare web.sniff \"mse\"") }
            if let on = args["on"]?.boolValue { setRecordsMedia(on) }
            return recordsMedia.map { .bool($0) } ?? .null
        case "detect":
            guard args["kind"]?.stringValue == "fullscreen" else { throw JSHostError.typeError("indium.browser.detect: \"fullscreen\" is the only kind") }
            guard web.sniffs("fullscreen") else { throw JSHostError.typeError("this plugin did not declare web.sniff \"fullscreen\"") }
            if let on = args["on"]?.boolValue { setDetectsFullscreen(on) }
            return detectsFullscreen.map { .bool($0) } ?? .null
        case "present":
            guard model?.runningPlugin?.id == plugin.id else { throw JSHostError("MessageError", "the plugin's screen is not open") }
            panel = nil
            presentRequests += 1
            return .null
        case "setBadge":
            let item = try button()
            let text = args["text"]?.stringValue ?? ""
            badges[item.id] = text.isEmpty ? nil : String(text.prefix(4))
            return .null
        case "openPanel":
            let item = try button()
            guard item.panel != nil else { throw JSHostError.typeError("this button has no panel") }
            guard isPresented else { throw JSHostError("MessageError", "the browser is not on screen") }
            panel = item
            return .null
        case "closePanel":
            panel = nil
            return .null
        case "navigate":
            try tab().load(try webURL(args["url"]))
        case "reload":
            try tab().webView?.reload()
        case "back":
            try tab().webView?.goBack()
        case "forward":
            try tab().webView?.goForward()
        case "stop":
            try tab().webView?.stopLoading()
        case "activate":
            activate(try ownTab())
        case "close":
            let tab = try ownTab()
            if isSingle, tab.id == tabs.first?.id { throw JSHostError("MessageError", "the website itself can't be closed, only its popups") }
            close(tab, by: .plugin)
        case "state":
            return info(try tab())
        case "evaluate":
            guard let webView = try tab().webView else { throw JSHostError("MessageError", "the tab's page is not loaded") }
            return try await webView.evaluate(args["body"]?.stringValue ?? "", arg: args["arg"] ?? .null, in: BrowserScripts.world(for: plugin))
        default:
            throw JSHostError.typeError("unknown browser action \(action)")
        }
        return .null
    }
}
