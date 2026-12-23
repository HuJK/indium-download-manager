import DMCore
import Foundation
import WebKit

/// Where a browser's pages report their media sources (`MediaSourceScript`): one recorder per web view.
@MainActor
final class MediaSourceHook: NSObject, WKScriptMessageHandler {
    /// The handler's name and the page global the answers go through; random, so pages cannot look for it.
    let name = "indium" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private weak var browser: RichBrowser?
    private var recorders: [ObjectIdentifier: MediaSourceRecorder] = [:]

    init(browser: RichBrowser) { self.browser = browser }

    var script: WKUserScript {
        WKUserScript(source: MediaSourceScript.source(name: name), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let webView = message.webView, let body = message.body as? [String: Any], let kind = body["k"] as? String,
                  let id = body["s"] as? String, id.count < 100 else { return }
            let key = ObjectIdentifier(webView)
            if recorders[key] == nil, let browser, let model = browser.model, let tab = browser.tabs.first(where: { $0.webView === webView }) {
                recorders[key] = MediaSourceRecorder(browser: browser, tab: tab, name: name, folder: model.recordings.root)
            }
            recorders[key]?.receive(kind, id, body, message.frameInfo)
        }
    }

    /// Another page in the tab.
    func pageChanged(_ webView: WKWebView) { recorders[ObjectIdentifier(webView)]?.pageChanged() }

    /// The tab is gone; a task keeps what it recorded.
    func closed(_ webView: WKWebView, keep: Bool) {
        guard let recorder = recorders.removeValue(forKey: ObjectIdentifier(webView)) else { return }
        if !keep { recorder.drop() }
    }
}

/// MSE 錄製 on one tab's page: keeps what its media sources were given on disk, asks the user before they
/// open, and hands the tab over to the task (`RecordingEngine`).
@MainActor
final class MediaSourceRecorder {
    private let name: String
    /// What was recorded so far lies here: one folder per media source.
    private(set) var folder: URL
    private let root: URL
    private weak var browser: RichBrowser?
    private weak var tab: BrowserTab?

    private struct Source {
        let folder: URL
        let writer: MediaRecordingWriter
        /// The page's names for its buffers, as this source's numbers.
        var buffers: [String: Int] = [:]
        var bytes: Int64 = 0
        var ended = false
        var frame: WKFrameInfo
    }

    private var sources: [String: Source] = [:]
    private var made = 0
    /// The task this page belongs to, once the user said yes.
    weak var task: RecordingSession?

    init(browser: RichBrowser, tab: BrowserTab, name: String, folder root: URL) {
        self.browser = browser
        self.name = name
        self.tab = tab
        self.root = root
        folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    var bytes: Int64 { sources.values.reduce(0) { $0 + $1.bytes } }
    /// A media source that has something and is not played to its end.
    var hasMore: Bool { sources.values.contains { $0.bytes > 0 && !$0.ended } }

    /// Another page in the tab: what the last one had was never asked for, or was refused. A task goes on
    /// with the next page.
    func pageChanged() {
        if task == nil { drop() } else { for id in sources.keys { sources[id]?.ended = true } }
    }

    func drop() {
        let old = folder, writers = sources.values.map(\.writer)
        sources = [:]
        folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        Task.detached {
            for writer in writers { await writer.close() }
            try? FileManager.default.removeItem(at: old)
        }
    }

    /// Everything is on disk after this.
    func close() async {
        for source in sources.values { await source.writer.close() }
    }

    // MARK: From the page

    func receive(_ kind: String, _ id: String, _ body: [String: Any], _ frame: WKFrameInfo) {
        switch kind {
        case "open":
            guard let buffer = body["b"] as? String, buffer.count < 120, let type = body["type"] as? String else { return }
            var source = source(id, frame)
            guard source.buffers.count < 32, source.buffers[buffer] == nil else { return }
            source.buffers[buffer] = source.buffers.count
            source.writer.open(buffer: source.buffers[buffer]!, source: 0, type: String(type.prefix(200)))
            sources[id] = source
        case "data":
            guard let source = sources[id], let buffer = (body["b"] as? String).flatMap({ source.buffers[$0] }),
                  let text = body["d"] as? String, let data = Data(base64Encoded: text) else { return }
            source.writer.append(data, buffer: buffer, placement: .init(
                offset: body["o"] as? Double ?? 0, start: body["from"] as? Double ?? 0, end: body["to"] as? Double,
                sequence: body["seq"] as? Bool ?? false))
            sources[id]!.bytes += Int64(data.count)
            task?.progressed()
        case "reset":
            guard let source = sources[id], let buffer = (body["b"] as? String).flatMap({ source.buffers[$0] }) else { return }
            source.writer.reset(buffer: buffer)
        case "ask":
            _ = self.source(id, frame)
            Task { await ask(id, title: body["title"] as? String) }
        case "state":
            let name = body["n"] as? String
            if sources[id] == nil { _ = source(id, frame) }
            sources[id]?.ended = body["ended"] as? Bool ?? false
            task?.player(at: body["r"] as? Double ?? 0, of: body["d"] as? Double ?? 0, playing: !(body["paused"] as? Bool ?? true), event: name ?? "")
        case "gone":
            sources[id]?.ended = true
        case "locked":
            task?.locked()
        default:
            break
        }
    }

    private func source(_ id: String, _ frame: WKFrameInfo) -> Source {
        if let source = sources[id] { return source }
        made += 1
        let folder = folder.appendingPathComponent(String(made), isDirectory: true)
        let source = Source(folder: folder, writer: MediaRecordingWriter(folder: folder) { [weak self] error in
            Task { @MainActor in self?.task?.failed(error.localizedDescription) }
        }, frame: frame)
        sources[id] = source
        return source
    }

    // MARK: The user's answer

    /// The page made a media source and gave it to a player: the new-task window, meanwhile it does not
    /// open. 「取消」 gives the page a real one.
    private func ask(_ id: String, title: String?) async {
        guard task == nil else { return answer(id, record: true) }
        guard let browser, let tab, let model = browser.model, model.isInForeground, browser.tabs.contains(where: { $0 === tab }) else {
            return refuse(id)
        }
        let page = tab.pageURL
        let known = [title, tab.title, page?.host].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        let name = FileNames.sanitize(known ?? "video", fallback: "video") + ".mp4"
        let held = HeldResponse(line: page?.absoluteString ?? "about:blank", method: "GET", name: name, size: nil, type: nil,
                                resumable: false, replayable: false, recording: true)
        let source = TaskSource(pluginID: browser.plugin.id, originURL: page)
        model.presentNewTask(NewTaskRequest(text: held.line, source: source, held: held))
        guard case .take(let placement) = await held.wait() else { return refuse(id) }
        // Closed, or gone to another page, while the window was up.
        guard self.tab === tab, browser.tabs.contains(where: { $0 === tab }), sources[id] != nil else {
            model.showBanner("網頁已經離開，沒有開始錄製")
            return
        }
        model.recordings.begin(self, tab: tab, from: browser, name: name, source: source, placement: placement)
        answer(id, record: true)
    }

    private func refuse(_ id: String) {
        if let source = sources.removeValue(forKey: id) {
            Task.detached {
                await source.writer.close()
                try? FileManager.default.removeItem(at: source.folder)
            }
            answer(id, record: false, in: source.frame)
        }
    }

    private func answer(_ id: String, record: Bool, in frame: WKFrameInfo? = nil) {
        guard let frame = frame ?? sources[id]?.frame, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ":") }) else { return }
        call("answer('\(id)', \(record))", in: frame)
    }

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
