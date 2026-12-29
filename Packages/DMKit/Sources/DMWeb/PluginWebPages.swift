import DMCore
import DMRuntime
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Puts pages on screen. The app implements it; without one, pages still load and run scripts (tests), but a visible page
/// has nowhere to appear.
@MainActor
public protocol PluginWebPagePresenter: AnyObject {
    /// A page that is not headless: show `page.web`. When the user dismisses it, call `page.close(byUser: true)`.
    func show(_ page: PluginWebPage)
    /// The page closed: take its view away.
    func remove(_ page: PluginWebPage)
}

/// Pages for plugins (Gopeed's `runtime.webview`). All pages of one plugin share its persistent website data (cookies,
/// localStorage, IndexedDB); the app deletes it on uninstall.
@MainActor
public final class PluginWebPages {
    public weak var presenter: PluginWebPagePresenter?
    /// Called with a plugin's data before a page uses it: the app puts it behind its proxy.
    public var prepare: ((_ profile: UUID, any WebProfile) -> Void)?
    /// The app's word on a certificate its proxy made; nil for every other.
    public var trust: ((WebCertificate) -> Bool?)?
    private let engine: any WebEngine
    private var counter = 0
    private var open: [ObjectIdentifier: (profile: UUID, page: PluginWebPage)] = [:]

    public init(_ engine: any WebEngine) { self.engine = engine }

    public func open(profile: UUID, network: NetworkPolicy, options: PluginWebPageOptions) -> PluginWebPage {
        let data = engine.profile(profile)
        prepare?(profile, data)
        return open(profile: profile, data, options: options) { url in
            do {
                try await Firewall.shared.check(url, within: network)
            } catch {
                throw JSHostError("NotAllowedError", "\(url.host ?? url.absoluteString) is not in the plugin's network permissions")
            }
        }
    }

    /// - Parameters:
    ///   - attach: false: whoever opens it puts it on screen.
    ///   - check: throws when a whole page may not go there. The engine connects by itself, so it is asked here.
    func open(profile: UUID, _ data: any WebProfile, options: PluginWebPageOptions, agentSuffix: String? = nil, attach: Bool = true,
              check: @escaping @MainActor (URL) async throws -> Void) -> PluginWebPage {
        counter += 1
        let size = CGSize(width: Double(options.width > 0 ? options.width : 1280), height: Double(options.height > 0 ? options.height : 800))
        let web = engine.makePage(data, BrowserPageOptions(agentSuffix: agentSuffix, agent: options.userAgent, size: size, needsTapToPlay: true, isInspectable: options.debug))
        let page = PluginWebPage(id: "page-\(counter)", web, options: options, check: check)
        page.trust = { [weak self] in self?.trust?($0) }
        open[ObjectIdentifier(page)] = (profile, page)
        page.onClosed = { [weak self] page in
            self?.open[ObjectIdentifier(page)] = nil
            self?.presenter?.remove(page)
        }
        // Out of sight, but going on: scripts such as bot checks need their timers.
        if attach { if options.headless { web.hide(size: size) } else { presenter?.show(page) } }
        return page
    }

    /// Closes every page using this data, before it is deleted (uninstall).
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
    func decide(_ navigation: WebNavigation, in page: any BrowserPage) async -> WebNavigationAnswer
    func decide(_ response: WebResponse, in page: any BrowserPage) async -> WebResponseAnswer
    func began(_ download: any PageDownload)
}

/// One web page driven by a plugin. Main actor only.
@MainActor
public final class PluginWebPage: PluginWebPageHandle {
    public typealias WaitUntil = PluginWebPageWaitUntil

    public let id: String
    public let options: PluginWebPageOptions
    public let web: any BrowserPage
    public var currentURL: URL? { web.url }
    public private(set) var isClosed = false
    var onClosed: ((PluginWebPage) -> Void)?
    private var closers: [@MainActor () -> Void] = []
    var trust: ((WebCertificate) -> Bool?)?
    public weak var downloads: (any PluginWebPageDownloads)?
    /// `committed`, `finished`, or `failed` and why.
    var onNavigation: ((String, String?) -> Void)?
    /// Its web process died.
    var onDied: (() -> Void)?
    /// It got another title.
    public var onTitle: ((String) -> Void)?
    public private(set) var wasClosedByUser = false
    /// Where the page was last sent, before the engine says where it is.
    public private(set) var requestedURL: URL?

    private let check: @MainActor (URL) async throws -> Void
    /// Our own scripts run here, out of the page's reach.
    private static let world = WebWorld.named("dm-webview")

    private let loading = PageLoadWaiter()

    private var listening = false
    private var events: [PluginWebPageEvent] = []
    private var eventWaiter: CheckedContinuation<PluginWebPageEvent?, Never>?

    /// A main-frame navigation has started but not committed: URL changes belong to it.
    private var provisional = false
    private var lastURL: URL?

    init(id: String, _ web: any BrowserPage, options: PluginWebPageOptions, check: @escaping @MainActor (URL) async throws -> Void) {
        self.id = id
        self.web = web
        self.options = options
        self.check = check
        web.delegate = self
        web.content.listen("dm", in: Self.world) { [weak self] _, message in self?.didReceive(message.body) }
        web.content.addScript(Self.loadedScript)
    }

    private static let loadedScript = WebScript("window.webkit.messageHandlers.dm.postMessage('domcontentloaded')", atEnd: true, mainFrameOnly: true, in: world)

    /// These instead of the scripts it has, for every later document.
    func setScripts(_ scripts: [WebScript]) { web.content.setScripts([Self.loadedScript] + scripts) }

    // MARK: Plugin API

    /// Runs in the page's own world at the start of every later document (not the current one).
    public func addInitScript(_ script: String) throws {
        try checkOpen()
        web.content.addScript(WebScript(script, mainFrameOnly: true, in: .page))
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
            web.load(url)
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
        return try await web.call(body, ["__expression": .string(expression), "__arguments": .string(argumentsJSON)], in: .page, frame: nil).stringValue ?? "null"
    }

    public func cookies() async -> [HTTPCookie] {
        await web.profile.cookies()
    }

    public func setCookie(_ cookie: HTTPCookie) async {
        await web.profile.setCookie(cookie)
    }

    /// Deletes cookies with this name, narrowed by domain and path when given.
    public func deleteCookies(name: String, domain: String?, path: String?) async {
        let store = web.profile
        for cookie in await store.cookies() where cookie.name == name
            && (domain.map { Self.sameDomain(cookie.domain, $0) } ?? true)
            && (path.map { cookie.path == $0 } ?? true) {
            await store.deleteCookie(cookie)
        }
    }

    public func clearCookies() async {
        let store = web.profile
        for cookie in await store.cookies() { await store.deleteCookie(cookie) }
    }

    /// From now on events are kept for `nextEvent()`. Of earlier ones only that the page was closed is told.
    public func startListening() {
        guard !listening else { return }
        listening = true
        if isClosed { emitClosed() }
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
        web.close()
        web.content.silence()
        emitClosed()
        if let waiter = eventWaiter, events.isEmpty {
            eventWaiter = nil
            waiter.resume(returning: nil)
        }
        onClosed?(self)
        closers.forEach { $0() }
        closers = []
    }

    // MARK: Internals

    func checkOpen() throws {
        if isClosed { throw JSHostError("InvalidStateError", "the webview page is closed") }
    }

    private func emitClosed() { emit("closed", ["reason": .string(wasClosedByUser ? "user" : "api")]) }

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
        guard !isClosed, !provisional, let url = web.url, url != lastURL else { return }
        lastURL = url
        emit("url-changed", ["url": .string(url.absoluteString), "sameDocument": .bool(true)])
    }

    private func didReceive(_ body: Any) {
        if body as? String == "domcontentloaded", loading.until == .domcontentloaded { loading.finish(.success(())) }
    }

    private func failed(_ failure: WebFailure) {
        provisional = false
        // Replaced by another navigation: not a failure of the page.
        if failure.code == .cancelled { return }
        // Not a page after all: what it is went to `downloads`.
        if downloads != nil, failure.isDownload {
            return loading.finish(.failure(JSHostError("AbortError", "this address is a download, not a page")))
        }
        emit("load-error", ["url": .string((failure.url ?? web.url)?.absoluteString ?? ""), "message": .string(failure.message)])
        onNavigation?("failed", failure.message)
        loading.finish(.failure(JSHostError("NetworkError", failure.message)))
    }

    private static func sameDomain(_ a: String, _ b: String) -> Bool {
        let trim = { (s: String) in s.hasPrefix(".") ? String(s.dropFirst()) : s }
        return trim(a).caseInsensitiveCompare(trim(b)) == .orderedSame
    }
}

extension PluginWebPage: BrowserPageDelegate {
    public func page(_ page: any BrowserPage, trusts certificate: WebCertificate) -> Bool? { trust?(certificate) }

    public func page(_ page: any BrowserPage, changed: PageChange) {
        if changed == .url { urlChanged() }
        if changed == .title { onTitle?(web.title) }
    }

    public func page(_ page: any BrowserPage, decide navigation: WebNavigation) async -> WebNavigationAnswer {
        guard let url = navigation.request.url else { return .allow }
        switch url.scheme?.lowercased() {
        case "http", "https":
            guard navigation.isWhole else { break }
            do { try await check(url) } catch {
                let message = (error as? JSHostError)?.message ?? error.localizedDescription
                emit("load-error", ["url": .string(url.absoluteString), "message": .string(message)])
                onNavigation?("failed", message)
                loading.finish(.failure(error))
                return .cancel
            }
        case "about", "blob", "data": break
        default:
            guard navigation.isWhole else { break }
            // App links (intent:, itms-apps:, ...) never leave the page; some are something to download (magnet:).
            _ = await downloads?.decide(navigation, in: web)
            return .cancel
        }
        let answer = await downloads?.decide(navigation, in: web) ?? .allow
        guard case .allow = answer else { return answer }
        if navigation.isWhole { navigationAllowed(to: url) }
        return .allowHere
    }

    public func page(_ page: any BrowserPage, decide response: WebResponse) async -> WebResponseAnswer {
        await downloads?.decide(response, in: web) ?? (response.canShow ? .allow : .cancel)
    }

    public func page(_ page: any BrowserPage, began download: any PageDownload) {
        if let downloads { downloads.began(download) } else { download.cancel() }
    }

    /// The engine may change `url` before it reports the navigation, so a navigation to another document counts as started
    /// from here: that URL change is not a same-document one.
    private func navigationAllowed(to url: URL) {
        if !Self.sameDocument(url, web.url) { provisional = true }
        requestedURL = url
    }

    /// A link to a fragment of the current document.
    private static func sameDocument(_ url: URL, _ current: URL?) -> Bool {
        guard url.fragment != nil, let current else { return false }
        let strip = { (u: URL) -> String in u.absoluteString.components(separatedBy: "#")[0] }
        return strip(url) == strip(current)
    }

    public func pageStarted(_ page: any BrowserPage) { provisional = true }

    public func pageCommitted(_ page: any BrowserPage) {
        provisional = false
        lastURL = web.url
        emit("url-changed", ["url": .string(web.url?.absoluteString ?? ""), "sameDocument": .bool(false)])
        onNavigation?("committed", nil)
    }

    public func pageFinished(_ page: any BrowserPage) {
        emit("load", ["url": .string(web.url?.absoluteString ?? "")])
        onNavigation?("finished", nil)
        if loading.until == .load { loading.finish(.success(())) }
    }

    public func page(_ page: any BrowserPage, failed failure: WebFailure) { failed(failure) }

    public func pageDied(_ page: any BrowserPage) {
        failed(WebFailure(url: nil, message: "the page's web process stopped"))
        onDied?()
    }

    /// window.open and target=_blank load in the same page: a plugin drives one page at a time.
    public func page(_ page: any BrowserPage, opens navigation: WebNavigation, make: @MainActor () -> any BrowserPage) -> (any BrowserPage)? {
        web.load(navigation.request)
        return nil
    }
}
