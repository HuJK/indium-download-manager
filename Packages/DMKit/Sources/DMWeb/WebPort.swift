import DMCore
import DMRuntime
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The web port: what the app asks of a browser engine. Every platform has one implementation (DMApple's is WebKit); the
// browser, the userscripts, recording and the pages of plug-ins' programs are written against this and are the same
// everywhere.
//
// It means what WebKit means: on Apple's systems a call is only passed on. An engine that lacks something gets it added (a
// fork); the port is not bent to it. Only values cross it. What is the engine's own (a frame) is a `PageFrame.Handle`, which
// nobody but the engine looks into.

// MARK: Scripts

/// Whose JavaScript a script shares: the page's, or that of a world of its own, which sees the same document and none of the
/// page's variables.
public struct WebWorld: Hashable, Sendable {
    /// Nil: the page's.
    public let name: String?
    private init(_ name: String?) { self.name = name }

    public static let page = WebWorld(nil)
    public static func named(_ name: String) -> WebWorld { WebWorld(name) }

    /// The world a plug-in's scripts run in: their own (the default), or the page's (`web.script: "page"`). Every plug-in has
    /// its own, so that two of them cannot reach each other.
    public static func plugin(_ id: String, _ web: WebPermissions?) -> WebWorld { web?.script == "page" ? .page : .named("indium:" + id) }
}

/// A script for every document that is loaded from now on.
public struct WebScript: Equatable, Sendable {
    public var source: String
    /// When the document is there, not before its own scripts.
    public var atEnd: Bool
    public var mainFrameOnly: Bool
    public var world: WebWorld

    public init(_ source: String, atEnd: Bool = false, mainFrameOnly: Bool = false, in world: WebWorld) {
        (self.source, self.atEnd, self.mainFrameOnly, self.world) = (source, atEnd, mainFrameOnly, world)
    }
}

/// A frame as it was when something came from it: to run a script in the same one.
public struct PageFrame: @unchecked Sendable {
    /// The engine's own name for it.
    public typealias Handle = AnyObject
    public let isMain: Bool
    /// What it loaded.
    public let url: URL?
    /// Of its origin: that of the page around it where it has no address of its own (`about:blank`).
    public let host: String
    public let handle: Handle?

    public init(isMain: Bool, url: URL?, host: String, handle: Handle? = nil) { (self.isMain, self.url, self.host, self.handle) = (isMain, url, host, handle) }
}

/// What a script sent with `window.webkit.messageHandlers.<name>.postMessage(body)`: the engine provides that object in the
/// listener's world.
public struct WebMessage {
    /// As JSON has it: `String`, `Double`, `Bool`, `[Any]`, `[String: Any]`, `NSNull`.
    public let body: Any
    public let frame: PageFrame

    public init(body: Any, frame: PageFrame) { (self.body, self.frame) = (body, frame) }
}

/// The scripts of a page and who listens to them. The windows a page opens share it.
@MainActor
public protocol WebContent: AnyObject {
    /// Instead of those there are, from the next document on.
    func setScripts(_ scripts: [WebScript])
    func addScript(_ script: WebScript)
    /// Hears what scripts of that world post under the name. Only the first one for a name and a world counts: a page that is
    /// open would lose its channel to the next.
    func listen(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage) -> Void)
    /// The same for `postMessage` that waits for an answer: a value as in `WebMessage.body`, or why there is none.
    func answer(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void)
    /// Nobody listens any more.
    func silence()
}

// MARK: Navigation

/// A page wants to go somewhere, or to load a frame or open a window.
public struct WebNavigation: Sendable {
    public enum Target: Sendable { case main, frame, window }
    public var request: URLRequest
    public var target: Target
    /// The user followed a link.
    public var isLink: Bool
    /// `<a download>`, or the engine knows that it is a file.
    public var isDownload: Bool
    /// A click that asks for a tab behind this one, or with Shift for one in front.
    public var opensTab: Bool, opensInFront: Bool
    /// `window`, or the page as a whole.
    public var isWhole: Bool { target != .frame }

    public init(request: URLRequest, target: Target, isLink: Bool = false, isDownload: Bool = false, opensTab: Bool = false, opensInFront: Bool = false) {
        (self.request, self.target, self.isLink, self.isDownload, self.opensTab, self.opensInFront) = (request, target, isLink, isDownload, opensTab, opensInFront)
    }
}

public enum WebNavigationAnswer: Sendable {
    /// Another app may open it instead, where the system does that.
    case allow
    /// In this page and nowhere else.
    case allowHere
    case cancel
    /// It is saved, not shown.
    case download
}

/// A response the engine has the head of.
public struct WebResponse: Sendable {
    public var url: URL?
    /// 200 for what has none (`data:`, `blob:`).
    public var status: Int
    /// Names in small letters.
    public var headers: [String: String]
    public var type: String?
    public var name: String?
    public var size: Int64?
    /// The engine shows this kind.
    public var canShow: Bool

    public init(url: URL?, status: Int = 200, headers: [String: String] = [:], type: String? = nil, name: String? = nil, size: Int64? = nil, canShow: Bool) {
        (self.url, self.status, self.headers, self.type, self.name, self.size, self.canShow) = (url, status, headers, type, name, size, canShow)
    }
}

public enum WebResponseAnswer: Sendable { case allow, cancel, download }

/// Why a page did not load.
public struct WebFailure: Sendable {
    public var url: URL?
    public var message: String
    /// Nil: an engine's own reason.
    public var code: URLError.Code?
    /// It never got a page at all. The one before stays.
    public var isProvisional: Bool
    /// The navigation became a download, or was refused: nothing failed.
    public var isDownload: Bool
    /// The server's certificate (DER), when that was the reason.
    public var certificate: Data?

    public init(url: URL?, message: String, code: URLError.Code? = nil, isProvisional: Bool = false, isDownload: Bool = false, certificate: Data? = nil) {
        (self.url, self.message, self.code, self.isProvisional, self.isDownload, self.certificate) = (url, message, code, isProvisional, isDownload, certificate)
    }
}

/// A server's certificate the engine asks about, before it judges by itself.
public struct WebCertificate: Sendable {
    public var host: String, port: Int
    /// The server's own (DER).
    public var leaf: Data

    public init(host: String, port: Int, leaf: Data) { (self.host, self.port, self.leaf) = (host, port, leaf) }
}

/// What the engine saves by itself: something only the page can make (`blob:`, a form's answer).
@MainActor
public protocol PageDownload: AnyObject {
    var url: URL? { get }
    func cancel()
    /// - Parameters:
    ///   - place: where to, once the engine knows what it is; nil: not at all.
    ///   - progress: bytes so far, and how many there will be when that is known.
    ///   - done: nil: all of it is there.
    func save(to place: @escaping @MainActor (WebResponse) async -> URL?, progress: @escaping @MainActor (Int64, Int64?) -> Void,
              done: @escaping @MainActor (Error?) -> Void)
}

// MARK: Pages

public enum PageChange: Sendable { case url, title, loading, progress, history, security }

/// What a page tells and asks. All of it may be left out.
@MainActor
public protocol BrowserPageDelegate: AnyObject {
    func page(_ page: any BrowserPage, changed: PageChange)
    func page(_ page: any BrowserPage, decide navigation: WebNavigation) async -> WebNavigationAnswer
    func page(_ page: any BrowserPage, decide response: WebResponse) async -> WebResponseAnswer
    func page(_ page: any BrowserPage, began download: any PageDownload)
    /// Whether a certificate is good although the system may think otherwise; nil: the system judges.
    func page(_ page: any BrowserPage, trusts certificate: WebCertificate) -> Bool?
    func pageStarted(_ page: any BrowserPage)
    /// Another document: the scripts of the last one are gone.
    func pageCommitted(_ page: any BrowserPage)
    func pageFinished(_ page: any BrowserPage)
    func page(_ page: any BrowserPage, failed: WebFailure)
    /// The engine's process for the page ended (out of memory, mostly).
    func pageDied(_ page: any BrowserPage)
    /// `window.open`, `target=_blank`. `make` gives the new window's page, which keeps `window.opener`; nil: there is none.
    func page(_ page: any BrowserPage, opens navigation: WebNavigation, make: @MainActor () -> any BrowserPage) -> (any BrowserPage)?
    /// `window.close()`.
    func pageClosed(_ page: any BrowserPage)
    /// `alert`, and `confirm` with a choice.
    func page(_ page: any BrowserPage, says message: String, asks: Bool, in frame: PageFrame) async -> Bool
    /// The app's entries in the menu of a link; none: the engine's own menu.
    func page(_ page: any BrowserPage, menuFor link: URL) -> [WebMenuItem]
    /// Whether a page may ask the user for files (`<input type=file>`).
    func pageMayPickFiles(_ page: any BrowserPage) -> Bool
}

extension BrowserPageDelegate {
    public func page(_ page: any BrowserPage, changed: PageChange) {}
    public func page(_ page: any BrowserPage, decide navigation: WebNavigation) async -> WebNavigationAnswer { .allowHere }
    public func page(_ page: any BrowserPage, decide response: WebResponse) async -> WebResponseAnswer { response.canShow ? .allow : .cancel }
    public func page(_ page: any BrowserPage, began download: any PageDownload) { download.cancel() }
    public func page(_ page: any BrowserPage, trusts certificate: WebCertificate) -> Bool? { nil }
    public func pageStarted(_ page: any BrowserPage) {}
    public func pageCommitted(_ page: any BrowserPage) {}
    public func pageFinished(_ page: any BrowserPage) {}
    public func page(_ page: any BrowserPage, failed: WebFailure) {}
    public func pageDied(_ page: any BrowserPage) {}
    public func page(_ page: any BrowserPage, opens navigation: WebNavigation, make: @MainActor () -> any BrowserPage) -> (any BrowserPage)? { nil }
    public func pageClosed(_ page: any BrowserPage) {}
    public func page(_ page: any BrowserPage, says message: String, asks: Bool, in frame: PageFrame) async -> Bool { false }
    public func page(_ page: any BrowserPage, menuFor link: URL) -> [WebMenuItem] { [] }
    public func pageMayPickFiles(_ page: any BrowserPage) -> Bool { true }
}

/// An entry of the menu a link has.
public struct WebMenuItem {
    public let title: String
    /// The name of an SF symbol; other platforms have their own picture for it.
    public let symbol: String
    public let run: @MainActor () -> Void

    public init(title: String, symbol: String, run: @escaping @MainActor () -> Void) { (self.title, self.symbol, self.run) = (title, symbol, run) }
}

/// One web page: what a tab, a hidden page of a program, or a window shows.
@MainActor
public protocol BrowserPage: AnyObject {
    var delegate: (any BrowserPageDelegate)? { get set }
    var content: any WebContent { get }
    var profile: any WebProfile { get }

    /// Where the page is going, or is.
    var url: URL? { get }
    /// The document on screen. While another one loads `url` is that one's already.
    var documentURL: URL? { get }
    var title: String { get }
    var isLoading: Bool { get }
    /// 0...1.
    var progress: Double { get }
    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    /// All of it came over HTTPS.
    var isSecure: Bool { get }

    func load(_ request: URLRequest)
    func perform(_ action: ProgramPageAction)
    /// Runs the body of an async function, which sees `arguments` as variables, and returns what it came to.
    /// - Parameter frame: nil: the page's main one.
    func call(_ body: String, _ arguments: [String: JSHostValue], in world: WebWorld, frame: PageFrame?) async throws -> JSHostValue
    /// Runs a script and does not wait for it.
    func run(_ script: String, in world: WebWorld, frame: PageFrame?)

    /// Something on it plays now.
    func isPlaying() async -> Bool
    func pausePlayback()
    /// Runs on at full speed while nobody sees it.
    func runsUnseen()
    /// Whether a swipe goes back (where there is such a thing).
    func swipesBack(_ on: Bool)
    /// Takes it from the screen; it goes on out of sight.
    /// - Parameter size: what it lays itself out for; nil: as it is, or as the screen is.
    func hide(size: CGSize?)
    /// Its end: it stops, and nobody hears of it any more.
    func close()
}

extension BrowserPage {
    public func load(_ url: URL) { load(URLRequest(url: url)) }

    /// The same for a plug-in's code: it sees `arg`.
    public func evaluate(_ body: String, arg: JSHostValue, in world: WebWorld) async throws -> JSHostValue {
        try await call(body, ["arg": arg], in: world, frame: nil)
    }

    public func userAgent() async -> String? { try? await call("return navigator.userAgent", [:], in: .page, frame: nil).stringValue }
}

// MARK: Data

/// How pages reach the network.
public enum WebRoute: Equatable, Sendable {
    case direct
    /// Through a proxy on this device, and never around it.
    case proxy(port: UInt16, user: String, password: String)
    /// Not at all for now: what is asked waits, or fails.
    case none
}

/// The cookies, storage and cache of a plug-in's pages, kept on disk. All its pages share one.
@MainActor
public protocol WebProfile: AnyObject {
    var route: WebRoute { get set }
    func cookies() async -> [HTTPCookie]
    func setCookie(_ cookie: HTTPCookie) async
    func deleteCookie(_ cookie: HTTPCookie) async
    /// Told of every change until `stopObserving`.
    func observeCookies(_ changed: @escaping @MainActor () -> Void) -> UUID
    func stopObserving(_ observer: UUID)
    /// Everything a site left.
    func clear() async
}

// MARK: The engine

/// How a page is made.
public struct BrowserPageOptions {
    /// Added to the engine's own User-Agent.
    public var agentSuffix: String?
    /// Instead of the whole User-Agent.
    public var agent: String?
    public var size = CGSize(width: 0, height: 0)
    /// No sound or film begins by itself.
    public var needsTapToPlay = false
    /// A developer may look into it.
    public var isInspectable = false
    /// Serves the plug-in's own pages (`ext://<host>/...`; an https address of the app's where the engine has no such scheme).
    public var server: (any PageServer)?

    public init(agentSuffix: String? = nil, agent: String? = nil, size: CGSize = CGSize(width: 0, height: 0), needsTapToPlay: Bool = false, isInspectable: Bool = false, server: (any PageServer)? = nil) {
        (self.agentSuffix, self.agent, self.size, self.needsTapToPlay, self.isInspectable, self.server) = (agentSuffix, agent, size, needsTapToPlay, isInspectable, server)
    }
}

/// Answers a page's requests for the plug-in's own address.
@MainActor
public protocol PageServer: AnyObject {
    static var scheme: String { get }
    func respond(to request: PluginHTTPRequest) async -> PluginHTTPResponse
}

@MainActor
public protocol WebEngine: AnyObject {
    /// The same object for the same id.
    func profile(_ id: UUID) -> any WebProfile
    /// Deletes one with all that is in it. No page may have it open.
    func removeProfile(_ id: UUID) async
    func makePage(_ profile: any WebProfile, _ options: BrowserPageOptions) -> any BrowserPage
}
