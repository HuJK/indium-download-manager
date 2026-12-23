import Foundation
import WebKit
import DMCore
import DMRuntime

/// The plugin's operation logic and its RichWebview (plan section 10, points 3, 4 and 8): events
/// from the tabs, and `indium.browser` / the tab objects' calls back. Plugins without operation
/// logic get no events and work as declared.
extension RichBrowser {
    /// How tabs come to be (`tabCreated`'s `reason`).
    enum TabReason: String { case user, window, link, plugin }
    /// Who closed a tab (`tabClosed`'s `by`).
    enum CloseReason: String { case user, page, plugin }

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

    /// Asks the operation logic about a download (`download` event): `off` when it says it is none
    /// (`false`), else `on`; nil when the plugin created a task for the request itself. No answer in
    /// time means `on`: the user is asked anyway.
    func askAboutDownload(_ url: URL, line: NewTaskLine?, source: WebDownloadSource, method: String,
                          from tab: BrowserTab,
                          head: (status: Int, type: String?, resumable: Bool)? = nil) async -> WebDownloadHandling? {
        guard hasOperationLogic, let host = model?.pluginService.operationHost else { return .on }
        let ref = "r_" + UUID().uuidString.prefix(8).lowercased()
        if let line { requestRefs[ref] = line }
        let scheme = url.scheme?.lowercased() ?? ""
        var response: [String: JSHostValue] = [:]
        if let name = line?.name { response["name"] = .string(name) }
        if let size = line?.size { response["size"] = .number(Double(size)) }
        if let status = head?.status { response["status"] = .number(Double(status)) }
        if let type = head?.type { response["type"] = .string(type) }
        let reissue = line != nil && (head == nil || method == "GET")
        let resume = head?.resumable ?? (line != nil)
        var headers: [String: JSHostValue] = [:]
        if let referer = tab.pageURL { headers["Referer"] = .string(referer.absoluteString) }
        let payload: [String: JSHostValue] = [
            "ref": line == nil ? .null : .string(ref), "kind": .string("download"), "by": .string(source.rawValue),
            "content": .string(["http", "https"].contains(scheme) ? "http" : ["blob", "data"].contains(scheme) ? scheme : "other"),
            "url": .string(url.absoluteString), "method": .string(method), "headers": .object(headers),
            "response": .object(response), "tab": info(tab),
            "from": .object(["page": .string(tab.id.uuidString), "url": tab.pageURL.map { .string($0.absoluteString) } ?? .null]),
            "can": .object(["reissue": .bool(reissue), "resume": .bool(resume), "background": .bool(resume)]),
        ]
        let plugin = plugin
        final class Once { var done = false }
        let once = Once()
        let isDownload: Bool = await withCheckedContinuation { continuation in
            Task { @MainActor in
                let value = await host.dispatch(plugin, "download", .object(payload))
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: value?.boolValue != false)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.downloadEventWait))
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: true)
            }
        }
        // The code lasts until the answer (plan section 10, point 4).
        if line != nil, requestRefs.removeValue(forKey: ref) == nil { return nil }
        return isDownload ? .on : .off
    }

    static let downloadEventWait: Double = 10

    /// For `tasks.create({ files: [{ ref }] })`: a download event's request, once, or a sniffed request
    /// (until its tab closes).
    func takeRequest(_ ref: String) -> PluginRequestRef? {
        if let line = requestRefs.removeValue(forKey: ref) {
            return PluginRequestRef(request: line.request, name: line.name, size: line.size)
        }
        return sniffedRequest(ref)
    }

    // MARK: indium.browser

    func perform(_ action: String, _ args: JSHostValue) async throws -> JSHostValue {
        func tab() throws -> BrowserTab {
            guard let id = args["tab"]?.stringValue, let tab = tabs.first(where: { $0.id.uuidString == id }) else {
                throw JSHostError("MessageError", "the tab is closed")
            }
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
            // 代理的兩條路): once, for a while; a page's pictures, scripts and streams are not touched.
            guard let model else { throw JSHostError("MessageError", "app 正在結束") }
            guard args["on"]?.boolValue != false else {
                model.webProxy.armBackgroundRoute(plugin.id, until: nil)
                return .bool(false)
            }
            guard model.webProxy.isProxied(plugin.id) else {
                throw JSHostError("MessageError", "這個插件的網頁沒有經過本機代理（要宣告網頁下載或嗅探），不能走背景路線")
            }
            let seconds = min(max(args["timeout"]?.doubleValue ?? 60, 5), 600)
            model.webProxy.armBackgroundRoute(plugin.id, until: Date().addingTimeInterval(seconds))
            return .bool(true)
        case "tabs":
            return .array(tabs.map(info))
        case "requests":
            // `tab.requests()`: what the proxy found on the tab's page, newest last.
            return .array(sniffedHere(try tab()).map(\.value))
        case "open":
            guard !isSingle else { throw JSHostError("MessageError", "this plugin's screen is one website: it has no tabs to open") }
            let url = try args["url"].flatMap { $0.isNull ? nil : $0 }.map { try webURL($0) }
            return info(open(url, activate: args["active"]?.boolValue ?? true, reason: .plugin))
        case "record":
            guard args["kind"]?.stringValue == "mse" else { throw JSHostError.typeError("indium.browser.record: \"mse\" is the only kind") }
            guard web.sniffs("mse") else { throw JSHostError.typeError("this plugin did not declare web.sniff \"mse\"") }
            if let on = args["on"]?.boolValue { setRecordsMedia(on) }
            return .bool(recordsMedia)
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
            activate(try tab())
        case "close":
            let tab = try tab()
            if isSingle, tab.id == tabs.first?.id { throw JSHostError("MessageError", "the website itself can't be closed, only its popups") }
            close(tab, by: .plugin)
        case "state":
            return info(try tab())
        case "evaluate":
            guard let webView = try tab().webView else { throw JSHostError("MessageError", "the tab's page is not loaded") }
            let arg = try JSONSerialization.jsonObject(with: Data((args["arg"] ?? .null).jsonString.utf8), options: .fragmentsAllowed)
            let result = try await webView.callAsyncJavaScript(args["body"]?.stringValue ?? "", arguments: ["arg": arg],
                                                               in: nil, contentWorld: BrowserScripts.world(for: plugin))
            return JSHostValue(any: result) ?? .null
        default:
            throw JSHostError.typeError("unknown browser action \(action)")
        }
        return .null
    }
}

/// `host.post(data)` from the plugin's scripts in its pages: a `message` event.
final class BrowserMessageRelay: NSObject, WKScriptMessageHandler {
    static let name = "indiumHost"
    weak var browser: RichBrowser?

    init(browser: RichBrowser) {
        self.browser = browser
    }

    /// Defines `host.post` in the scripts' world (left alone if the page has its own `host`).
    static let script = """
    (() => {
      if ('host' in window) return;
      const post = (data) => {
        const text = JSON.stringify(data === undefined ? null : data);
        if (text.length > 1048576) throw new RangeError('host.post: at most 1 MB');
        window.webkit.messageHandlers.\(name).postMessage(text);
      };
      Object.defineProperty(window, 'host', { value: Object.freeze({ post }), configurable: false });
    })();
    """

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let browser, let text = message.body as? String,
                  let tab = browser.tabs.first(where: { $0.webView === message.webView }) else { return }
            browser.send("message", ["tab": browser.info(tab), "data": (try? JSHostValue.parse(text)) ?? .null,
                                     "url": message.frameInfo.request.url.map { .string($0.absoluteString) } ?? .null,
                                     "mainFrame": .bool(message.frameInfo.isMainFrame)])
        }
    }
}
