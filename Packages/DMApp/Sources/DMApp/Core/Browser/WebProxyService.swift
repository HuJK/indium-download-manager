import Foundation
import DMCore
import DMSniff
import DMWeb

/// The web area's local proxy (plan section 10, sniffing and takeover by the proxy): plugins that declare downloads
/// (not all `off`) or sniffing get it on their website data store, so every request of their pages
/// goes through it. The app sees each response (sniffing) and can take a download over without
/// sending the request again. One proxy for the app; each plugin connects as its own proxy user.
///
/// iOS takes a suspended app's sockets back: the proxy fails then and starts again (same key and
/// credential, a new port) when the app is active, and the data stores get the new port. While it
/// is down, pages load without it and downloads use the fallback (fallback): WebKit saves forms, GETs are
/// sent again.
///
/// Cookie custody (plan section 9, cookie custody in the proxy): a plugin whose code may not read its login
/// (`cookies` is `none` or `managed`) always goes through the proxy, which keeps its HttpOnly
/// cookies (`WebProxyCookieVault`) so its web views never have them. Such a plugin's pages do not
/// load while the proxy is down: going direct would hand the cookies to WebKit.
@MainActor
final class WebProxyService {
    private let handler = Handler()
    /// The background route (plan section 10, the proxy's two routes): which browsers' next navigation goes to
    /// the background session, and which URLs have a response to give back.
    let routes = BackgroundRoutes()
    private var server: (any LocalProxy)?
    private var starting = false
    private var checking = false
    private var uids: [String: Int] = [:]
    private var ownUIDs: [Own: Int] = [:]
    private var pluginIDs: [Int: String] = [:]
    private var profiles: [String: any WebProfile] = [:]
    private var vaults: [String: WebProxyCookieVault] = [:]
    private let policies = ProxyPolicies()
    /// Why the proxy is not running (shown where the fallback matters); nil while it runs.
    private(set) var problem: String? = L("The local proxy hasn't started yet")
    weak var model: AppModel?

    init() {
        handler.service = self
        handler.routes = routes
    }

    /// The user came back to the app: its sockets may be gone.
    func cameBack() {
        if server == nil { start() } else { Task { await restartIfDead() } }
    }

    var isRunning: Bool { server != nil }

    /// Starts the proxy when it is not running.
    func start() {
        guard server == nil, !starting else { return }
        let server: any LocalProxy
        do {
            guard let platform = model?.platform else { return }
            server = try platform.localProxy(handler) { [policies] in policies.of($0) }
        } catch {
            problem = L("Couldn't make the local proxy's key")
            return
        }
        starting = true
        server.failed = { [weak self] in
            Task { @MainActor in self?.lost() }
        }
        Task {
            do {
                try await server.start()
                self.server = server
                self.problem = nil
                for (pluginID, profile) in self.profiles { self.configure(profile, pluginID: pluginID) }
            } catch {
                self.problem = L("The local proxy couldn't start: \(error.localizedDescription)")
                NSLog("[proxy] cannot start: \(error)")
            }
            self.starting = false
        }
    }

    /// Finds out whether the proxy still listens, and starts it again when it does not (its sockets
    /// can go without notice). True when it was dead and is up again: a page that failed can be loaded
    /// once more.
    @discardableResult
    func restartIfDead() async -> Bool {
        guard let server, !checking else { return false }
        checking = true
        defer { checking = false }
        if await server.isListening() { return false }
        guard self.server === server else { return self.server != nil }
        NSLog("[proxy] its sockets are gone; starting again")
        server.failed = nil
        server.stop()
        lost()
        for _ in 0..<50 where self.server == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        return self.server != nil
    }

    private func lost() {
        server = nil
        problem = L("The local proxy stopped (the system took its connections back while the app was in the background); it starts again when you return to the app")
        // Pages go direct meanwhile, except where the proxy keeps the cookies or there are firewall
        // rules (they wait for it).
        for (pluginID, profile) in profiles where !waits(pluginID) { profile.route = .direct }
        if model?.isInForeground == true { start() }
    }

    /// Whether the proxy keeps a plugin's HttpOnly cookies: its code may not read its login (the
    /// mode it declared, or the one the user chose in its settings).
    static func keepsCookies(of plugin: InstalledPlugin) -> Bool { plugin.cookieCustody }

    /// Puts a plugin's pages behind the proxy when the plugin wants it, or when the proxy keeps
    /// its cookies. Call before its pages load, and again when its mode changed (an update, the
    /// user's custody switch).
    func attach(_ profile: any WebProfile, plugin: InstalledPlugin) {
        let custody = Self.keepsCookies(of: plugin)
        if !custody {
            // It may read its login now: what the proxy kept goes back to the engine.
            let kept = vaults.removeValue(forKey: plugin.id)
            if kept != nil {
                for uid in proxyUsers(of: plugin.id) { server?.keepCookies(nil, for: uid) }
            }
            returnKeptCookies(of: plugin.id, from: kept, to: profile)
        }
        guard custody || hasRules(plugin) || plugin.manifest.screen?.permissions.web?.usesProxy == true else {
            // Neither any more: its pages go direct.
            if profiles.removeValue(forKey: plugin.id) != nil { profile.route = .direct }
            return
        }
        profiles[plugin.id] = profile
        if custody, let vault = vault(for: plugin) { takeHttpOnlyCookies(from: profile, into: vault) }
        configure(profile, pluginID: plugin.id)
    }

    /// The firewall's rules changed: with rules of the user's, every plugin's pages go through the
    /// proxy, which is where they are checked.
    func rulesChanged() {
        guard let model else { return }
        for (pluginID, profile) in model.webProfiles {
            if let plugin = model.plugins.plugin(pluginID) { attach(profile, plugin: plugin) }
        }
    }

    /// Whether a plugin's pages must not go around the proxy while it is down.
    private func waits(_ pluginID: String) -> Bool { vaults[pluginID] != nil || hasRules(model?.plugins.plugin(pluginID)) }

    /// Rules of the user's, the app's or the plugin's: only the proxy can hold web pages to them.
    private func hasRules(_ plugin: InstalledPlugin?) -> Bool {
        Firewall.shared.hasCustomRules || plugin?.userFirewall.isEmpty == false
    }

    private func configure(_ profile: any WebProfile, pluginID: String) {
        guard let server else {
            // Not started yet: such pages wait.
            if waits(pluginID) { profile.route = .none }
            return
        }
        let uid = uid(for: pluginID)
        policies.set(model?.plugins.plugin(pluginID)?.pagePolicy, for: uid)
        server.keepCookies(vaults[pluginID], for: uid)
        let way = server.address(uid: uid)
        profile.route = .proxy(port: way.port, user: way.user, password: way.password)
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
        profiles[pluginID] = nil
        for uid in proxyUsers(of: pluginID) { server?.keepCookies(nil, for: uid) }
        try? FileManager.default.removeItem(at: Self.vaultFile(for: pluginID))
    }

    static func vaultFile(for pluginID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = pluginID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "plugin"
        return base.appendingPathComponent("ProxyCookies", isDirectory: true).appendingPathComponent(name + ".json")
    }

    /// HttpOnly cookies already in the engine's store (from before, or from a way the proxy does not see,
    /// like a WebSocket's handshake) move to the keeper.
    private func takeHttpOnlyCookies(from profile: any WebProfile, into vault: WebProxyCookieVault) {
        Task { @MainActor in
            for cookie in await profile.cookies() where cookie.isHTTPOnly {
                vault.set(cookie)
                await profile.deleteCookie(cookie)
            }
        }
    }

    /// A plugin that may now read its login (it changed to `read`): kept cookies go back to the engine,
    /// from the keeper in memory when there is one (it has the session cookies too), else its file.
    private func returnKeptCookies(of pluginID: String, from vault: WebProxyCookieVault?, to profile: any WebProfile) {
        let file = Self.vaultFile(for: pluginID)
        let saved = FileManager.default.fileExists(atPath: file.path)
        guard vault != nil || saved else { return }
        let kept = (vault ?? WebProxyCookieVault(file: file)).allCookies()
        vault?.removeAll()
        try? FileManager.default.removeItem(at: file)
        Task { @MainActor in
            for cookie in kept { await profile.setCookie(cookie) }
        }
    }

    /// How the application's own requests for a plugin's pages reach the network.
    enum Route {
        /// Directly: the proxy does not keep the plugin's cookies, and there are no firewall rules.
        case direct
        /// Through the proxy as the plugin's first party: the kept cookies go along and stay kept.
        case proxy(WebRoute, any LocalProxy)
        /// The proxy keeps the cookies or checks the rules, and is not running: no request.
        case unavailable
    }

    /// - Parameters:
    ///   - login: the plugin whose pages' login goes along; nil for a request without one.
    ///   - policy: the rules it is held to besides the app's.
    func route(login plugin: InstalledPlugin?, under policy: NetworkPolicy) -> Route {
        let vault = plugin.flatMap(vault(for:))
        if vault == nil, !Firewall.shared.hasCustomRules, policy.layers.isEmpty { return .direct }
        guard let server else { return .unavailable }
        // One proxy user for each login under each set of rules; without a login nothing is kept.
        let who = Own(login: vault == nil ? nil : plugin?.id, policy: policy)
        let uid: Int
        if let own = ownUIDs[who] {
            uid = own
        } else {
            uid = 60_000 + ownUIDs.count
            ownUIDs[who] = uid
        }
        policies.set(policy, for: uid)
        server.keepCookies(vault, for: uid, firstParty: vault != nil)
        let way = server.address(uid: uid)
        return .proxy(.proxy(port: way.port, user: way.user, password: way.password), server)
    }

    /// The application's own requests for a plugin's pages (a script's `GM_xmlhttpRequest`).
    private struct Own: Hashable { var login: String?; var policy: NetworkPolicy }

    private func proxyUsers(of pluginID: String) -> [Int] {
        (uids[pluginID].map { [$0] } ?? []) + ownUIDs.filter { $0.key.login == pluginID }.map(\.value)
    }

    func uid(for pluginID: String) -> Int {
        if let uid = uids[pluginID] { return uid }
        let uid = 10_000 + uids.count
        uids[pluginID] = uid
        pluginIDs[uid] = pluginID
        return uid
    }

    /// Whether a plugin's pages go through the proxy now.
    func isProxied(_ pluginID: String) -> Bool { server != nil && profiles[pluginID] != nil }

    /// Why the proxy could not load a page's address, which the engine only sees as a closed connection.
    func failure(for url: URL) -> URLError.Code? { server?.failure(for: url.absoluteString) }

    /// The user took back an accepted certificate: connections made with it are not used again.
    func dropConnections(to url: URL) {
        guard let host = url.host else { return }
        server?.dropConnections(host: host, port: url.port ?? 443)
    }

    /// The host asked to be reached over good HTTPS only.
    func requiresSecure(_ host: String) -> Bool { server?.requiresSecure(host: host) ?? false }

    /// Whether a certificate is the proxy's own leaf for a host (only this app's pages accept it). Nil: not the proxy's.
    func trusts(_ certificate: WebCertificate) -> Bool? { server?.isOwn(certificate.leaf) == true ? true : nil }

    /// A plugin's next navigation goes to the background session (its `indium.browser.backgroundRoute`):
    /// once, until `until`. Nil turns it off.
    func armBackgroundRoute(_ pluginID: String, until: Date?) {
        routes.arm(uid(for: pluginID), until: until)
    }

    // MARK: From the proxy

    fileprivate func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) -> Bool {
        guard let pluginID = pluginIDs[request.uid] ?? ownUIDs.first(where: { $0.value == request.uid })?.key.login,
              let url = URL(string: request.url), let host = url.host, let model else { return false }
        return model.certificates.allows(certificate, error, host: host, port: url.port ?? 443, pluginID: pluginID)
    }

    fileprivate func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
        guard let pluginID = pluginIDs[request.uid], let browser = model?.existingBrowser(for: pluginID) else { return nil }
        return await browser.answer(request, route: routes.take(request))
    }

    fileprivate func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
        guard let pluginID = pluginIDs[request.uid], let browser = model?.existingBrowser(for: pluginID) else { return .pass }
        return await browser.proxied(request, status: status, fields: fields)
    }

    fileprivate func began(_ request: WebProxyRequest, fields: [WebProxyHead.Field], with bytes: Data) {
        guard let pluginID = pluginIDs[request.uid], let browser = model?.existingBrowser(for: pluginID), browser.looksAtBeginnings else { return }
        browser.began(request, headers: Dictionary(fields.map { ($0.name.lowercased(), $0.value) }) { first, _ in first }, with: bytes)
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

        /// Certificates the device does not trust: only the ones the user accepted (`CertificateStore`).
        func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool {
            await service?.proceed(request, certificate: certificate, error: error) ?? false
        }

        /// May wait for the user (a download to confirm): the proxy holds the response meanwhile.
        func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
            guard let service else { return .pass }
            return await service.responded(request, status: status, fields: fields)
        }

        /// Playlists that do not say what they are. What has a clear type of its own is not looked at.
        func wantsBeginning(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) -> Bool {
            guard request.method.uppercased() == "GET", status == 200 || status == 206, let url = URL(string: request.url) else { return false }
            let type = fields.first { $0.name.lowercased() == "content-type" }?.value.lowercased() ?? ""
            return RichBrowser.media(url, type: type) == nil && !["text/css", "text/javascript", "application/javascript", "font/"].contains { type.hasPrefix($0) }
        }

        func began(_ request: WebProxyRequest, fields: [WebProxyHead.Field], with bytes: Data) {
            // Nearly every response stops here, before the main actor.
            guard RichBrowser.playlist(bytes) != nil else { return }
            Task { @MainActor [weak service] in service?.began(request, fields: fields, with: bytes) }
        }
    }
}

/// The rules of each of the proxy's users besides the app's own; read on the proxy's queue.
private final class ProxyPolicies: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Int: NetworkPolicy] = [:]
    func set(_ policy: NetworkPolicy?, for uid: Int) { lock.withLock { all[uid] = policy } }
    func of(_ uid: Int) -> NetworkPolicy? { lock.withLock { all[uid] } }
}

/// A taken-over response's body on its way into the URLSession engine's partial file.
final class ProxyDownloadSink: WebProxySink, @unchecked Sendable {
    let transfer: AdoptedTransfer
    init(_ transfer: AdoptedTransfer) { self.transfer = transfer }
    func begin(cancel: @escaping @Sendable () -> Void) { transfer.begin(cancel: cancel) }
    func receive(_ data: Data) { transfer.receive(data) }
    func finish(_ error: (any Error)?) { transfer.finish(error) }
}

/// The background route's state the proxy reads on its own queue (plan section 10, the proxy's two routes).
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
