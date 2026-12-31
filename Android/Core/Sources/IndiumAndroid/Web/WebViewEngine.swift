import DMCore
import DMRuntime
import DMSniff
import DMSockets
import DMWeb
import Foundation

/// Android's web view behind the web port (DMWeb). It is in Kotlin (`web/`): this end keeps what the port means, and tells it
/// what to do. A page has a number, by which both ends know it.
@MainActor
final class WebViewEngine: WebEngine {
    private var profiles: [UUID: WebViewProfile] = [:]
    private var pages: [Int: Kept] = [:]
    private struct Kept { weak var page: WebViewPage? }
    /// Pages Kotlin made for a window that is about to open, until the opener's app says whether it wants it.
    private var unclaimed: [Int: WebViewPage] = [:]
    private var last = 0

    /// The key of the app's own certificates: the web views take them (`OwnCertificates.kt`).
    let key = SocketProxyKey()
    let network: SocketProxyNetwork
    let crossing: Crossing

    /// The channel's name in a page: another one at each start.
    let port = "i" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    /// The web view gives scripts worlds of their own (since 2026).
    private(set) var hasWorlds = false
    /// The web views have their proxy. Before that nothing is loaded: it would go around it.
    private var isReady = false, isStarting = false
    private var waiting: [@MainActor () -> Void] = []
    /// Responses the app's proxy took over just now: the web view tells of the same download.
    private var taken: [(user: String, url: String, at: Date)] = []

    init() {
        network = SocketProxyNetwork(key: key, trust: SystemTrust().judge)
        crossing = Crossing(network)
        crossing.cameToNothing = { request, code in Task { @MainActor [weak self] in self?.nothingCame(request, code) { $0.own.number == request.uid } } }
    }

    // MARK: Start

    /// With the first page, or the first question about cookies: loading Android's web view takes a while.
    func whenReady(_ then: @escaping @MainActor () -> Void) {
        if isReady {
            tellIfOld()
            return then()
        }
        waiting.append(then)
        guard !isStarting else { return }
        isStarting = true
        Task { await start() }
    }

    private func start() async {
        do {
            let port = try await crossing.start(failed: { Task { @MainActor [weak self] in await self?.start() } })
            let answer = await Kotlin.wait("web/start", ["port": .number(Double(port)), "realm": .string(crossing.realm), "key": .string(key.publicKey.base64EncodedString()), "name": .string(self.port)])
            hasWorlds = answer?["worlds"]?.boolValue == true
            let version = answer?["version"]?.stringValue ?? "?"
            if answer?["suits"]?.boolValue == false { oldVersion = version }
            Kotlin.log("web view \(version), worlds: \(hasWorlds)")
        } catch { return Kotlin.log("the web views have no proxy: \(error)", error: true) }
        isReady = true
        tellIfOld()
        let all = waiting
        waiting = []
        all.forEach { $0() }
    }

    /// The web view cannot keep what plug-ins have apart, and shows no page. Android updates it as it does an app; 133 is the
    /// oldest one this was tried with.
    private var oldVersion: String?
    var isTooOld: (@MainActor (_ version: String) -> Void)?
    private func tellIfOld() { if let oldVersion { isTooOld?(oldVersion) } }

    // MARK: The port

    func profile(_ id: UUID) -> any WebProfile { webViewProfile(id) }

    private func webViewProfile(_ id: UUID) -> WebViewProfile {
        if let known = profiles[id] { return known }
        let made = WebViewProfile(id, number: profiles.count + 1, self)
        profiles[id] = made
        return made
    }

    func removeProfile(_ id: UUID) async {
        // It may have one from an earlier start that nothing has used since.
        if let known = profiles.removeValue(forKey: id) { await known.clear() } else { await withCheckedContinuation { done in whenReady { done.resume() } } }
        Kotlin.ask("web/remove", ["profile": .string(id.uuidString)])
    }

    func makePage(_ profile: any WebProfile, _ options: BrowserPageOptions) -> any BrowserPage {
        let page = WebViewPage(next(), profile as! WebViewProfile, options, WebViewContent(self), self)
        keep(page)
        return page
    }

    private func next() -> Int { last += 1; return last }
    private func keep(_ page: WebViewPage) {
        pages[page.number] = Kept(page: page)
        page.make()
    }
    func gone(_ number: Int) { (pages[number], unclaimed[number]) = (nil, nil) }

    // MARK: The app's local proxy

    /// - Parameter user: whom it knows the client as.
    func nothingCame(_ request: WebProxyRequest, _ code: URLError.Code?, user: String) {
        if code == nil {
            taken.removeAll { $0.at.timeIntervalSinceNow < -15 }
            taken.append((user, Self.key(request.url), Date()))
        }
        nothingCame(request, code) { $0.own.user == user }
    }

    private func nothingCame(_ request: WebProxyRequest, _ code: URLError.Code?, _ isIts: (WebViewPage) -> Bool) {
        guard request.navigation else { return }
        let loading = pages.values.compactMap(\.page).filter { $0.isComing && isIts($0) }
        // One that was sent on is known by nothing but that it is the only one.
        let page = loading.first { $0.url.map { Self.key($0.absoluteString) } == Self.key(request.url) } ?? (request.document && loading.count == 1 ? loading[0] : nil)
        page?.nothingCame(code)
    }

    func wasTaken(_ url: URL, from profile: WebViewProfile) -> Bool {
        guard let user = profile.user else { return false }
        return taken.contains { $0.user == user && $0.url == Self.key(url.absoluteString) && $0.at.timeIntervalSinceNow > -15 }
    }

    private static func key(_ url: String) -> String { BackgroundRoutes.key(url) }

    // MARK: From Kotlin

    /// `web/<what>`.
    func heard(_ what: String, _ values: [String: JSONValue]) -> String? {
        if what == "cookiesChanged" {
            profiles.values.first { $0.name == values["profile"]?.stringValue }?.cookiesChanged()
            return nil
        }
        guard let number = values["page"]?.intValue, let page = pages[number]?.page else { return nil }
        switch what {
        case "window":
            let new = WebViewPage(next(), page.own, page.options, page.webViewContent, self)
            unclaimed[new.number] = new
            keep(new)
            return "\(new.number)"
        case "opens":
            guard let made = values["made"]?.intValue, let url = values["url"]?.stringValue.flatMap(URL.init(string:)), let new = unclaimed.removeValue(forKey: made) else { return nil }
            if page.opens(url, new) { return "yes" }
            new.close()
            return nil
        default:
            return page.heard(what, values)
        }
    }

    /// `message/<page>/<frame>`: what a script posted, as it is.
    func message(_ path: Substring, _ data: Data) {
        let parts = path.split(separator: "/").compactMap { Int($0) }
        guard parts.count == 2, let page = pages[parts[0]]?.page else { return }
        page.message(parts[1], data)
    }
}

/// Whether the system trusts a server, asked in Kotlin. What it said stays good for a while: a page makes many connections.
private final class SystemTrust: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [String: (WebProxyDistrust?, Date)] = [:]

    @Sendable func judge(_ chain: [Data], _ host: String) -> WebProxyDistrust? {
        let key = host + "\n" + chain.map { $0.base64EncodedString() }.joined(separator: "\n")
        if let (said, at) = lock.withLock({ known[key] }), at.timeIntervalSinceNow > -600 { return said }
        let answer = Kotlin.ask("web/distrust", ["host": .string(host), "chain": .array(chain.map { .string($0.base64EncodedString()) })])?.stringValue ?? "untrusted"
        let said: WebProxyDistrust? = switch answer {
        case "none": nil
        case "expired": .expired
        case "notYetValid": .notYetValid
        case "wrongHost": .wrongHost
        case "revoked": .revoked
        default: .untrusted
        }
        lock.withLock {
            if known.count > 500 { known.removeAll() }
            known[key] = (said, Date())
        }
        return said
    }
}

/// The scripts of a page and of the windows it opens.
@MainActor
final class WebViewContent: WebContent {
    typealias Reply = @MainActor (Any?, String?) -> Void
    enum Ear {
        case hears(@MainActor (any BrowserPage, WebMessage) -> Void)
        case answers(@MainActor (any BrowserPage, WebMessage, @escaping Reply) -> Void)
    }

    private unowned let engine: WebViewEngine
    private var scripts: [WebScript] = []
    /// By world and name.
    private(set) var ears: [WebWorld: [String: Ear]] = [:]
    private var pages: [() -> WebViewPage?] = []
    private var isDue = false

    init(_ engine: WebViewEngine) { self.engine = engine }

    func add(_ page: WebViewPage) {
        pages.removeAll { $0() == nil }
        pages.append { [weak page] in page }
    }

    func setScripts(_ scripts: [WebScript]) {
        self.scripts = scripts
        changed()
    }
    func addScript(_ script: WebScript) {
        scripts.append(script)
        changed()
    }
    func listen(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage) -> Void) { add(name, world, .hears(hear)) }
    func answer(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void) {
        add(name, world, .answers(hear))
    }
    private func add(_ name: String, _ world: WebWorld, _ ear: Ear) {
        guard ears[world]?[name] == nil else { return }
        ears[world, default: [:]][name] = ear
        changed()
    }
    func silence() {
        ears = [:]
        changed()
    }

    /// Many come at once: they go to the pages together, at the latest when one loads.
    private func changed() {
        guard !isDue else { return }
        isDue = true
        Task { [weak self] in self?.send() }
    }

    func send() {
        guard isDue else { return }
        engine.whenReady { [weak self] in
            guard let self, isDue else { return }
            isDue = false
            pages.compactMap { $0() }.forEach(install)
        }
    }

    // MARK: As the web view takes them

    private static let agent = file("agent"), ownPage = file("own-page")
    private static func file(_ name: String) -> String {
        Bundle.app.url(forResource: name, withExtension: "js", subdirectory: "Web").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    func install(on page: WebViewPage) {
        let worlds = [.page] + Set(scripts.map(\.world) + ears.keys).filter { $0 != .page }.sorted { $0.name! < $1.name! }
        var all: [JSONValue] = []
        func add(_ source: String, _ world: WebWorld, atEnd: Bool = false) {
            all.append(.object(["source": .string(source), "world": .string(world.name ?? ""), "end": .bool(atEnd)]))
        }
        for world in worlds {
            let names = JSHostValue.object((ears[world] ?? [:]).mapValues { if case .answers = $0 { .bool(true) } else { .bool(false) } })
            add(Self.agent.replacingOccurrences(of: "(PORT, WORLD, NAMES, ALONE)", with: "(\(quoted(engine.port)), \(quoted(world.name ?? "")), \(names.jsonString), \(engine.hasWorlds))"), world)
        }
        if page.options.server != nil { add(Self.ownPage.replacingOccurrences(of: "(PORT)", with: "(\(quoted(engine.port)))"), .page) }
        for script in scripts {
            var source = dressed(script.source, script.world)
            if script.mainFrameOnly { source = "if (window === window.top) {\n\(source)\n}" }
            if script.atEnd, !engine.hasWorlds {
                source = "((run) => { document.readyState === 'loading' ? document.addEventListener('DOMContentLoaded', run, { once: true }) : run(); })(() => {\n\(source)\n});"
            }
            add(source, script.world, atEnd: script.atEnd)
        }
        Kotlin.ask("web/scripts", ["page": .number(Double(page.number)), "worlds": .array(worlds.map { .string($0.name ?? "") }), "scripts": .array(all)])
    }

    /// Where all worlds are the page's, a script of another one at least has listeners the page does not see.
    func dressed(_ source: String, _ world: WebWorld) -> String {
        guard !engine.hasWorlds, let name = world.name else { return source }
        return "((webkit) => {\n\(source.replacingOccurrences(of: "window.webkit", with: "webkit"))\n})(window[\(quoted(engine.port))]?.kit[\(quoted(name))]);"
    }

    private func quoted(_ text: String) -> String { JSHostValue.string(text).jsonString }
}

/// The cookies and storage of a plug-in's pages: a profile of the web view's.
@MainActor
final class WebViewProfile: WebProfile {
    let name: String
    let number: Int
    private unowned let engine: WebViewEngine
    private var observers: [UUID: @MainActor () -> Void] = [:]

    init(_ id: UUID, number: Int, _ engine: WebViewEngine) {
        (name, self.number, self.engine) = (id.uuidString, number, engine)
        engine.crossing.set(route, for: number)
    }

    var route = WebRoute.direct { didSet { engine.crossing.set(route, for: number) } }
    /// Whom the app's local proxy knows it as.
    var user: String? { if case .proxy(_, let user, _) = route { user } else { nil } }

    private func ask(_ what: String, _ values: [String: JSONValue] = [:]) async -> JSONValue? {
        await withCheckedContinuation { done in engine.whenReady { done.resume() } }
        return await Kotlin.wait("web/" + what, values.merging(["profile": .string(name)]) { $1 })
    }

    func cookies() async -> [HTTPCookie] {
        var seen: Set<String> = []
        return (await ask("cookies")?.arrayValue ?? []).compactMap { item in
            guard let host = item["host"]?.stringValue, let text = item["cookie"]?.stringValue, let cookie = Self.cookie(text, host) else { return nil }
            return seen.insert([cookie.name, cookie.domain, cookie.path].joined(separator: "\n")).inserted ? cookie : nil
        }
    }

    /// `name=value; domain=.example.com; path=/; expires=...; secure; httponly; samesite=lax`, as the web view writes one.
    private static func cookie(_ text: String, _ host: String) -> HTTPCookie? {
        let parts = text.components(separatedBy: "; "), pair = parts[0].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        var properties: [HTTPCookiePropertyKey: Any] = [.name: String(pair[0]), .value: pair.count > 1 ? String(pair[1]) : "", .domain: host, .path: "/"]
        for part in parts.dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init), value = pair.count > 1 ? pair[1] : ""
            switch pair.first?.lowercased() {
            case "domain" where !value.isEmpty: properties[.domain] = value
            case "path" where !value.isEmpty: properties[.path] = value
            case "expires": if let date = date(value) { properties[.expires] = date }
            case "secure": properties[.secure] = "TRUE"
            case "httponly": properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
            case "samesite": properties[HTTPCookie.sameSiteKey] = value
            default: break
            }
        }
        return HTTPCookie(properties: properties)
    }

    private static let dates: DateFormatter = {
        let format = DateFormatter()
        (format.locale, format.timeZone, format.dateFormat) = (Locale(identifier: "en_US_POSIX"), TimeZone(identifier: "GMT"), "EEE, dd MMM yyyy HH:mm:ss 'GMT'")
        return format
    }()
    private static func date(_ text: String) -> Date? { dates.date(from: text.replacingOccurrences(of: "-", with: " ")) ?? dates.date(from: text) }

    private func set(_ cookie: HTTPCookie, isGone: Bool) async {
        var text = "\(cookie.name)=\(isGone ? "" : cookie.value); Path=\(cookie.path)"
        if cookie.domain.hasPrefix(".") { text += "; Domain=\(cookie.domain.dropFirst())" }
        if isGone { text += "; Max-Age=0" } else if let end = cookie.expiresDate { text += "; Expires=\(Self.dates.string(from: end))" }
        if cookie.isSecure { text += "; Secure" }
        if cookie.isHTTPOnly { text += "; HttpOnly" }
        if let site = cookie.properties?[HTTPCookie.sameSiteKey] { text += "; SameSite=\(site)" }
        let host = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
        _ = await ask("setCookie", ["url": .string("\(cookie.isSecure ? "https" : "http")://\(host.contains(":") ? "[\(host)]" : host)\(cookie.path)"), "cookie": .string(text)])
    }
    func setCookie(_ cookie: HTTPCookie) async { await set(cookie, isGone: false) }
    func deleteCookie(_ cookie: HTTPCookie) async { await set(cookie, isGone: true) }
    func clear() async { _ = await ask("clear") }

    func observeCookies(_ changed: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        observers[id] = changed
        if observers.count == 1 { watch(true) }
        return id
    }
    func stopObserving(_ observer: UUID) {
        if observers.removeValue(forKey: observer) != nil, observers.isEmpty { watch(false) }
    }
    private func watch(_ on: Bool) { engine.whenReady { [name] in Kotlin.ask("web/watch", ["profile": .string(name), "on": .bool(on)]) } }
    func cookiesChanged() { observers.values.forEach { $0() } }
}
