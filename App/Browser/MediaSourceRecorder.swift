import DMCore
import Foundation
import Observation
import WebKit

/// A page whose player may be recorded: a tab of a plugin's browser, or a page of a plugin's program.
@MainActor
protocol RecordablePage: AnyObject {
    var webView: WKWebView? { get }
    var title: String { get }
    /// The page on screen, not where a navigation is going.
    var pageURL: URL? { get }
    /// Who hears that the page got another title.
    var titled: [ObjectIdentifier: (String) -> Void] { get set }
    /// It is still with whoever may hand it on.
    var mayMove: Bool { get }
    /// Asks whoever that is, and returns when they are through with it.
    func offer(_ handle: MediaSourceHandle) async
    /// A recording has the page now.
    func handOver()
    /// The recording is over: the page closes.
    func taskEnded()
}

/// Where pages report their media sources (`MediaSourceScript`): one recorder per web view.
@MainActor
final class MediaSourceHook: NSObject, WKScriptMessageHandler {
    /// The handler's name and the page global the answers go through; random, so pages cannot look for it.
    let name = "indium" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private weak var model: AppModel?
    private let page: @MainActor (WKWebView) -> (any RecordablePage)?
    private var recorders: [ObjectIdentifier: MediaSourceRecorder] = [:]

    init(model: AppModel?, page: @escaping @MainActor (WKWebView) -> (any RecordablePage)?) {
        self.model = model
        self.page = page
    }

    /// Once for a controller; the script goes with the other user scripts.
    func listen(on controller: WKUserContentController) { controller.add(self, contentWorld: .page, name: name) }

    func script(asks: Bool, keeps: Bool) -> WKUserScript {
        WKUserScript(source: MediaSourceScript.source(name: name, asks: asks, keeps: keeps), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let webView = message.webView, let body = message.body as? [String: Any], let kind = body["k"] as? String,
                  let id = body["s"] as? String, id.count < 100 else { return }
            let key = ObjectIdentifier(webView)
            if recorders[key] == nil, let model, let page = page(webView), page.mayMove {
                recorders[key] = MediaSourceRecorder(page: page, name: name, folder: model.recordings.root) { [weak model] in model?.isInForeground == true }
            }
            recorders[key]?.receive(kind, id, body, message.frameInfo)
        }
    }

    /// A media source that plays, for the user to be asked about (`FullscreenHook`).
    func watched(_ id: String, in webView: WKWebView, title: String?, duration: Double?, position: Double?) -> MediaSourceHandle? {
        recorders[ObjectIdentifier(webView)]?.watched(id, title: title, duration: duration, position: position)
    }

    /// Another page in the tab.
    func pageChanged(_ webView: WKWebView) { recorders[ObjectIdentifier(webView)]?.pageChanged() }

    /// The tab is gone; a task keeps what it recorded.
    func closed(_ webView: WKWebView, keep: Bool) {
        guard let recorder = recorders.removeValue(forKey: ObjectIdentifier(webView)) else { return }
        if !keep { recorder.drop() }
    }
}

/// MSE recording on one tab's page: keeps what its media sources were given, a film each, and offers the page to the
/// plugin's interface before they open (`MediaSourceHandle`). `RecordingEngine` takes it from there.
@MainActor
final class MediaSourceRecorder {
    private let name: String
    /// What was recorded so far lies here: one film per media source.
    private(set) var folder: URL
    private let root: URL
    private weak var page: (any RecordablePage)?
    private let isInForeground: @MainActor () -> Bool

    struct Source {
        /// Its place among the page's media sources, and the file's name.
        let number: Int
        let file: RecordedFile
        /// The page's names for its buffers, as this source's numbers.
        var buffers: [String: Int] = [:]
        var bytes: Int64 = 0
        var ended = false
        /// How long it is and what does not come, as the page's half says; and what is missing though it was asked for all.
        var film: FilmTimes?
        var missing: [Range<Double>] = []
        /// The page's player has gone on to another one.
        var isGone = false
        /// Its film is finished: nothing more goes in.
        var isDone = false
        var frame: WKFrameInfo
    }

    private(set) var sources: [String: Source] = [:]
    /// The media sources that wait for the answer, and what stands for them.
    private var waiting: [String] = []
    /// What waits plays already: without a task it only goes on.
    private var playsMeanwhile = false
    private weak var offered: MediaSourceHandle?
    private var made = 0
    /// The task this page belongs to, once the user said yes.
    private(set) weak var task: RecordingSession?

    init(page: any RecordablePage, name: String, folder root: URL, isInForeground: @escaping @MainActor () -> Bool) {
        self.page = page
        self.name = name
        self.root = root
        self.isInForeground = isInForeground
        folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// A media source that has something and is not played to its end.
    var hasMore: Bool { sources.values.contains { $0.bytes > 0 && !$0.ended } }

    /// Another page in the tab: what the last one had was never asked for, or was refused. A task goes on
    /// with the next page.
    func pageChanged() {
        if task == nil { drop() } else { for id in sources.keys { sources[id]?.ended = true } }
    }

    func drop() {
        let old = folder, files = sources.values.map(\.file)
        sources = [:]
        (waiting, playsMeanwhile) = ([], false)
        // It stood for this page, not for the next one in the tab.
        offered?.pageLeft()
        folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        Task.detached {
            for file in files { await file.close() }
            try? FileManager.default.removeItem(at: old)
        }
    }

    /// Everything is on disk after this.
    func close() async {
        for source in sources.values { await source.file.close() }
    }

    /// The film of a media source that is over.
    func done(_ id: String) { sources[id]?.isDone = true }

    // MARK: From the page

    func receive(_ kind: String, _ id: String, _ body: [String: Any], _ frame: WKFrameInfo) {
        switch kind {
        case "open":
            guard let buffer = body["b"] as? String, buffer.count < 120, let type = body["type"] as? String else { return }
            var source = source(id, frame)
            guard source.buffers.count < 32, source.buffers[buffer] == nil else { return }
            source.buffers[buffer] = source.buffers.count
            source.file.open(buffer: source.buffers[buffer]!, type: String(type.prefix(200)))
            sources[id] = source
        case "data":
            guard let source = sources[id], !source.isDone, let buffer = (body["b"] as? String).flatMap({ source.buffers[$0] }),
                  let text = body["d"] as? String, let data = Data(base64Encoded: text) else { return }
            source.file.append(data, buffer: buffer, placement: .init(
                offset: body["o"] as? Double ?? 0, start: body["from"] as? Double ?? 0, end: body["to"] as? Double,
                sequence: body["seq"] as? Bool ?? false))
            sources[id]!.bytes += Int64(data.count)
            task?.progressed()
        case "reset":
            guard let source = sources[id], let buffer = (body["b"] as? String).flatMap({ source.buffers[$0] }) else { return }
            source.file.reset(buffer: buffer)
        case "ask":
            _ = self.source(id, frame)
            Task { await ask(id, title: body["title"] as? String, duration: body["d"] as? Double, position: body["t"] as? Double) }
        case "state":
            let name = body["n"] as? String
            if sources[id] == nil { _ = source(id, frame) }
            let length = body["d"] as? Double ?? 0, isLive = body["live"] as? Bool ?? false
            sources[id]?.ended = body["ended"] as? Bool ?? false
            let part = (body["r"] as? [Double]).flatMap { $0.count == 2 && $0[0] < $0[1] ? $0[0]..<$0[1] : nil }, whole = part ?? 0..<length
            if !isLive { sources[id]?.file.lasts(whole.upperBound) }
            // To its end: nothing to cut there, whatever the page says of its length.
            if let part { sources[id]?.file.keep(from: part.lowerBound, to: part.upperBound < length ? part.upperBound : nil) }
            sources[id]?.missing = Self.parts(body["m"])
            // Of a broadcast nobody can look back in there is only what is recorded.
            let span = isLive ? (body["w"] as? [Double]).flatMap { $0.count == 2 && $0[0] < $0[1] ? $0[0]..<$0[1] : nil } : length > 0 ? whole : nil
            sources[id]?.film = span.map { FilmTimes(span: $0, isLive: isLive, lost: Self.parts(body["l"])) }
            task?.player(id, has: body["h"] as? Double ?? 0, of: isLive ? 0 : whole.upperBound - whole.lowerBound, playing: !(body["paused"] as? Bool ?? true), event: name ?? "")
        case "gone":
            sources[id]?.ended = true
            sources[id]?.isGone = true
            // Only watched, and the page is through with it.
            if task == nil, !waiting.contains(id), let source = sources.removeValue(forKey: id) { Self.remove(source.file) }
        case "instead":
            guard task == nil, let was = body["was"] as? String, let i = waiting.firstIndex(of: was) else { return }
            _ = source(id, frame)
            waiting[i] = id
            if let source = sources.removeValue(forKey: was) { Self.remove(source.file) }
        case "locked":
            task?.locked()
        default:
            break
        }
    }

    private static func parts(_ value: Any?) -> [Range<Double>] {
        (value as? [[Double]] ?? []).prefix(1000).compactMap { $0.count == 2 && $0[0] < $0[1] ? $0[0]..<$0[1] : nil }
    }

    private func source(_ id: String, _ frame: WKFrameInfo) -> Source {
        if let source = sources[id] { return source }
        made += 1
        let source = Source(number: made, file: RecordedFile(folder.appendingPathComponent("\(made).mp4")) { [weak self] error in
            Task { @MainActor in self?.task?.failed(error.localizedDescription) }
        }, frame: frame)
        sources[id] = source
        return source
    }

    // MARK: The answer

    /// The page made a media source and gave it to a player, which waits. The plugin's interface makes a
    /// create-task request of it, or leaves it alone; without a task the page gets a real one.
    private func ask(_ id: String, title: String?, duration: Double?, position: Double?) async {
        guard task == nil else { return answer(id, record: true) }
        // One question for a page: the answer is for all its media sources (an ad's, and the video's).
        waiting.append(id)
        guard waiting.count == 1 else { return }
        guard let page, page.mayMove, isInForeground() else { return refuse() }
        let handle = MediaSourceHandle(self, page: page, title: title, duration: duration.flatMap { $0 > 0 ? $0 : nil }, position: position)
        offered = handle
        await page.offer(handle)
    }

    func watched(_ id: String, title: String?, duration: Double?, position: Double?) -> MediaSourceHandle? {
        guard task == nil, waiting.isEmpty, sources[id] != nil, let page, page.mayMove, isInForeground() else { return nil }
        (waiting, playsMeanwhile) = ([id], true)
        let handle = MediaSourceHandle(self, page: page, title: title, duration: duration, position: position)
        offered = handle
        return handle
    }

    /// "Cancel", or nobody wanted it: the page plays as it always did.
    func refuse() {
        guard !playsMeanwhile else { return (waiting, playsMeanwhile) = ([], false) }
        for id in waiting {
            guard let source = sources.removeValue(forKey: id) else { continue }
            Self.remove(source.file)
            answer(id, record: false, in: source.frame)
        }
        waiting = []
    }

    private static func remove(_ file: RecordedFile) {
        Task.detached {
            await file.close()
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    /// The task has the page now. What was only watched besides stays behind.
    func accept(_ session: RecordingSession, _ range: RecordingRange) {
        task = session
        for (id, source) in sources where !waiting.contains(id) {
            sources[id] = nil
            Self.remove(source.file)
        }
        for id in waiting { answer(id, record: true, options: range.script) }
        (waiting, playsMeanwhile) = ([], false)
    }

    private func answer(_ id: String, record: Bool, options: String = "null", in frame: WKFrameInfo? = nil) {
        guard let frame = frame ?? sources[id]?.frame, Self.isPlain(id) else { return }
        call("answer('\(id)', \(record), \(options))", in: frame)
    }

    private static func isPlain(_ id: String) -> Bool { id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ":") } }

    /// What somebody watches of a source, the most urgent first: the page's player is sent there.
    func want(_ id: String, _ times: [Range<Double>]) {
        guard let source = sources[id], !source.isDone, !source.isGone, Self.isPlain(id) else { return }
        call("want('\(id)', [\(times.map { "[\($0.lowerBound), \($0.upperBound)]" }.joined(separator: ", "))])", in: source.frame)
    }

    /// Once more for what is missing.
    func again() { frames.forEach { call("again()", in: $0) } }

    /// Goes on, or stops, wherever the page's players are. The app's calls count as the user's.
    func play() { frames.forEach { call("play()", in: $0) } }
    func pause() { frames.forEach { call("pause()", in: $0) } }

    private var frames: [WKFrameInfo] {
        var urls = Set<String>()
        return sources.values.map(\.frame).filter { urls.insert("\($0.isMainFrame) \($0.request.url?.absoluteString ?? "")").inserted }
    }

    private func call(_ code: String, in frame: WKFrameInfo) {
        frame.webView?.evaluateJavaScript("window['\(name)']?.\(code)", in: frame, in: .page) { _ in }
    }
}

/// The page that wants to play, as the parameter of a create-task request: only `RecordingEngine` can use it,
/// and only while the page waits.
@MainActor
@Observable
final class MediaSourceHandle: TaskHandle {
    nonisolated let kind = TaskHandleKind.mediaSource, engine = EngineRef.webMSE
    let note: String? = L("The page moves into the task, where the video is captured. Tap \"Cancel\" to play it the usual way.")
    /// The page's title when it asked: often the last page's, or only the site's (YouTube). One that comes
    /// later is better.
    let title: String
    private(set) var names: TaskNames?
    /// How long the video is and where it was, in seconds; nil: it has not begun, so nobody knows.
    let duration: Double?, position: Double?
    @ObservationIgnored private var recorder: MediaSourceRecorder?
    @ObservationIgnored private let page: any RecordablePage

    init(_ recorder: MediaSourceRecorder, page: any RecordablePage, title: String?, duration: Double? = nil, position: Double? = nil) {
        (self.duration, self.position) = (duration, position)
        self.recorder = recorder
        self.page = page
        self.title = [page.title, title, page.pageURL?.host].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "video"
        page.titled[ObjectIdentifier(self)] = { [weak self] in self?.names = TaskNames(title: $0, file: Self.file($0)) }
    }

    var request: TaskRequest { TaskRequest(url: page.pageURL ?? URL(string: "about:blank")!) }
    func stringify() -> String {
        [names?.title ?? title, L("A video waiting to play (MSE); the page moves into the task with it"), request.url.absoluteString].joined(separator: "\n")
    }
    static func file(_ title: String) -> String { FileNames.sanitize(title, fallback: "video") + ".mp4" }

    var gone: String? { recorder != nil && page.mayMove ? nil : L("The page is gone, so it can't be recorded") }
    func pageLeft() { end() }

    /// For the engine: the page, once.
    func take() -> (recorder: MediaSourceRecorder, page: any RecordablePage)? {
        guard gone == nil, let recorder else { return nil }
        end()
        return (recorder, page)
    }

    /// The page plays as it always did.
    func release() {
        recorder?.refuse()
        end()
    }

    private func end() {
        recorder = nil
        page.titled[ObjectIdentifier(self)] = nil
    }
}
