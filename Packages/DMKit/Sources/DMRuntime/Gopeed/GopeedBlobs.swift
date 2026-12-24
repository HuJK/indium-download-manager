import DMCore
import Foundation

/// One Gopeed runtime plus its media files. It closes once nothing needs it any more: no event is
/// running, it owns no blob URL, and no blob of it is being opened.
final class GopeedSession: @unchecked Sendable {
    let runtime: JSRuntimeHost
    let media: MediaWorkspace?
    weak var registry: GopeedBlobRegistry?

    private let lock = NSLock()
    private var events = 0
    private var blobs = 0
    private var opens = 0
    private var closed = false
    private var closers: [@Sendable () -> Void] = []

    init(runtime: JSRuntimeHost, media: MediaWorkspace?, registry: GopeedBlobRegistry?) {
        self.runtime = runtime
        self.media = media
        self.registry = registry
    }

    var isClosed: Bool { lock.withLock { closed } }

    func beginEvent() { change { events += 1 } }
    func endEvent() { change { events -= 1 } }
    func retainBlob() { change { blobs += 1 } }
    func releaseBlob() { change { blobs -= 1 } }
    func beginOpen() { change { opens += 1 } }
    func endOpen() { change { opens -= 1 } }

    /// Runs `work` when the session closes (right away if it already has): webview pages close with it.
    func onClose(_ work: @escaping @Sendable () -> Void) {
        let runNow = lock.withLock { () -> Bool in
            if closed { return true }
            closers.append(work)
            return false
        }
        if runNow { work() }
    }

    /// Closes now, whatever still refers to it (cancellation, uninstall).
    func close() {
        let first = lock.withLock { () -> Bool in
            defer { closed = true }
            return !closed
        }
        if first { finishClose() }
    }

    private func change(_ update: () -> Void) {
        let shouldClose = lock.withLock { () -> Bool in
            update()
            guard !closed, events <= 0, blobs <= 0, opens <= 0 else { return false }
            closed = true
            return true
        }
        if shouldClose { finishClose() }
    }

    private func finishClose() {
        let closers = lock.withLock { () -> [@Sendable () -> Void] in
            defer { self.closers.removeAll() }
            return self.closers
        }
        for work in closers { work() }
        runtime.close()
        media?.removeAll()
        registry?.sessionClosed(self)
    }
}

/// Blob URLs created by Gopeed extensions (`gopeed.runtime.blob.createObjectURL`). A URL works while
/// the runtime that created it is alive, so the registry keeps such runtimes open until their URLs
/// are revoked. Nothing survives an app restart: extensions re-create their URLs in onStart.
public final class GopeedBlobRegistry: @unchecked Sendable {
    public struct Opened: Sendable {
        /// The produced file. The caller owns it (move or delete it).
        public var file: URL
        public var contentType: String?
    }

    /// Temporary files live here; it is emptied when the registry is created.
    public let directory: URL

    private struct Entry {
        var id: String
        var owner: String
        var session: GopeedSession
        var contentType: String?
        var size: Int64?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init(directory: URL) {
        self.directory = directory
        // Leftovers of an earlier process are ours alone and useless now.
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Whether the URL can be opened right now.
    public func contains(_ url: URL) -> Bool {
        lock.withLock { entries[url.absoluteString].map { !$0.session.isClosed } ?? false }
    }

    /// The size the extension declared for this blob (an exact length), if any.
    public func declaredSize(of url: URL) -> Int64? {
        lock.withLock { entries[url.absoluteString]?.size }
    }

    /// Number of runtimes kept alive for blob URLs (for tests and diagnostics).
    public var liveRuntimeCount: Int {
        lock.withLock { Set(entries.values.map { ObjectIdentifier($0.session) }).count }
    }

    /// Runs the blob's opener and returns the file it produced. Cancelling the calling task stops
    /// the plugin's work (downloads, merge). `openID` identifies this open for progress reports.
    public func open(_ url: URL, openID: UUID = UUID(),
                     progress: @escaping @Sendable (MediaProgress) -> Void = { _ in }) async throws -> Opened {
        guard let entry = lock.withLock({ entries[url.absoluteString] }), !entry.session.isClosed,
              let media = entry.session.media else {
            throw UserFacingError(L("The stream the plug-in made is no longer valid. Add this download again"))
        }
        let session = entry.session
        session.beginOpen()
        defer { session.endOpen() }
        let open = openID.uuidString
        media.setProgress(open: open, progress)
        defer { media.clearProgress(open: open) }
        let quotedOpen = JSHostValue.string(open).jsonString
        let script = "__gopeed_blob_open(\(JSHostValue.string(entry.id).jsonString), \(quotedOpen))"
        let result: JSHostValue
        do {
            result = try await withTaskCancellationHandler {
                try await session.runtime.evaluate(script, filename: "blob-open", timeout: 12 * 3600)
            } onCancel: {
                Task { _ = try? await session.runtime.evaluate("__gopeed_blob_cancel(\(quotedOpen))", timeout: 5) }
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw GopeedExtensionHost.userFacing(error)
        }
        guard let token = result["file"]?.stringValue, let file = media.take(token) else {
            throw UserFacingError(L("The plug-in made no file"))
        }
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: file)
            throw CancellationError()
        }
        // Out of the session's folder, so closing the session cannot delete it.
        // Keep an extension: AVFoundation and friends go by it.
        var ext = FileNames.ending(for: entry.contentType) ?? file.pathExtension
        if !ext.isEmpty { ext = "." + ext }
        let out = directory.appendingPathComponent("opened-\(UUID().uuidString)\(ext)")
        try FileManager.default.moveItem(at: file, to: out)
        return Opened(file: out, contentType: entry.contentType)
    }

    /// The app needs this URL no more: its runtime ends when nothing else holds it.
    public func release(_ url: URL) {
        let entry = lock.withLock { entries.removeValue(forKey: url.absoluteString) }
        entry?.session.releaseBlob()
    }

    /// What is behind a request's `blob:` address, to hand to a task; nil when there is nothing.
    @MainActor
    public func handle(for request: TaskRequest, name: String? = nil, lent: Bool = false) -> GopeedBlobHandle? {
        contains(request.url) ? GopeedBlobHandle(self, request, name: name, lent: lent) : nil
    }

    /// Drops every URL of one extension (uninstall).
    public func release(owner: String) {
        let removed: [Entry] = lock.withLock {
            let matching = entries.filter { $0.value.owner == owner }
            for key in matching.keys { entries[key] = nil }
            return Array(matching.values)
        }
        for entry in removed { entry.session.releaseBlob() }
    }

    // MARK: Called by the runtime ops

    func register(session: GopeedSession, owner: String, contentType: String?, size: Int64?) -> (id: String, url: String) {
        let id = UUID().uuidString.lowercased()
        let url = "blob:gopeed/\(id)"
        lock.withLock {
            entries[url] = Entry(id: id, owner: owner, session: session, contentType: contentType, size: size)
        }
        session.retainBlob()
        return (id, url)
    }

    /// Revokes a URL of the same extension. Returns its id when it belongs to `session` (so the JS side
    /// can drop the opener); URLs of other runtimes are released on the Swift side only.
    func revoke(url: String, owner: String, from session: GopeedSession) throws -> String? {
        let entry: Entry? = lock.withLock {
            guard let entry = entries[url], entry.owner == owner else { return nil }
            entries[url] = nil
            return entry
        }
        guard let entry else { throw JSHostError.typeError("blob URL is not registered: \(url)") }
        entry.session.releaseBlob()
        return entry.session === session ? entry.id : nil
    }

    func sessionClosed(_ session: GopeedSession) {
        lock.withLock { entries = entries.filter { $0.value.session !== session } }
    }
}

/// A file a Gopeed extension makes when it is asked to (`gopeed.runtime.blob.createObjectURL`): behind its address
/// is a function of a runtime that is kept for it. The user sees what it is, never the address.
@MainActor
public final class GopeedBlobHandle: ContentHandle {
    public let request: TaskRequest
    private let blobs: GopeedBlobRegistry
    private let name: String?
    /// Its giver keeps the content (`builtin/gopeed` may need it for another try).
    private let lent: Bool
    private var taken = false

    init(_ blobs: GopeedBlobRegistry, _ request: TaskRequest, name: String?, lent: Bool) {
        self.blobs = blobs
        self.request = request
        self.name = name
        self.lent = lent
    }

    public var kind: TaskHandleKind { .content }
    public var engine: EngineRef { .webObject }
    public var gone: String? { blobs.contains(request.url) ? nil : L("What the plug-in made is no longer valid. Resolve it again") }

    public func stringify() -> String {
        let size = blobs.declaredSize(of: request.url).map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return [L("Content made by the plug-in"), name, size].compactMap { $0 }.joined(separator: "\n")
    }

    public func take() { taken = true }
    public func release() { if !taken { end() } }
    public func end() { if !lent { blobs.release(request.url) } }

    public func produce(_ progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> ProducedContent {
        let opened = try await blobs.open(request.url) { progress($0.received, $0.expected) }
        return ProducedContent(file: opened.file, contentType: opened.contentType)
    }
}
