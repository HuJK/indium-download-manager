import DMApple
import DMCore
import DMRuntime
import UIKit
import WebKit

// The app's half of the pages plugins' programs work with (docs/architecture-next.md, the three gaps): those they open
// themselves, which nobody sees, and tabs of the plugin's browser that moved into a task.

/// Opens pages for programs, and knows them apart from the browsers' tabs: all of a plugin's pages go through the
/// same proxy.
@MainActor
final class ProgramPages {
    weak var model: AppModel?
    private struct Entry { weak var page: ProgramWebPage? }
    private var opened: [Entry] = []

    func open(_ order: ProgramPageOrder) throws -> any ProgramPage {
        guard let model else { throw JSHostError("NotSupportedError", L("The app is closing")) }
        let id = order.plugin.id
        let page = model.webPages.open(order, profile: model.plugins.webDataStoreID(for: id), store: model.dataStore(for: id),
                                       agentSuffix: RichBrowser.safariUserAgentSuffix) { [weak model] in
            model?.plugins.plugin(id)?.pagePolicy ?? .denyAll
        }
        OpenedPage.add(to: page, model: model)
        opened.removeAll { $0.page == nil || $0.page?.page.isClosed == true }
        opened.append(Entry(page: page))
        return page
    }

    /// Whether a request of a plugin's pages comes from one of these: the browser has no say in it then.
    func sent(_ request: (url: URL?, document: Bool, referrer: URL?), of plugin: String) -> Bool {
        opened.contains { entry in
            guard let page = entry.page, !page.page.isClosed, page.order.plugin.id == plugin else { return false }
            if request.document, request.url != nil, page.page.requestedURL == request.url || page.url == request.url { return true }
            guard let referrer = request.referrer, let url = page.url else { return false }
            return RichBrowser.origin(referrer) == RichBrowser.origin(url)
        }
    }
}

/// What a program's page wants saved: the program hears of it, and makes a subtask of it or not. The user agreed to
/// the program's task already, so no window asks.
@MainActor
final class ProgramDownloads: PluginWebPageDownloads {
    private weak var model: AppModel?
    private let tell: @MainActor (ProgramPageEvent) -> Void
    /// Requests that cannot be made again, by their address: a response does not say how it was asked for.
    private var posted: [URL: URLRequest] = [:]
    /// The downloads WebKit is about to make, and the subtasks they are for.
    private var expected: [(url: URL?, task: UUID)] = []

    init(_ model: AppModel?, tell: @escaping @MainActor (ProgramPageEvent) -> Void) {
        self.model = model
        self.tell = tell
    }

    func decide(_ action: WKNavigationAction, in webView: WKWebView) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .allow }
        if RichBrowser.peerSchemes.contains(url.scheme?.lowercased() ?? "") {
            let link = Ed2kLink(url)?.url ?? url
            tell(.found(kind: "download", PluginRequestRef(request: TaskRequest(url: link)), details: ["url": .string(LinkText.text(of: link)), "content": "other"]))
            return .cancel
        }
        posted[url] = BrowserRequest.canReplay(action.request) ? nil : action.request
        guard action.shouldPerformDownload else { return .allow }
        return await take(action.request, name: nil, size: nil, type: nil, in: webView) ? .download : .cancel
    }

    func decide(_ response: WKNavigationResponse, in webView: WKWebView) async -> WKNavigationResponsePolicy {
        guard let url = response.response.url else { return .allow }
        // An error is not a file, whatever the address looks like.
        if let status = (response.response as? HTTPURLResponse)?.statusCode, status >= 400 { return .allow }
        guard PageResponse(response).isFile else { return .allow }
        let size = response.response.expectedContentLength
        return await take(posted[url] ?? URLRequest(url: url), name: response.response.suggestedFilename, size: size > 0 ? size : nil,
                          type: response.response.mimeType, in: webView) ? .download : .cancel
    }

    func began(_ download: WKDownload) {
        let url = download.originalRequest?.url
        guard let model, let i = expected.firstIndex(where: { $0.url == url }) ?? expected.indices.first else { return download.cancel { _ in } }
        model.webObjectEngine.adopt(download, task: expected.remove(at: i).task)
    }

    /// Whether WebKit is to save it: only what cannot be asked for again, once a subtask has it.
    private func take(_ request: URLRequest, name: String?, size: Int64?, type: String?, in webView: WKWebView) async -> Bool {
        guard let url = request.url else { return false }
        let scheme = url.scheme?.lowercased() ?? ""
        var details: [String: JSHostValue] = ["url": .string(scheme == "data" ? "data:" : url.absoluteString), "method": .string(request.httpMethod ?? "GET"),
                                              "content": .string(["blob", "data"].contains(scheme) ? scheme : "http")]
        if let name { details["name"] = .string(name) }
        if let size { details["size"] = .number(Double(size)) }
        if let type { details["mime"] = .string(type) }
        if BrowserRequest.canReplay(request) {
            let referer = webView.backForwardList.currentItem?.url
            // Never wait for the web view inside a policy decision: WebKit is blocked until it has the answer.
            Task { [tell] in
                let agent = try? await webView.evaluateJavaScript("navigator.userAgent") as? String
                // The login stays out of it: the engine reads the plugin's store when it asks.
                var again = BrowserRequest.makeRequest(url: url, referer: referer, userAgent: agent, cookies: [])
                again.cookies = TaskRequest.jar
                tell(.found(kind: "download", PluginRequestRef(request: again, name: name ?? FileNames.name(from: url), size: size), details: details))
            }
            return false
        }
        let held = HeldResponse.made(by: url, method: request.httpMethod ?? "GET")
        tell(.found(kind: "download", PluginRequestRef(request: held.request, name: name, size: size, engine: held.engine.id, handle: held, reissue: false),
                    details: details))
        guard case .taken(let task, _) = await held.wait() else { return false }
        expected.append((url, task))
        return true
    }
}

/// What the app adds to a page a program opened: downloads, and recording. It lives as long as the page is open, which
/// may be longer than its program has it.
@MainActor
private final class OpenedPage: RecordablePage {
    private weak var page: ProgramWebPage?
    private let opened: PluginWebPage
    private var isMoved = false
    private weak var model: AppModel?
    private let downloads: ProgramDownloads
    private var observation: NSKeyValueObservation?
    private var hook: MediaSourceHook?
    var titled: [ObjectIdentifier: (String) -> Void] = [:]

    static func add(to page: ProgramWebPage, model: AppModel) {
        let added = OpenedPage(page, model: model)
        page.page.whenClosed { added.closed() }
    }

    private init(_ page: ProgramWebPage, model: AppModel) {
        self.page = page
        opened = page.page
        self.model = model
        downloads = ProgramDownloads(model) { [weak page] in page?.onEvent?($0) }
        page.page.downloads = downloads
        page.onRecord = { [weak self] in self?.record($0) }
        page.onDied = { [weak self] in
            if let self { self.model?.recordings.pageGone(self) }
        }
        observation = page.page.webView.observe(\.title) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                guard let self, let title = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return }
                self.titled.values.forEach { $0(title) }
            }
        }
    }

    private func closed() {
        observation = nil
        hook?.closed(opened.webView, keep: isMoved)
    }

    private func record(_ on: Bool) {
        guard let page, let model else { return }
        if on, hook == nil {
            let made = MediaSourceHook(model: model) { [weak self] _ in self }
            made.listen(on: page.page.webView.configuration.userContentController)
            hook = made
        }
        page.extraScripts = on ? [hook!.script(asks: true, keeps: false)] : []
    }

    // MARK: RecordablePage

    var webView: WKWebView? { opened.isClosed ? nil : opened.webView }
    var title: String { opened.webView.title ?? "" }
    var pageURL: URL? { opened.webView.url }
    var mayMove: Bool { !isMoved && !opened.isClosed && page != nil }
    func offer(_ handle: MediaSourceHandle) async {
        if let hear = page?.onEvent { hear(.mediaSource(handle)) } else { handle.release() }
    }
    func handOver() {
        isMoved = true
        page?.isMoved = true
    }
    func taskEnded() { if let page { page.close(by: "task") } else { opened.close() } }
}

/// A tab of the plugin's browser that moved into one of the plugin's own tasks, with its web view as it is. The browser
/// goes on delegating for it; what whole pages it may load, and what it wants saved, is the task's now.
@MainActor
final class TabPage: ProgramPage {
    let tab: BrowserTab
    /// Kept: the plugin may be updated while its task has the page.
    private let browser: RichBrowser
    private let order: ProgramPageOrder
    let isGiven = true
    var isMoved = false
    var onEvent: ((ProgramPageEvent) -> Void)?
    private(set) var isOver = false
    private(set) lazy var downloads = ProgramDownloads(browser.model) { [weak self] in self?.onEvent?($0) }
    private let loading = PageLoadWaiter()
    private var added: [WKUserScript] = []

    init(_ tab: BrowserTab, browser: RichBrowser, rules: [FirewallRules]) {
        self.tab = tab
        self.browser = browser
        order = ProgramPageOrder(plugin: browser.plugin, web: browser.web, rules: rules)
    }

    var id: String { tab.id.uuidString }
    var url: URL? { tab.pageURL }
    var title: String { tab.title }
    var isLoading: Bool { tab.isLoading }
    private var world: WKContentWorld { BrowserScripts.world(for: browser.plugin) }

    private func webView() throws -> WKWebView {
        guard !isOver, let webView = tab.webView else { throw JSHostError("InvalidStateError", "the page is closed") }
        return webView
    }

    /// Whether the whole page may go there: asked for every navigation, whoever starts it.
    func check(_ url: URL) async throws {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        try await order.check(url, browser.model?.plugins.plugin(browser.plugin.id)?.pagePolicy ?? .denyAll)
    }

    func navigate(_ url: URL, timeout: TimeInterval, until: PluginWebPageWaitUntil) async throws {
        try await check(url)
        _ = try webView()
        try await loading.wait(for: url, timeout: timeout, until: until) { tab.load(url) }
    }

    /// From the browser, which hears of the tab's navigations.
    func navigated(_ state: String, _ error: String?) {
        onEvent?(.navigation(state, error: error))
        switch state {
        case "committed" where loading.until == .domcontentloaded:
            Task {
                _ = try? await webView().evaluate("""
                if (document.readyState === 'loading') await new Promise((done) => document.addEventListener('DOMContentLoaded', done, { once: true }));
                """, arg: .null, in: world)
                loading.finish(.success(()))
            }
        case "finished": loading.finish(.success(()))
        case "failed": loading.finish(.failure(JSHostError("NetworkError", error ?? "the page did not load")))
        default: break
        }
    }

    /// The navigation ended without a page: refused, or something to download.
    func refused(_ reason: String) { loading.finish(.failure(JSHostError("AbortError", reason))) }

    func perform(_ action: ProgramPageAction) { tab.webView?.perform(action) }
    func evaluate(_ body: String, arg: JSHostValue) async throws -> JSHostValue { try await webView().evaluate(body, arg: arg, in: world) }

    func addScript(_ source: String, atEnd: Bool) throws {
        let controller = try webView().configuration.userContentController
        let script = WKUserScript(source: source, injectionTime: atEnd ? .atDocumentEnd : .atDocumentStart, forMainFrameOnly: true, in: world)
        added.append(script)
        controller.addUserScript(script)
    }

    func record(_ on: Bool) throws { browser.record(tab, on: on, added: added, in: try webView()) }

    func end() { close(by: "program") }

    func close(by who: String) {
        guard !isOver else { return }
        isOver = true
        loading.finish(.failure(JSHostError("AbortError", "the page was closed")))
        onEvent?(.closed(by: who))
        tab.program = nil
        tab.closeForTask(keepsRecording: isMoved)
    }
}

/// `{ webview: tab }` in `indium.tasks.create`: a tab of the plugin's browser, for the plugin's own engine only: the page
/// is signed in as this plugin.
@MainActor
final class WebViewHandle: WebPageHandle {
    nonisolated let kind = TaskHandleKind.webview
    let engine: EngineRef
    let note: String? = L("The page moves into the task and closes when the task ends.")
    let request: TaskRequest
    let title: String
    private let tab: BrowserTab
    private let browser: RichBrowser
    private let since: Date
    private var isTaken = false

    init(_ tab: BrowserTab, browser: RichBrowser, engine: EngineRef) {
        self.tab = tab
        self.browser = browser
        self.engine = engine
        since = tab.pageSince
        title = tab.displayTitle
        request = TaskRequest(url: tab.pageURL ?? URL(string: "about:blank")!)
    }

    func stringify() -> String { [title, L("An open page, with what it shows now and its login"), request.url.absoluteString].joined(separator: "\n") }

    var gone: String? {
        browser.tabs.contains { $0 === tab } && tab.webView != nil && tab.pageSince == since ? nil : L("The page has changed or closed. Please do it again")
    }

    func take(_ rules: [FirewallRules]) -> (any ProgramPage)? {
        guard !isTaken, gone == nil, let webView = tab.webView else { return nil }
        isTaken = true
        let page = TabPage(tab, browser: browser, rules: rules)
        tab.handOver()
        tab.program = page
        Screens.park(webView)
        webView.configuration.preferences.inactiveSchedulingPolicy = .none // not slowed down out of sight
        return page
    }

    func release() {}
}

extension ProgramPageEvent {
    @MainActor
    static func mediaSource(_ handle: MediaSourceHandle) -> ProgramPageEvent {
        .found(kind: "mediaSource", PluginRequestRef(request: handle.request, name: MediaSourceHandle.file(handle.title), engine: handle.engine.id,
                                                     handle: handle, reissue: false),
               details: ["title": .string(handle.title), "url": .string(handle.request.url.absoluteString)])
    }
}
