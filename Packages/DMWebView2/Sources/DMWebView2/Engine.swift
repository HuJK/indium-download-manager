import CWebView2
import DMCore
import DMRuntime
import DMSniff
import DMSockets
import DMWeb
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// WebView2 behind the web port (DMWeb). A plug-in's website data is a folder and browser processes of its own.
@MainActor
public final class WebView2Engine: WebEngine {
    /// Where things are.
    public struct Places: Sendable {
        /// What sites leave, a folder for each plug-in.
        public var data: URL
        /// WebView2Loader.dll.
        public var loader: URL
        public init(data: URL, loader: URL) { (self.data, self.loader) = (data, loader) }
    }

    let places: Places
    /// Of the app's and the plug-ins' own pages (`PageServer.scheme`): they have to be known before there is any page.
    let schemes: [String]
    /// The certificates of the app's local proxy are made with it, and good for all web views.
    private let key: SocketProxyKey
    let crossing: Crossing
    private var profiles: [UUID: WebView2Profile] = [:]
    private var port: Task<UInt16, any Error>?

    public init(_ places: Places, key: SocketProxyKey, schemes: [String]) {
        (self.places, self.key, self.schemes) = (places, key, schemes)
        crossing = Crossing(SocketProxyNetwork(key: key))
        Web.begin(places.loader)
        Task.detached(priority: .utility) { [data = places.data] in
            for mark in (try? FileManager.default.contentsOfDirectory(at: data, includingPropertiesForKeys: nil)) ?? [] where mark.pathExtension == Self.going { Self.remove(mark) }
        }
    }

    /// A folder that is to go has a file with its name and this ending beside it. The app may be quit before it is gone: then it goes at the
    /// next start.
    private nonisolated static let going = "gone"

    /// Whether the folder is gone, and the mark with it.
    @discardableResult
    private nonisolated static func remove(_ mark: URL) -> Bool {
        let folder = mark.deletingPathExtension()
        try? FileManager.default.removeItem(at: folder)
        guard !FileManager.default.fileExists(atPath: folder.path) else { return false }
        try? FileManager.default.removeItem(at: mark)
        return true
    }

    public func profile(_ id: UUID) -> any WebProfile {
        if let known = profiles[id] { return known }
        let made = WebView2Profile(folder(id), user: profiles.count + 1, self)
        profiles[id] = made
        return made
    }

    private func folder(_ id: UUID) -> URL { places.data.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }

    public func removeProfile(_ id: UUID) async {
        await profiles.removeValue(forKey: id)?.end()
        guard FileManager.default.fileExists(atPath: folder(id).path) else { return }
        let mark = folder(id).appendingPathExtension(Self.going)
        try? Data().write(to: mark)
        // Its last process may still be letting go of a file; on a busy computer that takes a while.
        for _ in 0..<300 where !Self.remove(mark) { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    public func makePage(_ profile: any WebProfile, _ options: BrowserPageOptions) -> any BrowserPage {
        let page = WebView2Page(profile as! WebView2Profile, options, WebView2Content())
        page.begin()
        return page
    }

    /// The words Edge starts with.
    func arguments() async throws -> String {
        let port = port ?? Task { [crossing] in try await crossing.start(failed: { Task { @MainActor [weak self] in self?.port = nil } }) }
        self.port = port
        let number: UInt16
        do { number = try await port.value } catch {
            self.port = nil
            throw error
        }
        let off = ["CalculateNativeWinOcclusion", "BackForwardCache", "Prerender2"].joined(separator: ",")
        return ["--proxy-server=http://127.0.0.1:\(number)", "--ignore-certificate-errors-spki-list=\(key.hash.base64EncodedString())",
                // Calls would go around the proxy.
                "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
                // Pages go on out of sight, and a document that was left is gone, as elsewhere.
                "--disable-features=\(off)", "--disable-background-timer-throttling", "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows",
                "--autoplay-policy=no-user-gesture-required"].joined(separator: " ")
    }
}

/// A plug-in's website data.
@MainActor
final class WebView2Profile: WebProfile {
    let engine: WebView2Engine
    /// Whom the crossing knows it as.
    let user: Int
    private let folder: URL
    private var place: Task<Int64, any Error>?
    private var ended: CheckedContinuation<Void, Never>?
    private var pages: [() -> WebView2Page?] = []
    private var isGone = false

    init(_ folder: URL, user: Int, _ engine: WebView2Engine) {
        (self.folder, self.user, self.engine) = (folder, user, engine)
        engine.crossing.set(route, for: user)
    }

    var route = WebRoute.direct { didSet { engine.crossing.set(route, for: user) } }

    func add(_ page: WebView2Page) {
        pages.removeAll { $0() == nil }
        pages.append { [weak page] in page }
    }
    private var open: [WebView2Page] { pages.compactMap { $0() }.filter { !$0.isClosed } }

    // MARK: Its processes

    /// The number of its place, once Edge can start there.
    func begin() async throws -> Int64 {
        if let place { return try await place.value }
        let new = Task { () throws -> Int64 in
            let arguments = try await engine.arguments()
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let number = Web.number()
            let failure = await withCheckedContinuation { (made: CheckedContinuation<String, Never>) in
                Web.listen(number) { [weak self] event in
                    if event.what == "place" { made.resume(returning: event.b) }
                    if event.what == "placeEnded" { self?.hasEnded(number) }
                }
                indium_web_place(number, folder.path, arguments, engine.schemes.joined(separator: " "))
            }
            guard failure.isEmpty else {
                Web.forget(number)
                throw JSHostError("Error", "WebView2: \(failure)")
            }
            return number
        }
        place = new
        do { return try await new.value } catch {
            place = nil
            throw error
        }
    }

    /// All its processes died: the next page starts others.
    func died() {
        guard let place else { return }
        self.place = nil
        Task {
            guard let number = try? await place.value else { return }
            Web.forget(number)
            indium_web_place_end(number)
        }
    }

    private func hasEnded(_ number: Int64) {
        Web.forget(number)
        ended?.resume()
        ended = nil
    }

    func end() async {
        isGone = true
        open.forEach { $0.close() }
        keeper?.close()
        keeper = nil
        guard let place, let number = try? await place.value else { return }
        self.place = nil
        let patience = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if !Task.isCancelled { self?.hasEnded(number) }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            ended = done
            indium_web_place_end(number)
        }
        patience.cancel()
    }

    // MARK: Cookies

    /// Only a page can say what the cookies are: where there is none, an empty one is made for a while.
    private var keeper: WebView2Page?
    private var uses = 0

    private func ask(_ method: String, _ parameters: JSHostValue = [:]) async throws -> JSHostValue {
        guard !isGone else { throw Web.gone }
        if let page = open.first(where: { $0.isReady && $0 !== keeper }) { return try await page.ask(method, parameters) }
        let page = keeper ?? {
            let made = WebView2Page(self, BrowserPageOptions(), WebView2Content())
            made.begin()
            keeper = made
            return made
        }()
        uses += 1
        let use = uses
        defer {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, uses == use else { return }
                keeper?.close()
                keeper = nil
            }
        }
        await page.ready()
        return try await page.ask(method, parameters)
    }

    func cookies() async -> [HTTPCookie] { ((try? await ask("Storage.getCookies"))?["cookies"]?.arrayValue ?? []).compactMap(HTTPCookie.init(engine:)) }

    func setCookie(_ cookie: HTTPCookie) async {
        _ = try? await ask("Network.setCookie", .object(cookie.forEngine))
        await look()
    }

    func deleteCookie(_ cookie: HTTPCookie) async {
        _ = try? await ask("Network.deleteCookies", ["name": .string(cookie.name), "domain": .string(cookie.domain), "path": .string(cookie.path)])
        await look()
    }

    func clear() async {
        let page: WebView2Page
        if let one = open.first(where: \.isReady) { page = one } else {
            _ = await cookies() // makes one
            guard let one = keeper else { return }
            page = one
        }
        let number = page.number
        _ = try? await Web.ask(number) { indium_web_do(number, "clear", $0) }.value()
        await look()
    }

    // The engine tells nobody when a cookie changes: while somebody wants to know, it is asked.
    private var observers: [UUID: @MainActor () -> Void] = [:]
    private var known: Set<String>?
    private var watch: Task<Void, Never>?

    func observeCookies(_ changed: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        observers[id] = changed
        if watch == nil {
            watch = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.look()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
        return id
    }

    func stopObserving(_ observer: UUID) {
        observers[observer] = nil
        guard observers.isEmpty else { return }
        watch?.cancel()
        (watch, known) = (nil, nil)
    }

    /// Something happened that may have changed them.
    func look() async {
        // Without a page nobody but the app changes them.
        guard !observers.isEmpty, open.contains(where: \.isReady) else { return }
        guard let found = (try? await ask("Storage.getCookies"))?["cookies"]?.arrayValue else { return }
        let now = Set(found.map(\.jsonString)), before = known
        known = now
        if let before, before != now { observers.values.forEach { $0() } }
    }
}

extension HTTPCookie {
    /// As the DevTools protocol has it.
    fileprivate convenience init?(engine cookie: JSHostValue) {
        guard let name = cookie["name"]?.stringValue, let domain = cookie["domain"]?.stringValue else { return nil }
        var parts: [HTTPCookiePropertyKey: Any] = [.name: name, .value: cookie["value"]?.stringValue ?? "", .domain: domain, .path: cookie["path"]?.stringValue ?? "/"]
        if let end = cookie["expires"]?.doubleValue, end > 0 { parts[.expires] = Date(timeIntervalSince1970: end) }
        if cookie["secure"]?.boolValue == true { parts[.secure] = "TRUE" }
        if cookie["httpOnly"]?.boolValue == true { parts[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let site = cookie["sameSite"]?.stringValue?.lowercased() { parts[HTTPCookie.sameSiteKey] = site }
        self.init(properties: parts)
    }

    fileprivate var forEngine: [String: JSHostValue] {
        var parts: [String: JSHostValue] = ["name": .string(name), "value": .string(value), "path": .string(path), "secure": .bool(isSecure), "httpOnly": .bool(isHTTPOnly)]
        // Of one host alone: it has no domain, only the address it is from.
        if domain.hasPrefix(".") { parts["domain"] = .string(domain) } else {
            parts["url"] = .string("\(isSecure ? "https" : "http")://\(domain.contains(":") ? "[\(domain)]" : domain)\(path)")
        }
        if let expiresDate { parts["expires"] = .number(expiresDate.timeIntervalSince1970) }
        if let sameSite, let known = ["lax": "Lax", "strict": "Strict", "none": "None"][sameSite] { parts["sameSite"] = .string(known) }
        return parts
    }
}
