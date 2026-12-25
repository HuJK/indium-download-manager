import DMCore
import DMRuntime
import Foundation
import WebKit

/// Puts pages on screen. The app implements it; without one, pages still load and run scripts
/// (macOS tests), but a visible page has nowhere to appear.
@MainActor
public protocol PluginWebPagePresenter: AnyObject {
    /// A page that is not headless: show `page.webView`. When the user dismisses it, call `page.close(byUser: true)`.
    func show(_ page: PluginWebPage)
    /// A headless page: keep `page.webView` in a window, invisible and not interactive. Out of a window,
    /// WebKit throttles timers and rendering, which breaks scripts such as bot checks.
    func attachHidden(_ page: PluginWebPage)
    /// The page closed: take its view away.
    func remove(_ page: PluginWebPage)
}

/// The web port on Apple platforms: WKWebView pages for plugins (Gopeed's `runtime.webview`). All pages of one plugin share its
/// persistent website data store (cookies, localStorage, IndexedDB); the app deletes it on uninstall.
@MainActor
public final class PluginWebPages {
    public weak var presenter: PluginWebPagePresenter?
    /// Called with a plugin's data store before a page uses it: the app puts it behind its proxy.
    public var prepare: ((_ profile: UUID, WKWebsiteDataStore) -> Void)?
    /// The app's answer to a certificate its proxy made; nil for every other challenge.
    public var trust: ((URLAuthenticationChallenge) -> URLCredential?)?
    private var counter = 0
    private var open: [ObjectIdentifier: (profile: UUID, page: PluginWebPage)] = [:]

    public init() {}

    public func open(profile: UUID, network: NetworkPolicy, options: PluginWebPageOptions) -> PluginWebPage {
        let store = WKWebsiteDataStore(forIdentifier: profile)
        prepare?(profile, store)
        return open(profile: profile, store: store, options: options) { url in
            do {
                try await Firewall.shared.check(url, within: network)
            } catch {
                throw JSHostError("NotAllowedError", "\(url.host ?? url.absoluteString) is not in the plugin's network permissions")
            }
        }
    }

    /// - Parameters:
    ///   - attach: false: whoever opens it puts it on screen.
    ///   - check: throws when a whole page may not go there. WebKit connects by itself, so it is asked here.
    func open(profile: UUID, store: WKWebsiteDataStore, options: PluginWebPageOptions, agentSuffix: String? = nil, attach: Bool = true,
              check: @escaping @MainActor (URL) async throws -> Void) -> PluginWebPage {
        counter += 1
        let page = PluginWebPage(id: "page-\(counter)", store: store, options: options, agentSuffix: agentSuffix, check: check)
        page.trust = { [weak self] in self?.trust?($0) }
        open[ObjectIdentifier(page)] = (profile, page)
        page.onClosed = { [weak self] page in
            self?.open[ObjectIdentifier(page)] = nil
            self?.presenter?.remove(page)
        }
        if attach { if options.headless { presenter?.attachHidden(page) } else { presenter?.show(page) } }
        return page
    }

    /// Closes every page using this data store, before it is deleted (uninstall).
    public func closePages(profile: UUID) {
        for entry in open.values where entry.profile == profile { entry.page.close() }
    }
}

extension PluginWebPages: PluginWebPageProvider {
    public func openPage(profile: UUID, network: NetworkPolicy, options: PluginWebPageOptions) -> any PluginWebPageHandle {
        open(profile: profile, network: network, options: options)
    }
}

/// Who decides about what a page wants saved (the app). Without one, pages save nothing.
@MainActor
public protocol PluginWebPageDownloads: AnyObject {
    /// `.allow`: it is no download.
    func decide(_ action: WKNavigationAction, in webView: WKWebView) async -> WKNavigationActionPolicy
    func decide(_ response: WKNavigationResponse, in webView: WKWebView) async -> WKNavigationResponsePolicy
    func began(_ download: WKDownload)
}

/// One WKWebView driven by a plugin. Main actor only.
@MainActor
public final class PluginWebPage: NSObject, PluginWebPageHandle {
    public typealias WaitUntil = PluginWebPageWaitUntil

    public let id: String
    public let options: PluginWebPageOptions
    public let webView: WKWebView
    public var currentURL: URL? { webView.url }
    public private(set) var isClosed = false
    var onClosed: ((PluginWebPage) -> Void)?
    private var closers: [@MainActor () -> Void] = []
    var trust: ((URLAuthenticationChallenge) -> URLCredential?)?
    public weak var downloads: (any PluginWebPageDownloads)?
    /// `committed`, `finished`, or `failed` and why.
    var onNavigation: ((String, String?) -> Void)?
    /// Its web process died.
    var onDied: (() -> Void)?
    public private(set) var wasClosedByUser = false
    /// Where the page was last sent, before WebKit says where it is.
    public private(set) var requestedURL: URL?

    private let check: @MainActor (URL) async throws -> Void
    /// Our own scripts run here, out of the page's reach.
    private static let world = WKContentWorld.world(name: "dm-webview")

    private let loading = PageLoadWaiter()

    private var listening = false
    private var events: [PluginWebPageEvent] = []
    private var eventWaiter: CheckedContinuation<PluginWebPageEvent?, Never>?

    /// A main-frame navigation has started but not committed: URL changes belong to it.
    private var provisional = false
    private var lastURL: URL?
    private var urlObservation: NSKeyValueObservation?

    init(id: String, store: WKWebsiteDataStore, options: PluginWebPageOptions, agentSuffix: String? = nil,
         check: @escaping @MainActor (URL) async throws -> Void) {
        self.id = id
        self.options = options
        self.check = check
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.applicationNameForUserAgent = agentSuffix
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        #endif
        let size = CGSize(width: options.width > 0 ? options.width : 1280, height: options.height > 0 ? options.height : 800)
        webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        super.init()
        let controller = config.userContentController
        controller.add(ScriptMessageProxy(self), contentWorld: Self.world, name: "dm")
        controller.addUserScript(Self.loadedScript)
        if let agent = options.userAgent, !agent.isEmpty { webView.customUserAgent = agent }
        if #available(iOS 16.4, macOS 13.3, *) { webView.isInspectable = options.debug }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.urlChanged() }
        }
    }

    private static let loadedScript = WKUserScript(source: "window.webkit.messageHandlers.dm.postMessage('domcontentloaded')",
                                                   injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world)

    /// These instead of the scripts it has, for every later document.
    func setScripts(_ scripts: [WKUserScript]) {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        ([Self.loadedScript] + scripts).forEach(controller.addUserScript)
    }

    // MARK: Plugin API

    /// Runs in the page's own world at the start of every later document (not the current one).
    public func addInitScript(_ script: String) throws {
        try checkOpen()
        webView.configuration.userContentController.addUserScript(WKUserScript(
            source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    /// Loads a URL and waits for the main document's load (or DOMContentLoaded).
    public func goto(_ url: URL, timeout: TimeInterval = 30, waitUntil: WaitUntil = .load) async throws {
        try checkOpen()
        switch url.scheme?.lowercased() {
        case "http", "https":
            try await check(url)
            try checkOpen()
        case "about":
            break // about:blank, e.g. to read navigator.userAgent
        default:
            throw JSHostError.typeError("only http, https and about: pages can be opened: \(url.absoluteString)")
        }
        try await loading.wait(for: url, timeout: timeout, until: waitUntil) {
            provisional = true // load() changes `url` right away
            requestedURL = url
            webView.load(URLRequest(url: url))
        }
    }

    /// Evaluates an expression in the page (a function is called with `argumentsJSON`'s array) and
    /// returns the awaited result as JSON, like Gopeed: `(0, eval)(expression)`.
    public func execute(_ expression: String, argumentsJSON: String = "[]") async throws -> String {
        try checkOpen()
        let body = """
        const __target = (0, eval)(__expression);
        const __value = await (typeof __target === "function" ? __target(...JSON.parse(__arguments)) : __target);
        const __json = JSON.stringify(__value === undefined ? null : __value);
        return __json === undefined ? "null" : __json;
        """
        do {
            let result = try await webView.callAsyncJavaScript(
                body, arguments: ["__expression": expression, "__arguments": argumentsJSON], in: nil, contentWorld: .page)
            return result as? String ?? "null"
        } catch {
            throw JSHostError("Error", Self.message(of: error))
        }
    }

    public func cookies() async -> [HTTPCookie] {
        await cookieStore.allCookies()
    }

    public func setCookie(_ cookie: HTTPCookie) async {
        await cookieStore.setCookie(cookie)
    }

    /// Deletes cookies with this name, narrowed by domain and path when given.
    public func deleteCookies(name: String, domain: String?, path: String?) async {
        let store = cookieStore
        for cookie in await store.allCookies() where cookie.name == name
            && (domain.map { Self.sameDomain(cookie.domain, $0) } ?? true)
            && (path.map { cookie.path == $0 } ?? true) {
            await store.deleteCookie(cookie)
        }
    }

    public func clearCookies() async {
        let store = cookieStore
        for cookie in await store.allCookies() { await store.deleteCookie(cookie) }
    }

    /// From now on events are kept for `nextEvent()`. Earlier ones are not replayed.
    public func startListening() {
        listening = true
    }

    /// The next event, or nil once the page is closed and its `closed` event was delivered.
    public func nextEvent() async -> PluginWebPageEvent? {
        if !events.isEmpty { return events.removeFirst() }
        if isClosed { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PluginWebPageEvent?, Never>) in
                eventWaiter?.resume(returning: nil)
                eventWaiter = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.eventWaiter else { return }
                self.eventWaiter = nil
                waiter.resume(returning: nil)
            }
        }
    }

    public func whenClosed(_ work: @escaping @MainActor () -> Void) { closers.append(work) }

    /// Closes the page; `byUser` when the user dismissed a visible page.
    public func close(byUser: Bool = false) {
        guard !isClosed else { return }
        isClosed = true
        wasClosedByUser = byUser
        loading.finish(.failure(JSHostError("AbortError", "the page was closed")))
        urlObservation = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        emit("closed", ["reason": .string(byUser ? "user" : "api")])
        if let waiter = eventWaiter, events.isEmpty {
            eventWaiter = nil
            waiter.resume(returning: nil)
        }
        onClosed?(self)
        closers.forEach { $0() }
        closers = []
    }

    // MARK: Internals

    private var cookieStore: WKHTTPCookieStore { webView.configuration.websiteDataStore.httpCookieStore }

    func checkOpen() throws {
        if isClosed { throw JSHostError("InvalidStateError", "the webview page is closed") }
    }

    private func emit(_ name: String, _ data: JSHostValue) {
        guard listening else { return }
        let event = PluginWebPageEvent(name: name, data: data)
        if let waiter = eventWaiter {
            eventWaiter = nil
            waiter.resume(returning: event)
        } else {
            events.append(event)
        }
    }

    private func urlChanged() {
        guard !isClosed, !provisional, let url = webView.url, url != lastURL else { return }
        lastURL = url
        emit("url-changed", ["url": .string(url.absoluteString), "sameDocument": .bool(true)])
    }

    fileprivate func didReceive(_ body: Any) {
        if body as? String == "domcontentloaded", loading.until == .domcontentloaded { loading.finish(.success(())) }
    }

    private func failed(_ error: Error) {
        provisional = false
        let nsError = error as NSError
        // Replaced by another navigation: not a failure of the page.
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        // Not a page after all: what it is went to `downloads`.
        if downloads != nil, nsError.domain == "WebKitErrorDomain" {
            return loading.finish(.failure(JSHostError("AbortError", "this address is a download, not a page")))
        }
        let url = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        let message = Self.message(of: error)
        emit("load-error", ["url": .string(url?.absoluteString ?? ""), "message": .string(message)])
        onNavigation?("failed", message)
        loading.finish(.failure(JSHostError("NetworkError", message)))
    }

    static func message(of error: Error) -> String {
        if let error = error as? JSHostError { return error.message }
        let info = (error as NSError).userInfo
        return info["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
    }

    private static func sameDomain(_ a: String, _ b: String) -> Bool {
        let trim = { (s: String) in s.hasPrefix(".") ? String(s.dropFirst()) : s }
        return trim(a).caseInsensitiveCompare(trim(b)) == .orderedSame
    }
}

extension PluginWebPage: WKNavigationDelegate, WKUIDelegate {
    public func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if let credential = trust?(challenge) { return (.useCredential, credential) }
        return (.performDefaultHandling, nil)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .allow }
        let isWhole = action.targetFrame?.isMainFrame ?? true
        switch url.scheme?.lowercased() {
        case "http", "https":
            guard isWhole else { break }
            do { try await check(url) } catch {
                let message = Self.message(of: error)
                emit("load-error", ["url": .string(url.absoluteString), "message": .string(message)])
                onNavigation?("failed", message)
                loading.finish(.failure(error))
                return .cancel
            }
        case "about", "blob", "data": break
        default:
            guard isWhole else { break }
            // App links (intent:, itms-apps:, ...) never leave the page; some are something to download (magnet:).
            _ = await downloads?.decide(action, in: webView)
            return .cancel
        }
        let policy = await downloads?.decide(action, in: webView) ?? .allow
        guard policy == .allow else { return policy }
        if isWhole { navigationAllowed(to: url) }
        return .allowHere
    }

    public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        await downloads?.decide(response, in: webView) ?? (response.canShowMIMEType ? .allow : .cancel)
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { began(download) }
    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { began(download) }

    private func began(_ download: WKDownload) {
        if let downloads { downloads.began(download) } else { download.cancel { _ in } }
    }

    /// WebKit may change `url` before it reports the navigation, so a navigation to another document
    /// counts as started from here: that URL change is not a same-document one.
    private func navigationAllowed(to url: URL) {
        if !Self.sameDocument(url, webView.url) { provisional = true }
        requestedURL = url
    }

    /// A link to a fragment of the current document.
    private static func sameDocument(_ url: URL, _ current: URL?) -> Bool {
        guard url.fragment != nil, let current else { return false }
        let strip = { (u: URL) -> String in u.absoluteString.components(separatedBy: "#")[0] }
        return strip(url) == strip(current)
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        provisional = true
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        provisional = false
        lastURL = webView.url
        emit("url-changed", ["url": .string(webView.url?.absoluteString ?? ""), "sameDocument": .bool(false)])
        onNavigation?("committed", nil)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        emit("load", ["url": .string(webView.url?.absoluteString ?? "")])
        onNavigation?("finished", nil)
        if loading.until == .load { loading.finish(.success(())) }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failed(NSError(domain: "PluginWebPage", code: 1, userInfo: [NSLocalizedDescriptionKey: "the page's web process stopped"]))
        onDied?()
    }

    /// window.open and target=_blank load in the same page: a plugin drives one page at a time.
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }
}

/// Holds the page weakly: WKUserContentController retains its message handlers.
@MainActor
private final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var page: PluginWebPage?

    init(_ page: PluginWebPage) { self.page = page }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        page?.didReceive(message.body)
    }
}
