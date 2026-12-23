import DMCore
import WebKit
import XCTest

/// `App/Browser/MediaSourceScript.js` in a real WebKit page: a small player that loads what its video
/// element asks for gets our media sources, and what the app is told makes the whole video.
@MainActor
final class MediaSourceScriptTests: XCTestCase {
    private final class Page: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
        var files: [String: Data] = [:]
        var messages: [[String: Any]] = []
        var heard: (([String: Any]) -> Void)?

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let url = task.request.url!, data = files[url.lastPathComponent]
            task.didReceive(HTTPURLResponse(url: url, statusCode: data == nil ? 404 : 200, httpVersion: nil, headerFields: [
                "Content-Type": url.pathExtension == "html" ? "text/html; charset=utf-8" : "video/mp4"])!)
            task.didReceive(data ?? Data())
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            messages.append(body)
            heard?(body)
        }
    }

    private static let script: String = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try! String(contentsOf: root.appendingPathComponent("App/Browser/MediaSourceScript.js"), encoding: .utf8)
            .replacingOccurrences(of: "__NAME__", with: "app")
    }()

    /// Loads the segment under the playhead or after it, six seconds ahead; drops what is behind.
    private static func player(start: Int) -> String {
        """
        <!doctype html><video id=v></video><script>
        const v = document.getElementById('v'), MS = window.ManagedMediaSource || window.MediaSource, ms = new MS();
        const log = [];
        for (const n of ['play', 'playing', 'waiting', 'ended', 'loadedmetadata']) v.addEventListener(n, () => log.push(n));
        v.disableRemotePlayback = true; v.src = URL.createObjectURL(ms);
        ms.addEventListener('sourceopen', async () => {
          if (window.sb) return;
          window.sb = ms.addSourceBuffer('video/mp4; codecs="avc1.4d401e"'); ms.duration = 12;
          const put = async (n) => { sb.appendBuffer(await (await fetch(n + '.bin')).arrayBuffer()); await new Promise((r) => sb.addEventListener('updateend', r, { once: true })); };
          await put(0); v.currentTime = \(start);
          const has = (t) => [...Array(v.buffered.length).keys()].some((i) => v.buffered.start(i) <= t + 0.1 && v.buffered.end(i) > t + 0.1);
          for (;;) {
            let t = v.currentTime;
            while (t < 12 && t < v.currentTime + 6 && has(t)) t += 2;
            if (t < 12 && t < v.currentTime + 6) await put(Math.floor(t / 2) + 1);
            else if (t >= 12 && ms.readyState === 'open') { const n = log.length; ms.endOfStream(); if (log.length > n) log.push('too early'); }
            if (v.currentTime > 5 && has(0)) { sb.remove(0, 2); await new Promise((r) => sb.addEventListener('updateend', r, { once: true })); }
            await new Promise((r) => setTimeout(r, 20));
          }
        });
        v.play().catch((e) => log.push(String(e)));
        </script>
        """
    }

    private func open(start: Int = 0) async throws -> (web: WKWebView, page: Page) {
        let page = Page()
        for (i, part) in try await MediaRecordingTests().media().low.enumerated() { page.files["\(i).bin"] = part }
        page.files["index.html"] = Data(Self.player(start: start).utf8)
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(page, forURLScheme: "test")
        configuration.userContentController.add(page, contentWorld: .page, name: "app")
        configuration.userContentController.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        let web = WKWebView(frame: .init(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        guard try await web.evaluateJavaScript("!!(window.ManagedMediaSource || window.MediaSource)") as? Bool == true else { throw XCTSkip("no media source here") }
        let asked = expectation(description: "asked")
        page.heard = { if $0["k"] as? String == "ask" { asked.fulfill() } }
        web.load(URLRequest(url: URL(string: "test://page/index.html")!))
        await fulfillment(of: [asked], timeout: 20)
        return (web, page)
    }

    /// Keeps what the page passed on, as the app does; returns the numbers of the movie's pictures.
    private func pictures(_ page: Page) async throws -> [Int] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("script-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = MediaRecordingWriter(folder: folder)
        for message in page.messages {
            switch message["k"] as? String {
            case "open": writer.open(buffer: 0, source: 0, type: message["type"] as? String ?? "")
            case "data": writer.append(try XCTUnwrap(Data(base64Encoded: message["d"] as? String ?? "")), buffer: 0,
                                       placement: .init(offset: message["o"] as? Double ?? 0, start: message["from"] as? Double ?? 0, end: message["to"] as? Double))
            case "reset": writer.reset(buffer: 0)
            default: break
            }
        }
        await writer.close()
        let movies = try RecordedMovie.read(folder), out = folder.appendingPathComponent("out.mp4")
        try XCTUnwrap(movies.first).write(to: out)
        return try await MediaRecordingTests.pictures(out).map(\.number)
    }

    private func record(start: Int) async throws -> (page: Page, web: WKWebView, seconds: Double) {
        let (web, page) = try await open(start: start)
        // Nothing opens before the answer.
        let before = try await web.evaluateJavaScript("ms.readyState + ' ' + v.currentTime") as? String
        XCTAssertEqual(before, "closed 0")
        XCTAssertFalse(page.messages.contains { $0["k"] as? String == "data" })
        let id = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["s"] as? String)
        let ended = expectation(description: "ended"), began = Date()
        page.heard = { if $0["k"] as? String == "state", $0["ended"] as? Bool == true { ended.fulfill() } }
        _ = try await web.evaluateJavaScript("app.answer('\(id)', true); 0")
        await fulfillment(of: [ended], timeout: 30)
        return (page, web, Date().timeIntervalSince(began))
    }

    func testAllOfItFasterThanPlaying() async throws {
        let (page, web, seconds) = try await record(start: 0)
        XCTAssertLessThan(seconds, 9)
        let numbers = try await pictures(page)
        XCTAssertEqual(numbers, Array(0..<300))
        let log = try await web.evaluateJavaScript("log.join(' ')") as? String ?? ""
        XCTAssertTrue(log.hasPrefix("play waiting loadedmetadata playing") || log.hasPrefix("play waiting loadedmetadata"), log)
        XCTAssertTrue(log.hasSuffix("ended"), log)
        // No event within the page's own call: one that listens right after `endOfStream()` hears the end.
        XCTAssertFalse(log.contains("too early"), log)
        // The page saw a video that was played, though nothing was.
        let after = try await web.evaluateJavaScript("[v.ended, v.duration, v.videoWidth, v.src.startsWith('blob:')].join()") as? String
        XCTAssertEqual(after, "true,12,320,true")
    }

    /// The page goes on where the user left off last time: the beginning is loaded too.
    func testThePartBeforeTheStart() async throws {
        let numbers = try await pictures(try await record(start: 7).page)
        XCTAssertEqual(numbers, Array(0..<300))
    }

    /// 「取消」: the app hears nothing of it, and is not asked again on this page. (That the real media source
    /// then plays needs a page on screen: checked in the simulator.)
    func testRefused() async throws {
        let (web, page) = try await open()
        let id = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["s"] as? String)
        _ = try await web.evaluateJavaScript("app.answer('\(id)', false); 0")
        let again = "const w = document.createElement('video'), m = new MS(); w.src = URL.createObjectURL(m); document.body.append(w); 0"
        _ = try await web.evaluateJavaScript(again)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(page.messages.compactMap { $0["k"] as? String }, ["ask"])
    }

    /// Only what can be put together again is offered to the page.
    func testTypes() async throws {
        let web = try await open().web
        let answer = try await web.evaluateJavaScript("""
        [MS.isTypeSupported('video/mp4; codecs="avc1.4d401e"'), MS.isTypeSupported('video/webm; codecs="vp9"'), MS.canConstructInDedicatedWorker, new MS() instanceof MS].join()
        """) as? String
        XCTAssertEqual(answer, "true,false,false,true")
    }
}
