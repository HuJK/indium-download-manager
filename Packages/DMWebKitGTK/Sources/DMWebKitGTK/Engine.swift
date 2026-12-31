import CWebKitGTK
import CWebKitSupport
import DMCore
import DMRuntime
import DMWeb
import Foundation
import FoundationNetworking

/// WebKitGTK behind the web port (DMWeb). GTK's thread has to run its main loop (the screens do that; until then all waits).
@MainActor
public final class WebKitGTKEngine: WebEngine {
    /// Where things are.
    public struct Places: Sendable {
        /// What sites leave, a folder for each plug-in.
        public var data: URL, cache: URL
        /// The folder with the IndiumWebProcess library and nothing else: WebKit loads all that is in it.
        public var helper: URL
        public init(data: URL, cache: URL, helper: URL) { (self.data, self.cache, self.helper) = (data, cache, helper) }
    }

    private let places: Places
    private var profiles: [UUID: WebKitGTKProfile] = [:]
    /// The app's own certificates, by host.
    private var own: [String: Data] = [:]

    public init(_ places: Places) {
        self.places = places
        if ProfileCore.isFlatpak { Gtk.run { indium_drops_by_portal() } }
        Task.detached(priority: .utility) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: places.data.path)) ?? [] where name.hasSuffix(Self.going) {
                if let id = UUID(uuidString: String(name.dropLast(Self.going.count))) { Self.remove(id, in: places) }
            }
        }
    }

    /// Data that is to go has a file with its folder's name and this ending beside it. The app may be quit before it is gone for good: then it
    /// goes at the next start.
    private nonisolated static let going = ".gone"
    private nonisolated static func mark(_ id: UUID, in places: Places) -> URL { places.data.appendingPathComponent(id.uuidString.lowercased() + going) }

    private nonisolated static func remove(_ id: UUID, in places: Places, forGood: Bool = true) {
        for place in [places.data, places.cache] { try? FileManager.default.removeItem(at: folder(id, in: place)) }
        if forGood { try? FileManager.default.removeItem(at: mark(id, in: places)) }
    }

    public func profile(_ id: UUID) -> any WebProfile {
        if let known = profiles[id] { return known }
        let made = WebKitGTKProfile(ProfileCore(data: Self.folder(id, in: places.data), cache: Self.folder(id, in: places.cache), helper: places.helper))
        for (host, leaf) in own { made.core.allow(leaf, for: host) }
        profiles[id] = made
        return made
    }

    private nonisolated static func folder(_ id: UUID, in place: URL) -> URL { place.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }

    public func removeProfile(_ id: UUID) async {
        try? Data().write(to: Self.mark(id, in: places))
        if let known = profiles.removeValue(forKey: id) {
            await known.clear()
            await known.core.end()
        }
        Self.remove(id, in: places, forGood: false)
        // Of a page that was busy when it was closed WebKit still hears something, and makes the folder anew: seen 5 seconds later.
        Task.detached(priority: .utility) { [places] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            Self.remove(id, in: places)
        }
    }

    public func makePage(_ profile: any WebProfile, _ options: BrowserPageOptions) -> any BrowserPage {
        let profile = profile as! WebKitGTKProfile
        let content = WebKitGTKContent(ContentCore())
        let page = WebKitGTKPage(PageCore(profile.core, content.core), content, profile)
        page.begin(options)
        return page
    }

    /// The app's own certificate (DER) for a host is good, for whatever a page loads from there: the local proxy shows one for
    /// each. When this returns, WebKit knows.
    public func accept(_ leaf: Data, for host: String) async {
        guard own[host] != leaf else { return }
        own[host] = leaf
        await withTaskGroup(of: Void.self) { group in
            for profile in profiles.values {
                let core = profile.core
                core.allow(leaf, for: host)
                group.addTask { await core.settle() }
            }
        }
    }
}

// MARK: Data

/// A plug-in's website data: a WebKit context of its own.
final class ProfileCore: @unchecked Sendable {
    private let data: URL, cache: URL, helper: URL
    private(set) var context: UnsafeMutablePointer<WebKitWebContext>!
    private var manager: UnsafeMutablePointer<WebKitWebsiteDataManager>!
    private var cookies: UnsafeMutablePointer<WebKitCookieManager>!
    /// The content whose web process begins now.
    var launching: ContentCore?
    private var schemes: Set<String> = []
    /// Set once, before anything happens.
    var cookiesChanged: @MainActor () -> Void = {}

    init(data: URL, cache: URL, helper: URL) {
        (self.data, self.cache, self.helper) = (data, cache, helper)
        Gtk.run { self.begin() }
    }

    /// Whether the system lets bubblewrap do what WebKit asks of it. Ubuntu lets only programs it knows (LinuxApp/desktop/apparmor), and
    /// where it cannot, no page would come up at all.
    private static let canConfine: Bool = {
        let attempt = Process()
        guard let bubblewrap = tool("bwrap"), tool("xdg-dbus-proxy") != nil else { return false }
        attempt.executableURL = URL(fileURLWithPath: bubblewrap)
        attempt.arguments = ["--unshare-all", "--die-with-parent", "--ro-bind", "/", "/", "--proc", "/proc", "--dev", "/dev", "/usr/bin/true"]
        attempt.standardError = FileHandle.nullDevice
        guard (try? attempt.run()) != nil else { return false }
        attempt.waitUntilExit()
        return attempt.terminationStatus == 0
    }()

    /// One of the two programs that WebKit confines them with. An AppImage has them for systems that do not (LinuxApp/native/places.c).
    private static func tool(_ name: String) -> String? {
        ["/usr/bin/", ProcessInfo.processInfo.environment["APPDIR"].map { "\($0)/bin/" }].compactMap { $0.map { $0 + name } }.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    static let isFlatpak = FileManager.default.fileExists(atPath: "/.flatpak-info")

    private func begin() {
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        manager = indium_data_manager(data.path, cache.path)
        context = webkit_web_context_new_with_website_data_manager(manager)
        if Self.isFlatpak {
            // Flatpak itself confines them (`flatpak-spawn`), in a sandbox that has the app's files.
            webkit_web_context_set_sandbox_enabled(context, 1)
        } else if Self.canConfine {
            // The user's files are not there for the processes that pages run in; the library that we give them is.
            webkit_web_context_add_path_to_sandbox(context, helper.path, 1)
            webkit_web_context_set_sandbox_enabled(context, 1)
        }
        cookies = webkit_website_data_manager_get_cookie_manager(manager)
        webkit_cookie_manager_set_persistent_storage(cookies, data.appendingPathComponent("cookies.sqlite").path, WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE)
        let changed: @convention(c) (gpointer, gpointer) -> Void = { _, core in
            let core = Unmanaged<ProfileCore>.fromOpaque(core).takeUnretainedValue()
            Gtk.tell { core.cookiesChanged() }
        }
        Gtk.connect(cookies, "changed", self, unsafeBitCast(changed, to: Gtk.Handler.self))
        let launch: @convention(c) (gpointer, gpointer) -> Void = { _, core in Unmanaged<ProfileCore>.fromOpaque(core).takeUnretainedValue().launches() }
        Gtk.connect(context, "initialize-web-extensions", self, unsafeBitCast(launch, to: Gtk.Handler.self))
        let download: @convention(c) (gpointer, UnsafeMutablePointer<WebKitDownload>, gpointer) -> Void = { _, download, _ in PageCore.began(download) }
        Gtk.connect(context, "download-started", self, unsafeBitCast(download, to: Gtk.Handler.self))
    }

    private func launches() {
        webkit_web_context_set_web_extensions_directory(context, helper.path)
        webkit_web_context_set_web_extensions_initialization_user_data(context, launching?.introduction)
    }

    func end() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Gtk.run {
                for object in [UnsafeMutableRawPointer(self.cookies!), UnsafeMutableRawPointer(self.context!)] { indium_disconnect(object, Unmanaged.passUnretained(self).toOpaque()) }
                Gtk.unref(self.context)
                Gtk.unref(self.manager)
                done.resume()
            }
        }
    }

    /// Runs with the plug-in's cookies.
    private func answer<Value>(_ begin: @escaping (UnsafeMutablePointer<WebKitCookieManager>, @escaping (Value) -> Void) -> Void) async -> Value {
        nonisolated(unsafe) let begin = begin
        return await withCheckedContinuation { (done: CheckedContinuation<Value, Never>) in
            nonisolated(unsafe) let done = done
            Gtk.run { begin(self.cookies) { done.resume(returning: $0) } }
        }
    }

    /// WebKit's network process has done what was asked of it so far.
    func settle() async {
        await answer { (cookies, done: @escaping (Void) -> Void) in
            webkit_cookie_manager_get_accept_policy(cookies, nil, Gtk.answered, Gtk.later { result in
                _ = webkit_cookie_manager_get_accept_policy_finish(cookies, result, nil)
                done(())
            })
        }
    }

    func allow(_ leaf: Data, for host: String) {
        Gtk.run {
            guard let certificate = leaf.withUnsafeBytes({ indium_certificate($0.baseAddress, $0.count) }) else { return }
            webkit_web_context_allow_tls_certificate_for_host(self.context, certificate, host)
            Gtk.unref(certificate)
        }
    }

    /// Serves a scheme for the pages that have a server. Before the page is made.
    func serve(_ scheme: String) {
        guard schemes.insert(scheme).inserted else { return }
        webkit_web_context_register_uri_scheme(context, scheme, { request, _ in PageCore.serve(request!) }, nil, nil)
    }

    func go(_ route: WebRoute) {
        Gtk.run {
            // As in Apple's WebKit: this computer itself is never behind a proxy.
            func proxy(_ address: String) {
                "localhost".withCString { a in "127.0.0.0/8".withCString { b in "::1".withCString { c in
                    var direct: [UnsafePointer<CChar>?] = [a, b, c, nil]
                    let settings = webkit_network_proxy_settings_new(address, &direct)
                    webkit_website_data_manager_set_network_proxy_settings(self.manager, WEBKIT_NETWORK_PROXY_MODE_CUSTOM, settings)
                    webkit_network_proxy_settings_free(settings)
                } } }
            }
            switch route {
            case .direct: webkit_website_data_manager_set_network_proxy_settings(self.manager, WEBKIT_NETWORK_PROXY_MODE_DEFAULT, nil)
            case .proxy(let port, let user, let password):
                let words = [user, password].map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
                proxy("http://\(words[0]):\(words[1])@127.0.0.1:\(port)")
            // An address nothing listens on, and no way around it.
            case .none: proxy("http://127.0.0.1:9")
            }
        }
    }

    // MARK: Cookies

    func allCookies() async -> [HTTPCookie] {
        await answer { (cookies, done: @escaping ([HTTPCookie]) -> Void) in
            webkit_cookie_manager_get_all_cookies(cookies, nil, Gtk.answered, Gtk.later { result in
                let list = webkit_cookie_manager_get_all_cookies_finish(cookies, result, nil)
                var found: [HTTPCookie] = [], link = list
                while let here = link {
                    if let cookie = here.pointee.data { HTTPCookie(soup: OpaquePointer(cookie)).map { found.append($0) } }
                    link = here.pointee.next
                }
                g_list_free_full(list, { soup_cookie_free(OpaquePointer($0)) })
                done(found)
            })
        }
    }

    func set(_ cookie: HTTPCookie) async {
        await answer { (cookies, done: @escaping (Void) -> Void) in
            guard let soup = cookie.soup else { return done(()) }
            webkit_cookie_manager_add_cookie(cookies, soup, nil, Gtk.answered, Gtk.later { result in
                webkit_cookie_manager_add_cookie_finish(cookies, result, nil)
                done(())
            })
            soup_cookie_free(soup)
        }
    }

    func delete(_ cookie: HTTPCookie) async {
        await answer { (cookies, done: @escaping (Void) -> Void) in
            guard let soup = cookie.soup else { return done(()) }
            webkit_cookie_manager_delete_cookie(cookies, soup, nil, Gtk.answered, Gtk.later { result in
                webkit_cookie_manager_delete_cookie_finish(cookies, result, nil)
                done(())
            })
            soup_cookie_free(soup)
        }
    }

    func clear() async {
        await answer { (_, done: @escaping (Void) -> Void) in
            let manager = self.manager!
            webkit_website_data_manager_clear(manager, WEBKIT_WEBSITE_DATA_ALL, 0, nil, Gtk.answered, Gtk.later { result in
                webkit_website_data_manager_clear_finish(manager, result, nil)
                done(())
            })
        }
    }
}

extension HTTPCookie {
    convenience init?(soup cookie: OpaquePointer) {
        var parts: [HTTPCookiePropertyKey: Any] = [
            .name: Gtk.string(soup_cookie_get_name(cookie)), .value: Gtk.string(soup_cookie_get_value(cookie)),
            .domain: Gtk.string(soup_cookie_get_domain(cookie)), .path: Gtk.string(soup_cookie_get_path(cookie)),
        ]
        if let expires = soup_cookie_get_expires(cookie) { parts[.expires] = Date(timeIntervalSince1970: Double(g_date_time_to_unix(expires))) }
        if soup_cookie_get_secure(cookie) != 0 { parts[.secure] = "TRUE" }
        if soup_cookie_get_http_only(cookie) != 0 { parts[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        self.init(properties: parts)
    }

    /// The caller frees it.
    var soup: OpaquePointer? {
        guard let cookie = soup_cookie_new(name, value, domain, path, -1) else { return nil }
        if let expiresDate, let time = g_date_time_new_from_unix_utc(gint64(expiresDate.timeIntervalSince1970)) {
            soup_cookie_set_expires(cookie, time)
            g_date_time_unref(time)
        }
        soup_cookie_set_secure(cookie, isSecure ? 1 : 0)
        soup_cookie_set_http_only(cookie, isHTTPOnly ? 1 : 0)
        return cookie
    }
}

@MainActor
final class WebKitGTKProfile: WebProfile {
    let core: ProfileCore
    private var observers: [UUID: @MainActor () -> Void] = [:]

    init(_ core: ProfileCore) {
        self.core = core
        core.cookiesChanged = { [weak self] in self?.observers.values.forEach { $0() } }
    }

    var route = WebRoute.direct { didSet { if route != oldValue { core.go(route) } } }

    func cookies() async -> [HTTPCookie] { await core.allCookies() }
    func setCookie(_ cookie: HTTPCookie) async { await core.set(cookie) }
    func deleteCookie(_ cookie: HTTPCookie) async { await core.delete(cookie) }
    func observeCookies(_ changed: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        observers[id] = changed
        return id
    }
    func stopObserving(_ observer: UUID) { observers[observer] = nil }
    func clear() async { await core.clear() }
}

// MARK: Scripts

/// The scripts of a page and of the windows it opens, on GTK's thread. All these pages have one web process.
final class ContentCore: @unchecked Sendable {
    private(set) var manager: UnsafeMutablePointer<WebKitUserContentManager>!
    private var worlds: Set<String> = []
    private var listeners: [(world: String, name: String, answers: Bool)] = []
    /// Those whose web process runs.
    var pages: [PageCore] = []

    init() { Gtk.run { self.manager = webkit_user_content_manager_new() } }

    deinit {
        nonisolated(unsafe) let manager = manager
        Gtk.run { if let manager { Gtk.unref(manager) } }
    }

    /// For a web process that begins (IndiumWebProcess/process.c).
    var introduction: OpaquePointer? {
        Gtk.values(.list(worlds.map { .text($0) }, of: "s"), .list(listeners.map { .tuple([.text($0.world), .text($0.name), .flag($0.answers)]) }, of: "(ssb)"))
    }

    /// The process has to know a world before WebKit does.
    func know(_ world: WebWorld) {
        guard let name = world.name, worlds.insert(name).inserted else { return }
        pages.first?.tell("world", Gtk.values(.text(name)))
    }

    func listen(_ name: String, in world: WebWorld, answers: Bool) {
        know(world)
        listeners.append((world.name ?? "", name, answers))
        pages.first?.tell("listen", Gtk.values(.text(world.name ?? ""), .text(name), .flag(answers)))
    }

    func silence() {
        listeners = []
        pages.first?.tell("silence", nil)
    }

    func set(_ scripts: [WebScript]) {
        webkit_user_content_manager_remove_all_scripts(manager)
        scripts.forEach(add)
    }

    func add(_ script: WebScript) {
        know(script.world)
        let frames = script.mainFrameOnly ? WEBKIT_USER_CONTENT_INJECT_TOP_FRAME : WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES
        let time = script.atEnd ? WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END : WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START
        let made = script.world.name.map { webkit_user_script_new_for_world(script.source, frames, time, $0, nil, nil) } ?? webkit_user_script_new(script.source, frames, time, nil, nil)
        webkit_user_content_manager_add_script(manager, made)
        webkit_user_script_unref(made)
    }
}

@MainActor
final class WebKitGTKContent: WebContent {
    let core: ContentCore
    private struct Place: Hashable { var world: String, name: String }
    private enum Hearer {
        case listens(@MainActor (any BrowserPage, WebMessage) -> Void)
        case answers(@MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void)
    }
    private var hearers: [Place: Hearer] = [:]

    init(_ core: ContentCore) { self.core = core }

    func setScripts(_ scripts: [WebScript]) { Gtk.run { [core] in core.set(scripts) } }
    func addScript(_ script: WebScript) { Gtk.run { [core] in core.add(script) } }

    private func add(_ name: String, _ world: WebWorld, _ hearer: Hearer, answers: Bool) {
        let place = Place(world: world.name ?? "", name: name)
        guard hearers[place] == nil else { return }
        hearers[place] = hearer
        Gtk.run { [core] in core.listen(name, in: world, answers: answers) }
    }

    func listen(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage) -> Void) {
        add(name, world, .listens(hear), answers: false)
    }

    func answer(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void) {
        add(name, world, .answers(hear), answers: true)
    }

    func silence() {
        hearers = [:]
        Gtk.run { [core] in core.silence() }
    }

    /// Something a script posted. `reply`: a value's JSON, or why there is none.
    func heard(_ name: String, in world: String, _ body: String, from page: any BrowserPage, _ frame: PageFrame, reply: @escaping @MainActor (String?, String) -> Void) {
        let message = WebMessage(body: ((try? JSHostValue.parse(body)) ?? .null).body, frame: frame)
        switch hearers[Place(world: world, name: name)] {
        case .listens(let hear)?: hear(page, message)
        case .answers(let hear)?:
            hear(page, message) { value, error in
                if let error { return reply(nil, error) }
                if let value = JSHostValue(any: value) { reply(value.jsonString, "") } else { reply(nil, "the answer is no JSON") }
            }
        case nil: reply(nil, "nobody listens")
        }
    }
}

extension JSHostValue {
    /// As a message's body has it (`WebMessage.body`).
    fileprivate var body: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.body)
        case .object(let values): values.mapValues(\.body)
        }
    }
}
