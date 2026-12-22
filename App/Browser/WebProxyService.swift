import UIKit
import WebKit
import DMCore
import DMSniff
import DMApple

/// The web area's local proxy (plan section 10, 嗅探 and 代理接手): plugins that declare downloads
/// (not all `off`) or sniffing get it on their website data store, so every request of their pages
/// goes through it. The app sees each response (sniffing) and can take a download over without
/// sending the request again. One proxy for the app; each plugin connects as its own proxy user.
///
/// iOS takes a suspended app's sockets back: the proxy fails then and starts again (same key and
/// credential, a new port) when the app is active, and the data stores get the new port. While it
/// is down, pages load without it and downloads use the fallback (退路): WebKit saves forms, GETs are
/// sent again.
///
/// Cookie custody (plan section 9, 託管搬到代理層): a plugin whose code may not read its login
/// (`cookies` is `none` or `managed`) always goes through the proxy, which keeps its HttpOnly
/// cookies (`WebProxyCookieVault`) so its web views never have them. Such a plugin's pages do not
/// load while the proxy is down: going direct would hand the cookies to WebKit.
@MainActor
final class WebProxyService {
    private let key: WebProxyKey?
    private let credential = WebProxyCredential()
    private let handler = Handler()
    /// The background route (plan section 10, 代理的兩條路): which browsers' next navigation goes to
    /// the background session, and which URLs have a response to give back.
    let routes = BackgroundRoutes()
    private var server: WebProxyServer?
    private var starting = false
    private var uids: [String: Int] = [:]
    /// The application's own requests for a plugin's pages (a script's `GM_xmlhttpRequest`).
    private var ownUIDs: [String: Int] = [:]
    private var pluginIDs: [Int: String] = [:]
    private var stores: [String: WKWebsiteDataStore] = [:]
    private var vaults: [String: WebProxyCookieVault] = [:]
    /// Why the proxy is not running (shown where the fallback matters); nil while it runs.
    private(set) var problem: String? = "本機代理還沒啟動"
    weak var model: AppModel?

    init() {
        key = try? WebProxyKey()
        handler.service = self
        handler.routes = routes
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    var isRunning: Bool { server != nil }

    /// Starts the proxy when it is not running.
    func start() {
        guard server == nil, !starting else { return }
        guard let key else { problem = "無法產生本機代理的金鑰"; return }
        starting = true
        let server = WebProxyServer(key: key, credential: credential, handler: handler)
        server.failed = { [weak self] in
            Task { @MainActor in self?.lost() }
        }
        Task {
            do {
                try await server.start()
                self.server = server
                self.problem = nil
                for (pluginID, store) in self.stores { self.configure(store, pluginID: pluginID) }
            } catch {
                self.problem = "本機代理無法啟動：\(error.localizedDescription)"
                NSLog("[proxy] cannot start: \(error)")
            }
            self.starting = false
        }
    }

    private func lost() {
        server = nil
        problem = "本機代理停了（app 在背景時系統收回了連線），回到前景會重新啟動"
        // Pages go direct meanwhile, except where the proxy keeps the cookies (they wait for it).
        for (pluginID, store) in stores where vaults[pluginID] == nil { store.proxyConfigurations = [] }
        if UIApplication.shared.applicationState == .active { start() }
    }

    /// Whether the proxy keeps a plugin's HttpOnly cookies: its code may not read its login (the
    /// mode it declared, or the one the user chose in its settings).
    static func keepsCookies(of plugin: InstalledPlugin) -> Bool { plugin.cookieCustody }

    /// Puts a plugin's data store behind the proxy when the plugin wants it, or when the proxy keeps
    /// its cookies. Call before its pages load, and again when its mode changed (an update, the
    /// user's custody switch).
    func attach(_ store: WKWebsiteDataStore, plugin: InstalledPlugin) {
        let custody = Self.keepsCookies(of: plugin)
        if !custody {
            // It may read its login now: what the proxy kept goes back to WebKit.
            let kept = vaults.removeValue(forKey: plugin.id)
            if kept != nil {
                for uid in [uids[plugin.id], ownUIDs[plugin.id]].compactMap({ $0 }) { server?.keepCookies(nil, for: uid) }
            }
            returnKeptCookies(of: plugin.id, from: kept, to: store)
        }
        guard custody || plugin.manifest.operation?.permissions.web?.usesProxy == true else {
            // Neither any more: its pages go direct.
            if stores.removeValue(forKey: plugin.id) != nil { store.proxyConfigurations = [] }
            return
        }
        stores[plugin.id] = store
        if custody, let vault = vault(for: plugin) { takeHttpOnlyCookies(from: store, into: vault) }
        configure(store, pluginID: plugin.id)
    }

    private func configure(_ store: WKWebsiteDataStore, pluginID: String) {
        guard let server else {
            // Not started yet: a kept plugin's pages wait (an address nothing listens on, no failover).
            if vaults[pluginID] != nil {
                var closed = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))
                closed.allowFailover = false
                store.proxyConfigurations = [closed]
            }
            return
        }
        let uid = uid(for: pluginID)
        server.keepCookies(vaults[pluginID], for: uid)
        store.proxyConfigurations = [server.configuration(uid: uid)]
    }

    /// The proxy's keeper of a plugin's HttpOnly cookies; nil when its code may read its login (`read`).
    func vault(for plugin: InstalledPlugin) -> WebProxyCookieVault? {
        guard Self.keepsCookies(of: plugin) else { return nil }
        if let vault = vaults[plugin.id] { return vault }
        let vault = WebProxyCookieVault(file: Self.vaultFile(for: plugin.id))
        vaults[plugin.id] = vault
        return vault
    }

    /// A plugin removed: its kept cookies go too.
    func forget(_ pluginID: String) {
        vaults[pluginID]?.removeAll()
        vaults[pluginID] = nil
        stores[pluginID] = nil
        for uid in [uids[pluginID], ownUIDs[pluginID]].compactMap({ $0 }) { server?.keepCookies(nil, for: uid) }
        try? FileManager.default.removeItem(at: Self.vaultFile(for: pluginID))
    }

    static func vaultFile(for pluginID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = pluginID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "plugin"
        return base.appendingPathComponent("ProxyCookies", isDirectory: true).appendingPathComponent(name + ".json")
    }

    /// HttpOnly cookies already in WebKit's store (from before, or from a way the proxy does not see,
    /// like a WebSocket's handshake) move to the keeper.
    private func takeHttpOnlyCookies(from store: WKWebsiteDataStore, into vault: WebProxyCookieVault) {
        Task { @MainActor in
            for cookie in await store.httpCookieStore.allCookies() where cookie.isHTTPOnly {
                vault.set(cookie)
                await store.httpCookieStore.deleteCookie(cookie)
            }
        }
    }

    /// A plugin that may now read its login (it changed to `read`): kept cookies go back to WebKit,
    /// from the keeper in memory when there is one (it has the session cookies too), else its file.
    private func returnKeptCookies(of pluginID: String, from vault: WebProxyCookieVault?, to store: WKWebsiteDataStore) {
        let file = Self.vaultFile(for: pluginID)
        let saved = FileManager.default.fileExists(atPath: file.path)
        guard vault != nil || saved else { return }
        let kept = (vault ?? WebProxyCookieVault(file: file)).allCookies()
        vault?.removeAll()
        try? FileManager.default.removeItem(at: file)
        Task { @MainActor in
            for cookie in kept { await store.httpCookieStore.setCookie(cookie) }
        }
    }

    /// How the application's own requests for a plugin's pages reach the network.
    enum Route {
        /// Directly: the proxy does not keep the plugin's cookies.
        case direct
        /// Through the proxy as the plugin's first party: the kept cookies go along and stay kept.
        case proxy(ProxyConfiguration, WebProxyKey)
        /// The proxy keeps the cookies and is not running: no request (going direct would hand them out).
        case unavailable
    }

    func route(for plugin: InstalledPlugin) -> Route {
        guard let vault = vault(for: plugin) else { return .direct }
        guard let server, let key else { return .unavailable }
        let uid: Int
        if let own = ownUIDs[plugin.id] {
            uid = own
        } else {
            uid = 60_000 + ownUIDs.count
            ownUIDs[plugin.id] = uid
        }
        server.keepCookies(vault, for: uid, firstParty: true)
        return .proxy(server.configuration(uid: uid), key)
    }

    func uid(for pluginID: String) -> Int {
        if let uid = uids[pluginID] { return uid }
        let uid = 10_000 + uids.count
        uids[pluginID] = uid
        pluginIDs[uid] = pluginID
        return uid
    }

    /// Whether a plugin's pages go through the proxy now.
    func isProxied(_ pluginID: String) -> Bool { server != nil && stores[pluginID] != nil }

    /// Why the proxy could not load a page's address, which WebKit only sees as a closed connection.
    func failure(for url: URL) -> URLError.Code? { server?.failure(for: url.absoluteString) }

    /// The answer to a server-trust challenge of a proxied page: the proxy's own leaf for the host
    /// (only this app's web views accept it). Nil: not the proxy's, handle as usual.
    func credential(for challenge: URLAuthenticationChallenge) -> URLCredential? {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, let key, key.carries(trust) else { return nil }
        return URLCredential(trust: trust)
    }

    /// A plugin's next navigation goes to the background session (its `indium.browser.backgroundRoute`):
    /// once, until `until`. Nil turns it off.
    func armBackgroundRoute(_ pluginID: String, until: Date?) {
        routes.arm(uid(for: pluginID), until: until)
    }

    // MARK: From the proxy

    fileprivate func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
        guard let pluginID = pluginIDs[request.uid], let browser = model?.existingBrowser(for: pluginID) else { return nil }
        return await browser.answer(request, route: routes.take(request))
    }

    fileprivate func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
        guard let pluginID = pluginIDs[request.uid], let browser = model?.existingBrowser(for: pluginID) else { return .pass }
        return await browser.proxied(request, status: status, fields: fields)
    }

    /// The proxy's calls arrive off the main actor; the decisions are made on it.
    private final class Handler: WebProxyHandler, @unchecked Sendable {
        weak var service: WebProxyService?
        var routes: BackgroundRoutes?

        /// Only what the background route has for: everything else goes to the network at once,
        /// without a stop on the main actor.
        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
            guard let service, routes?.wants(request) == true else { return nil }
            return await service.answer(request)
        }

        /// Certificates the device does not trust: no (WebKit shows the error).
        func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool { false }

        /// May wait for the user (a download to confirm): the proxy holds the response meanwhile.
        func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
            guard let service else { return .pass }
            return await service.responded(request, status: status, fields: fields)
        }
    }
}

/// A taken-over response's body on its way into the URLSession engine's partial file.
final class ProxyDownloadSink: WebProxySink, @unchecked Sendable {
    let transfer: AdoptedTransfer
    init(_ transfer: AdoptedTransfer) { self.transfer = transfer }
    func begin(cancel: @escaping @Sendable () -> Void) { transfer.begin(cancel: cancel) }
    func receive(_ data: Data) { transfer.receive(data) }
    func finish(_ error: (any Error)?) { transfer.finish(error) }
}

/// The background route's state the proxy reads on its own queue (plan section 10, 代理的兩條路).
final class BackgroundRoutes: @unchecked Sendable {
    private let lock = NSLock()
    /// Proxy users (a plugin's pages) whose next navigation goes to the background session, until when.
    private var armed: [Int: Date] = [:]
    /// Responses to give back, by proxy user and URL key.
    private var stashed: [Int: Set<String>] = [:]

    func arm(_ uid: Int, until: Date?) {
        lock.withLock { armed[uid] = until }
    }

    func stash(_ uid: Int, _ key: String) { lock.withLock { _ = stashed[uid, default: []].insert(key) } }
    func unstash(_ uid: Int, _ key: String) { lock.withLock { _ = stashed[uid]?.remove(key) } }

    /// Whether the background route has something for the request: a response to give back, or
    /// the switch for a navigation.
    func wants(_ request: WebProxyRequest) -> Bool {
        let key = Self.key(request.url)
        return lock.withLock {
            if stashed[request.uid]?.contains(key) == true { return true }
            guard request.navigation, let until = armed[request.uid] else { return false }
            return until > Date()
        }
    }

    /// Takes the switch for a navigation: once.
    func take(_ request: WebProxyRequest) -> Bool {
        lock.withLock {
            guard request.navigation, let until = armed.removeValue(forKey: request.uid) else { return false }
            return until > Date()
        }
    }

    /// One spelling per URL: what the page asks for and what the app stashed match (default port,
    /// empty path, case of scheme and host, no fragment).
    static func key(_ text: String) -> String {
        guard var parts = URLComponents(string: text) else { return text }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        parts.fragment = nil
        return parts.string ?? text
    }
}
