import DMCore
import Foundation

// Web pages for a plugin's own program (design section 0, the three gaps): pages it opens itself, which nobody
// sees, and a page of the plugin's browser that the user moved into a task. The platform makes them; what a
// program may do with one is the same everywhere, whatever it is written in (`ProgramSeat`).

/// One page of a program's. Whole-page navigations go only where `permissions.web.navigate` and the
/// firewall let them, whoever starts them.
@MainActor
public protocol ProgramPage: AnyObject, Sendable {
    var id: String { get }
    var url: URL? { get }
    var title: String { get }
    var isLoading: Bool { get }
    /// It came from the plugin's browser and cannot be opened again: it lives until its task ends.
    var isGiven: Bool { get }
    /// A subtask has it: the program goes on working with it, but may not close it.
    var isMoved: Bool { get }
    var onEvent: ((ProgramPageEvent) -> Void)? { get set }
    /// Loads an address and waits for it.
    func navigate(_ url: URL, timeout: TimeInterval, until: PluginWebPageWaitUntil) async throws
    func perform(_ action: ProgramPageAction)
    /// Runs a function's body, which sees `arg`, in the plugin's script world.
    func evaluate(_ body: String, arg: JSHostValue) async throws -> JSHostValue
    /// A script for every later document.
    func addScript(_ source: String, atEnd: Bool) throws
    /// Whether players that want a media source are offered (`mediaSource`), from the next document on.
    func record(_ on: Bool) throws
    /// Takes the page away; `closed` is told.
    func end()
}

public enum ProgramPageAction: String, Sendable { case back, forward, reload, stop }

public enum ProgramPageEvent {
    /// `committed`, `finished` or `failed`.
    case navigation(String, error: String?)
    /// `host.post(data)` from one of the plugin's scripts.
    case message(JSHostValue, url: URL?, mainFrame: Bool)
    /// The page has something to save (`download`), or a player waits for a media source (`mediaSource`).
    /// Whoever hears of it either hands it to a subtask, or lets go of its handle.
    case found(kind: String, PluginRequestRef, details: [String: JSHostValue])
    /// `program`, `page` (its web process died), `user` or `task`.
    case closed(by: String)
}

/// What a program wants opened.
public struct ProgramPageOrder: Sendable {
    public var plugin: InstalledPlugin
    public var web: WebPermissions
    /// The rules of the task it is for, besides the plugin's.
    public var rules: [FirewallRules]
    public var userAgent: String?
    /// The user will see it (`indium.prompt.web`).
    public var isShown: Bool

    public init(plugin: InstalledPlugin, web: WebPermissions, rules: [FirewallRules], userAgent: String? = nil, isShown: Bool = false) {
        self.plugin = plugin
        self.web = web
        self.rules = rules
        self.userAgent = userAgent
        self.isShown = isShown
    }
}

/// A page of the plugin's browser, as the parameter of a request for a task of the same plugin.
@MainActor
public protocol WebPageHandle: TaskHandle {
    /// The task has it now: `release` and `discard` do nothing any more. Nil: the page is gone.
    /// - Parameter rules: the task's, which its whole pages are held to from now on.
    func take(_ rules: [FirewallRules]) -> (any ProgramPage)?
}

extension WebPageHandle {
    /// It stays where it is until the task begins.
    public var canWait: Bool { true }
}

/// What is left of a page a task was given: where it was, and why it is no more. Its program gets this in the place of the page.
@MainActor
struct LostPage {
    let id = "w_" + UUID().uuidString.prefix(8).lowercased()
    let url: URL?, title: String, why: String

    init(_ handle: any TaskHandle) {
        (url, title, why) = (handle.request.url, handle.names?.title ?? "", handle.gone ?? L("The page was closed"))
    }

    init(_ page: any ProgramPage) { (url, title, why) = (page.url, page.title, L("The page was closed")) }

    var value: JSHostValue {
        HandleKind.page.handle(id, ["url": url.map { .string($0.absoluteString) } ?? .null, "title": .string(title), "loading": .bool(false), "given": .bool(true),
                                    "moved": .bool(false), "gone": .string(why)])
    }
}
