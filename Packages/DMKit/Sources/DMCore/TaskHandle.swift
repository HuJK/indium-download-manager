import Foundation

// A parameter of a create-task request that cannot be written down (architecture, the plugin's areas): the
// page's media source, a response still arriving. The interface side makes the request with it; a plugin
// only ever sees a code for it. It lives in memory only. An engine that only
// takes one (`EngineDeclaration.madeByHand`) cannot be created by hand.
//
// There is one of it: control is moved, never copied (user decision 2026-12-23). It moves when the task is
// made, from the interface to the engine (which takes it within `start`); from then on the interface has no
// hold of it. While the new-task window asks, nothing has moved: the interface may still do as it likes with
// it, and spoil it (`gone`).

/// Which thing of the app's a handle is.
public struct TaskHandleKind: RawRepresentable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// A page that wants to play through a media source, waiting for the answer.
    public static let mediaSource = TaskHandleKind(rawValue: "mediaSource")
    /// A server's answer that is arriving already. The HTTP engine goes on with it; the others ask again.
    public static let response = TaskHandleKind(rawValue: "response")
    /// A file only the page can make (`blob:`, a form's answer), which WebKit is about to download.
    public static let pageDownload = TaskHandleKind(rawValue: "pageDownload")
    /// A page of a plugin's browser that moves into a task of the same plugin.
    public static let webview = TaskHandleKind(rawValue: "webview")
    /// A file the user picked (`PickedFile`).
    public static let file = TaskHandleKind(rawValue: "file")
    /// A file a plugin's program makes when it is asked to (`ContentHandle`).
    public static let content = TaskHandleKind(rawValue: "content")
}

/// What a request calls its task and file.
public struct TaskNames: Hashable, Sendable {
    public var title: String?
    public var file: String?

    public init(title: String? = nil, file: String? = nil) {
        self.title = title
        self.file = file
    }
}

@MainActor
public protocol TaskHandle: AnyObject, Sendable {
    var kind: TaskHandleKind { get }
    /// The engine that takes it.
    var engine: EngineRef { get }
    /// What it is, for the user to read in the new-task window: what the page or the download is, never a code.
    /// Lines of text; asked again while the window is open, as things go on.
    func stringify() -> String
    /// What the task keeps of it: where it came from, and how to ask again when it breaks off.
    var request: TaskRequest { get }
    /// Why it can no longer be used (its tab was closed); nil while it can.
    var gone: String? { get }
    /// For the new-task window: what accepting and cancelling do; nil: nothing special.
    var note: String? { get }
    /// Better names than the request's, learned since (a page's title came late); nil: none.
    var names: TaskNames? { get }
    /// Whether its task may wait in the queue. What a page has begun already may not: it is half here, or the page stands still until
    /// somebody takes it.
    var canWait: Bool { get }
    /// More fields for the new-task window; their values are the task's options.
    @MainActor var fields: [PluginField] { get }
    /// Nobody took it: the thing goes on as if it had never been offered. Once an engine took it (which
    /// it does within `start`), this and `discard` do nothing.
    func release()
    /// There is a task, but its engine does without (another one was picked, which asks the server again).
    func discard()
}

extension TaskHandle {
    @MainActor public var fields: [PluginField] { [] }
    public var canWait: Bool { false }
}

/// What a task keeps of a handle.
public struct GivenHandle: Codable, Hashable, Sendable {
    public var kind: String
    public var url: URL
    public var title: String?

    @MainActor init(_ handle: any TaskHandle) {
        // (What a handle says of itself begins with its name.)
        (kind, url, title) = (handle.kind.rawValue, handle.request.url, handle.names?.title ?? handle.stringify().split(separator: "\n").first.map(String.init))
    }
}

/// A handle that is no more, in the place of the one there was: the app was ended meanwhile, or its page was closed while the task waited.
/// It is of the same kind and says why (`gone`); whoever works with it finds out as with one that is lost later on.
@MainActor
public final class LostHandle: TaskHandle {
    public let kind: TaskHandleKind, engine: EngineRef, request: TaskRequest, gone: String?, names: TaskNames?

    init(_ given: GivenHandle, _ engine: EngineRef, _ why: String? = nil) {
        kind = TaskHandleKind(rawValue: given.kind)
        self.engine = engine
        request = TaskRequest(url: given.url)
        names = given.title.map { TaskNames(title: $0) }
        gone = why ?? L("The app was closed meanwhile")
    }

    public func stringify() -> String { [names?.title, request.url.absoluteString].compactMap { $0 }.joined(separator: "\n") }
    public func release() {}
}

/// Behind it is a program that is still running (a Gopeed extension's `blob:` address): nothing of it is written
/// down, and it is gone when the app was ended.
public protocol ContentHandle: TaskHandle {
    /// The task has it now: `release` and `discard` do nothing any more.
    func take()
    /// Runs the program, again from the start each time. Cancelling the calling task stops it. The caller owns
    /// the file. Progress: bytes so far, and of how many.
    func produce(_ progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> ProducedContent
    /// The task has the file, or is gone: the program may end.
    func end()
}

extension ContentHandle {
    /// Its program makes the file when it is asked to.
    public var canWait: Bool { true }
}

public struct ProducedContent: Sendable {
    public var file: URL
    public var contentType: String?
    public init(file: URL, contentType: String?) {
        self.file = file
        self.contentType = contentType
    }
}

extension TaskHandle {
    public var note: String? { nil }
    public var names: TaskNames? { nil }
    public func discard() { release() }
}
