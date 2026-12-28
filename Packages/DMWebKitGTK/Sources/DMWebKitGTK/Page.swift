import CWebKitGTK
import CWebKitSupport
import DMCore
import DMRuntime
import DMWeb
import Foundation
import FoundationNetworking

/// A web view as a page of the port. What it says of itself is what GTK's thread said last.
@MainActor
public final class WebKitGTKPage: BrowserPage {
    public weak var delegate: (any BrowserPageDelegate)?
    public var content: any WebContent { shared }
    public let profile: any WebProfile
    let shared: WebKitGTKContent
    private let core: PageCore

    public private(set) var url: URL?
    public private(set) var documentURL: URL?
    public private(set) var title = ""
    public private(set) var isLoading = false
    public private(set) var progress = 0.0
    public private(set) var canGoBack = false, canGoForward = false
    public private(set) var isSecure = false

    init(_ core: PageCore, _ content: WebKitGTKContent, _ profile: any WebProfile) {
        (self.core, shared, self.profile) = (core, content, profile)
        core.page = self
    }

    deinit {
        let core = core
        Gtk.run { core.end() }
    }

    func begin(_ options: BrowserPageOptions) {
        nonisolated(unsafe) let options = options
        let scheme = options.server.map { type(of: $0).scheme }
        Gtk.run { [core] in core.begin(options, scheme: scheme) }
    }

    // MARK: What GTK's thread says

    private func tell<Value: Equatable>(_ path: ReferenceWritableKeyPath<WebKitGTKPage, Value>, _ value: Value, _ change: PageChange) {
        guard self[keyPath: path] != value else { return }
        self[keyPath: path] = value
        delegate?.page(self, changed: change)
    }

    func set(_ url: URL?, isDocument: Bool) {
        if isDocument { documentURL = url }
        tell(\.url, url, .url)
    }
    func set(title: String) { tell(\.title, title, .title) }
    func set(isLoading: Bool) { tell(\.isLoading, isLoading, .loading) }
    func set(progress: Double) { tell(\.progress, progress, .progress) }
    func set(isSecure: Bool) { tell(\.isSecure, isSecure, .security) }
    func set(canGoBack: Bool, canGoForward: Bool) {
        tell(\.canGoBack, canGoBack, .history)
        tell(\.canGoForward, canGoForward, .history)
    }

    // MARK: What the app asks

    public func load(_ request: URLRequest) {
        tell(\.url, request.url, .url)
        Gtk.run { [core] in core.load(request) }
    }

    public func perform(_ action: ProgramPageAction) { Gtk.run { [core] in core.perform(action) } }

    public func call(_ body: String, _ arguments: [String: JSHostValue], in world: WebWorld, frame: PageFrame?) async throws -> JSHostValue {
        let arguments = arguments.sorted { $0.key < $1.key }, frame = (frame?.handle as? PageCore.FrameHandle)?.id
        let answer: (value: String?, error: String) = await withCheckedContinuation { (done: CheckedContinuation<(value: String?, error: String), Never>) in
            Gtk.run { [core] in
                core.call(body, names: arguments.map(\.key), values: JSHostValue.array(arguments.map(\.value)).jsonString, in: world, frame: frame) { done.resume(returning: ($0, $1)) }
            }
        }
        guard let value = answer.value else { throw JSHostError("Error", answer.error) }
        return try JSHostValue.parse(value)
    }

    public func run(_ script: String, in world: WebWorld, frame: PageFrame?) {
        let frame = (frame?.handle as? PageCore.FrameHandle)?.id
        Gtk.run { [core] in core.run(script, in: world, frame: frame) }
    }

    public func isPlaying() async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            Gtk.run { [core] in core.ask("playing", nil) { _, values in done.resume(returning: Gtk.Parts(variant: values).flag(0)) } }
        }
    }

    public func pausePlayback() { Gtk.run { [core] in core.tell("pause", nil) } }
    public func runsUnseen() { Gtk.run { [core] in core.runsUnseen() } }
    public func swipesBack(_ on: Bool) { Gtk.run { [core] in core.swipesBack(on) } }
    public func hide(size: CGSize?) { Gtk.run { [core] in core.hide(size) } }

    /// What `view(of:)` finds it by.
    public var id: String { core.id }

    /// A `GtkWidget` that shows a page, for a window; the same one until `leave`. This and what follows is for GTK's thread.
    public nonisolated static func view(of id: String) -> UnsafeMutableRawPointer? { PageCore.show(id) }
    /// Something lies over it: over all of it, or in places (x, y, width, height, radius).
    public nonisolated static func cover(_ id: String, whole: Bool, holes: UnsafeBufferPointer<Float>) { PageCore.cover(id, whole: whole, holes: holes) }
    /// Whether keys are for it, or for what else is in the window.
    public nonisolated static func keys(_ id: String, _ on: Bool) { PageCore.keys(id, on) }
    /// The user pressed on it, which gives it the keys that were for something else.
    @MainActor public static var takesKeys: ((String) -> Void)?
    /// What it shows now, as a picture's file; the caller frees it.
    public nonisolated static func still(of id: String, _ size: inout Int) -> UnsafeMutableRawPointer? { PageCore.still(id, &size) }
    /// Its place in the window is gone.
    public nonisolated static func leave(_ id: String) { PageCore.leave(id) }

    func killForTests() { Gtk.run { [core] in webkit_web_view_terminate_web_process(core.view) } }

    public func close() {
        delegate = nil
        Gtk.run { [core] in core.end() }
    }
}

// MARK: Downloads

/// What WebKit saves itself, on GTK's thread.
final class DownloadCore: @unchecked Sendable {
    let download: UnsafeMutablePointer<WebKitDownload>
    let url: URL?
    /// Only on the main actor.
    nonisolated(unsafe) weak var owner: WebKitGTKDownload?
    /// WebKit keeps no more than the download: this keeps itself until the end.
    private var itself: DownloadCore?
    private var total: Int64?

    init(_ download: UnsafeMutablePointer<WebKitDownload>) {
        self.download = download
        url = URL(string: Gtk.string(webkit_uri_request_get_uri(webkit_download_get_request(download))))
        itself = self
        g_object_ref(download)
        let decides: @convention(c) (gpointer, UnsafePointer<CChar>?, gpointer) -> gboolean = { _, name, data in
            Unmanaged<DownloadCore>.fromOpaque(data).takeUnretainedValue().begins(Gtk.string(name))
            return 1
        }
        let receives: @convention(c) (gpointer, guint64, gpointer) -> Void = { _, _, data in Unmanaged<DownloadCore>.fromOpaque(data).takeUnretainedValue().goesOn() }
        let fails: @convention(c) (gpointer, UnsafeMutablePointer<GError>, gpointer) -> Void = { _, error, data in
            Unmanaged<DownloadCore>.fromOpaque(data).takeUnretainedValue().ends(JSHostError("Error", Gtk.string(error.pointee.message)))
        }
        let finishes: @convention(c) (gpointer, gpointer) -> Void = { _, data in Unmanaged<DownloadCore>.fromOpaque(data).takeUnretainedValue().ends(nil) }
        Gtk.connect(download, "decide-destination", self, unsafeBitCast(decides, to: Gtk.Handler.self))
        Gtk.connect(download, "received-data", self, unsafeBitCast(receives, to: Gtk.Handler.self))
        Gtk.connect(download, "failed", self, unsafeBitCast(fails, to: Gtk.Handler.self))
        Gtk.connect(download, "finished", self, unsafeBitCast(finishes, to: Gtk.Handler.self))
    }

    deinit {
        nonisolated(unsafe) let download = download
        Gtk.run { Gtk.unref(download) }
    }

    private func begins(_ name: String) {
        let response = PageCore.response(webkit_download_get_response(download), name: name, canShow: false)
        total = response.size
        Gtk.tell { self.owner?.begins(response) }
    }

    private func goesOn() {
        let bytes = Int64(webkit_download_get_received_data_length(download)), total = total
        Gtk.tell { self.owner?.goesOn(bytes, total) }
    }

    /// Once: after it failed the engine says that it is finished, too.
    private func ends(_ error: Error?) {
        guard itself != nil else { return }
        indium_disconnect(download, Unmanaged.passUnretained(self).toOpaque())
        Gtk.tell { self.owner?.ends(error) }
        itself = nil
    }

    func save(to file: URL?) {
        guard itself != nil else { return }
        guard let file else { return cancel() }
        webkit_download_set_allow_overwrite(download, 1)
        webkit_download_set_destination(download, file.path)
    }

    func cancel() {
        guard itself != nil else { return }
        webkit_download_cancel(download)
    }
}

@MainActor
final class WebKitGTKDownload: PageDownload {
    private let core: DownloadCore
    private var response: WebResponse?
    private var place: (@MainActor (WebResponse) async -> URL?)?
    private var progress: (@MainActor (Int64, Int64?) -> Void)?
    private var done: (@MainActor (Error?) -> Void)?
    private var itself: WebKitGTKDownload?

    init(_ core: DownloadCore) {
        self.core = core
        core.owner = self
        itself = self
    }

    var url: URL? { core.url }

    func cancel() {
        end()
        Gtk.run { [core] in core.cancel() }
    }

    func save(to place: @escaping @MainActor (WebResponse) async -> URL?, progress: @escaping @MainActor (Int64, Int64?) -> Void, done: @escaping @MainActor (Error?) -> Void) {
        (self.place, self.progress, self.done) = (place, progress, done)
        if let response { decide(response) }
    }

    private func end() { (place, progress, done, itself) = (nil, nil, nil, nil) }

    /// WebKit has the head, and waits for a place.
    func begins(_ response: WebResponse) {
        self.response = response
        if place != nil { decide(response) }
    }

    private func decide(_ response: WebResponse) {
        guard let place else { return }
        self.response = nil
        Task { [core] in
            let file = await place(response)
            Gtk.run { core.save(to: file) }
        }
    }

    func goesOn(_ bytes: Int64, _ total: Int64?) { progress?(bytes, total) }

    func ends(_ error: Error?) {
        let done = done
        end()
        done?(error)
    }
}
