import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The web port: real browser pages driven by plugins (Gopeed's `gopeed.runtime.webview`).
// DMRuntime only defines it; each platform implements it (WKWebView in DMApple).

/// Options for one page, from Gopeed's `gopeed.runtime.webview.open(options)`.
public struct PluginWebPageOptions: Sendable, Equatable {
    /// Not shown to the user. Gopeed's default is a visible page.
    public var headless: Bool
    /// Lets Safari's Web Inspector attach.
    public var debug: Bool
    public var title: String
    public var width: Int
    public var height: Int
    public var userAgent: String?

    public init(headless: Bool = false, debug: Bool = false, title: String = "", width: Int = 0, height: Int = 0,
                userAgent: String? = nil) {
        self.headless = headless
        self.debug = debug
        self.title = title
        self.width = width
        self.height = height
        self.userAgent = userAgent
    }
}

/// What `goto` waits for: the main document's load event, or its DOMContentLoaded.
public enum PluginWebPageWaitUntil: String, Sendable {
    case load
    case domcontentloaded
}

/// A page event for Gopeed's `page.on(event, handler)`: url-changed, load, load-error, closed.
public struct PluginWebPageEvent: Sendable, Equatable {
    public var name: String
    public var data: JSHostValue

    public init(name: String, data: JSHostValue) {
        self.name = name
        self.data = data
    }
}

/// Opens pages for plugins. All pages of one profile share a persistent website data store
/// (cookies, localStorage, IndexedDB), which the app deletes when the plugin is uninstalled.
@MainActor
public protocol PluginWebPageProvider: AnyObject, Sendable {
    func openPage(profile: UUID, network: NetworkPolicy, options: PluginWebPageOptions) -> any PluginWebPageHandle
}

/// One page driven by a plugin. Main actor only. Navigation is limited to http(s) URLs the
/// plugin's network policy allows, plus about:.
@MainActor
public protocol PluginWebPageHandle: AnyObject, Sendable {
    var id: String { get }
    /// The page's current URL; nil before anything was loaded.
    var currentURL: URL? { get }
    /// Runs in the page's own world at the start of every later document (not the current one).
    func addInitScript(_ script: String) throws
    /// Loads a URL and waits for the main document's load (or DOMContentLoaded).
    func goto(_ url: URL, timeout: TimeInterval, waitUntil: PluginWebPageWaitUntil) async throws
    /// Evaluates an expression in the page (a function is called with `argumentsJSON`'s array) and
    /// returns the awaited result as JSON, like Gopeed: `(0, eval)(expression)`.
    func execute(_ expression: String, argumentsJSON: String) async throws -> String
    func cookies() async -> [HTTPCookie]
    func setCookie(_ cookie: HTTPCookie) async
    /// Deletes cookies with this name, narrowed by domain and path when given.
    func deleteCookies(name: String, domain: String?, path: String?) async
    func clearCookies() async
    /// From now on events are kept for `nextEvent()`. Of earlier ones only that the page was closed is told.
    func startListening()
    /// The next event, or nil once the page is closed and its `closed` event was delivered.
    func nextEvent() async -> PluginWebPageEvent?
    /// Called once, when the page closes, whoever closes it.
    func whenClosed(_ work: @escaping @MainActor () -> Void)
    /// Closes the page; `byUser` when the user dismissed a visible page.
    func close(byUser: Bool)
}
