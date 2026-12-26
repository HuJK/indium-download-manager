import DMCore
import DMRuntime
import DMWeb
import Foundation
import Network
import WebKit

/// WebKit behind the web port (DMWeb): what the port means is what WebKit does, so calls are only passed on.
@MainActor
public final class WebKitEngine: WebEngine {
    /// Keeps a web view where nobody sees it and WebKit does not slow it down. The app's: it has the windows.
    public var hide: (WKWebView, CGSize?) -> Void = { _, _ in }
    private var profiles: [UUID: WebKitProfile] = [:]

    public init() {}

    public func profile(_ id: UUID) -> any WebProfile { webKitProfile(id) }

    func webKitProfile(_ id: UUID) -> WebKitProfile {
        if let known = profiles[id] { return known }
        let made = WebKitProfile(WKWebsiteDataStore(forIdentifier: id))
        profiles[id] = made
        return made
    }

    public func removeProfile(_ id: UUID) async {
        profiles[id] = nil
        // The class methods below answer on WebKit's main run loop, which only exists once some WebKit object was made; a
        // process that never showed a page crashes without this.
        _ = WKWebsiteDataStore.nonPersistent()
        // A plug-in that never opened a page has an id, too: only stores that WebKit has are removed.
        let existing = await WKWebsiteDataStore.allDataStoreIdentifiers
        guard existing.contains(id) else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.remove(forIdentifier: id) { error in
                if let error { NSLog("[webdata] cannot remove \(id): \(error)") }
                done.resume()
            }
        }
    }

    public func makePage(_ profile: any WebProfile, _ options: BrowserPageOptions) -> any BrowserPage {
        let config = WKWebViewConfiguration()
        if let profile = profile as? WebKitProfile { config.websiteDataStore = profile.store }
        config.applicationNameForUserAgent = options.agentSuffix
        #if os(iOS)
        // As in Safari: a video stays in the page when the page says so (`playsinline`).
        config.allowsInlineMediaPlayback = true
        if options.needsTapToPlay { config.mediaTypesRequiringUserActionForPlayback = .all }
        #else
        config.preferences.isElementFullscreenEnabled = true
        #endif
        if let server = options.server { config.setURLSchemeHandler(SchemeHandler(server), forURLScheme: type(of: server).scheme) }
        let content = WebKitContent(config.userContentController)
        let page = WebKitPage(PageView(frame: CGRect(origin: .zero, size: options.size), configuration: config), content, profile, engine: self)
        if let agent = options.agent, !agent.isEmpty { page.webView.customUserAgent = agent }
        if options.isInspectable { page.webView.isInspectable = true }
        return page
    }
}

/// A plug-in's website data.
@MainActor
public final class WebKitProfile: WebProfile {
    public let store: WKWebsiteDataStore
    private var observers: [UUID: CookieObserver] = [:]

    public init(_ store: WKWebsiteDataStore) { self.store = store }

    public var route = WebRoute.direct {
        didSet { store.proxyConfigurations = route.configurations }
    }

    public func cookies() async -> [HTTPCookie] { await store.httpCookieStore.allCookies() }
    public func setCookie(_ cookie: HTTPCookie) async { await store.httpCookieStore.setCookie(cookie) }
    public func deleteCookie(_ cookie: HTTPCookie) async { await store.httpCookieStore.deleteCookie(cookie) }

    public func observeCookies(_ changed: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID(), observer = CookieObserver(changed)
        observers[id] = observer // WebKit does not keep it
        store.httpCookieStore.add(observer)
        return id
    }

    public func stopObserving(_ observer: UUID) {
        if let known = observers.removeValue(forKey: observer) { store.httpCookieStore.remove(known) }
    }

    public func clear() async { await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) }

    private final class CookieObserver: NSObject, WKHTTPCookieStoreObserver {
        private let changed: @MainActor () -> Void
        init(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
        nonisolated func cookiesDidChange(in store: WKHTTPCookieStore) { Task { @MainActor in self.changed() } }
    }
}

extension WebRoute {
    /// For WebKit, and for URL sessions that go the same way.
    public var configurations: [ProxyConfiguration] {
        switch self {
        case .direct: []
        case .proxy(let port, let user, let password): [Self.configuration(port, user, password)]
        // An address nothing listens on, and no way around it.
        case .none: [Self.configuration(9, nil, nil)]
        }
    }

    private static func configuration(_ port: UInt16, _ user: String?, _ password: String?) -> ProxyConfiguration {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any))
        if let user, let password { proxy.applyCredential(username: user, password: password) }
        proxy.allowFailover = false
        return proxy
    }
}

extension WebWorld {
    var webKit: WKContentWorld { name.map { .world(name: $0) } ?? .page }
}

/// The scripts of a page and of the windows it opens.
@MainActor
final class WebKitContent: WebContent {
    let controller: WKUserContentController
    private var heard: Set<String> = []

    init(_ controller: WKUserContentController) {
        self.controller = controller
        #if os(macOS)
        controller.add(LinkEar(), contentWorld: PageView.world, name: PageView.link)
        controller.addUserScript(PageView.script)
        #endif
    }

    func setScripts(_ scripts: [WebScript]) {
        controller.removeAllUserScripts()
        #if os(macOS)
        controller.addUserScript(PageView.script)
        #endif
        scripts.forEach(addScript)
    }

    func addScript(_ script: WebScript) {
        controller.addUserScript(WKUserScript(source: script.source, injectionTime: script.atEnd ? .atDocumentEnd : .atDocumentStart,
                                              forMainFrameOnly: script.mainFrameOnly, in: script.world.webKit))
    }

    private func isNew(_ name: String, _ world: WebWorld) -> Bool { heard.insert(name + "\n" + (world.name ?? "")).inserted }

    func listen(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage) -> Void) {
        if isNew(name, world) { controller.add(Ear(hear), contentWorld: world.webKit, name: name) }
    }

    func answer(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void) {
        if isNew(name, world) { controller.addScriptMessageHandler(Answerer(hear), contentWorld: world.webKit, name: name) }
    }

    func silence() {
        controller.removeAllScriptMessageHandlers()
        heard = []
    }

    private final class Ear: NSObject, WKScriptMessageHandler {
        private let hear: @MainActor (any BrowserPage, WebMessage) -> Void
        init(_ hear: @escaping @MainActor (any BrowserPage, WebMessage) -> Void) { self.hear = hear }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                if let page = (message.webView as? PageView)?.page { hear(page, WebMessage(message)) }
            }
        }
    }

    private final class Answerer: NSObject, WKScriptMessageHandlerWithReply {
        private let hear: @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void
        init(_ hear: @escaping @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void) { self.hear = hear }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            MainActor.assumeIsolated {
                guard let page = (message.webView as? PageView)?.page else { return replyHandler(nil, "the page is closed") }
                hear(page, WebMessage(message), replyHandler)
            }
        }
    }
}

extension WebMessage {
    @MainActor
    init(_ message: WKScriptMessage) { self.init(body: message.body, frame: PageFrame(message.frameInfo)) }
}

extension PageFrame {
    @MainActor
    init(_ frame: WKFrameInfo) { self.init(isMain: frame.isMainFrame, url: frame.request.url, host: frame.securityOrigin.host, handle: frame) }
}

/// The plug-in's own pages, at its scheme.
@MainActor
private final class SchemeHandler: NSObject, WKURLSchemeHandler {
    private let server: any PageServer
    /// Requests that still wait; the page may stop them first.
    private var pending: Set<ObjectIdentifier> = []

    init(_ server: any PageServer) { self.server = server }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        let id = ObjectIdentifier(task)
        pending.insert(id)
        let request = PluginHTTPRequest(method: task.request.httpMethod ?? "GET", path: url.path, query: url.query,
                                        headers: task.request.allHTTPHeaderFields ?? [:], body: Self.body(of: task.request))
        Task {
            let answer = await server.respond(to: request)
            // A request the page gave up on must not be answered.
            guard pending.remove(id) != nil else { return }
            var headers = answer.headers
            headers["content-length"] = "\(answer.body.count)"
            task.didReceive(HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!)
            task.didReceive(answer.body)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { pending.remove(ObjectIdentifier(task)) }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            guard n > 0 else { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
