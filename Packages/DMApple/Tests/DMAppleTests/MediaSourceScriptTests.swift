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
            .replacingOccurrences(of: "__NAME__", with: "app").replacingOccurrences(of: "const PATIENCE = 10000", with: "const PATIENCE = 800")
    }()

    /// A longer film out of the same parts, two seconds each, that takes its time: loads what is under the playhead or after
    /// it. `off`: the parts it does not bring. `live`: where the broadcast begins and ends, and how far one can look back.
    private static func slowPlayer(parts: Int, off: [Int] = [], live: String = "null") -> String {
        """
        <!doctype html><video id=v></video><script>
        const v = document.getElementById('v'), MS = window.ManagedMediaSource || window.MediaSource, ms = new MS();
        const came = [], off = new Set(\(off)), live = \(live), END = \(parts * 2);
        v.disableRemotePlayback = true; v.src = URL.createObjectURL(ms);
        ms.addEventListener('sourceopen', async () => {
          if (window.sb) return;
          window.sb = ms.addSourceBuffer('video/mp4; codecs="avc1.4d401e"'); ms.duration = live ? (live.grows ? live.start + 10 : Infinity) : END;
          if (live && live.window) ms.setLiveSeekableRange(...live.window);
          const wait = (n) => new Promise((r) => setTimeout(r, n));
          const put = async (n) => { sb.appendBuffer(await (await fetch(n + '.bin')).arrayBuffer()); await new Promise((r) => sb.addEventListener('updateend', r, { once: true })); };
          await put(0); if (live) v.currentTime = live.start;
          const has = (t) => [...Array(v.buffered.length).keys()].some((i) => v.buffered.start(i) <= t + 0.1 && v.buffered.end(i) > t + 0.1);
          for (;;) {
            let n = Math.floor((v.currentTime + 0.1) / 2);
            while (n * 2 < END && n * 2 < v.currentTime + 16 && has(n * 2 + 1)) n++;
            await wait(100);
            if (live && live.grows && ms.duration < n * 2 + 20) ms.duration = n * 2 + 20;
            if (n * 2 < END && n * 2 < v.currentTime + 16) { if (!off.has(n)) { sb.timestampOffset = Math.floor(n / 6) * 12; await put(n % 6 + 1); came.push(n); } }
            else if (n * 2 >= END && ms.readyState === 'open') ms.endOfStream();
          }
        });
        v.play().catch(() => {});
        </script>
        """
    }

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

    private func open(start: Int = 0, _ player: String? = nil) async throws -> (web: WKWebView, page: Page) {
        let page = Page()
        for (i, part) in try await MediaRecordingTests().media().low.enumerated() { page.files["\(i).bin"] = part }
        page.files["index.html"] = Data((player ?? Self.player(start: start)).utf8)
        let configuration = WKWebViewConfiguration()
        // In no window here: WebKit would stop its timers for half a minute after a few seconds.
        configuration.preferences.inactiveSchedulingPolicy = .none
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
        let file = RecordedFile(folder.appendingPathComponent("out.mp4"))
        for message in page.messages {
            switch message["k"] as? String {
            case "open": file.open(buffer: 0, type: message["type"] as? String ?? "")
            case "data": file.append(try XCTUnwrap(Data(base64Encoded: message["d"] as? String ?? "")), buffer: 0,
                                       placement: .init(offset: message["o"] as? Double ?? 0, start: message["from"] as? Double ?? 0, end: message["to"] as? Double))
            case "reset": file.reset(buffer: 0)
            default: break
            }
        }
        try await file.finish()
        return try await MediaRecordingTests.pictures(file.url).map(\.number)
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
        XCTAssertLessThan(seconds, 12) // the length of it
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

    /// The page's player begins, and what `react` does with it goes on until it says that is all.
    private func watch(_ player: String, seconds: Double = 40, _ react: @escaping (WKWebView, String, [String: Any]) -> Bool) async throws -> (web: WKWebView, came: [Int], last: [String: Any], page: Page) {
        let (web, page) = try await open(player), id = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["s"] as? String)
        let done = expectation(description: "done")
        var last: [String: Any] = [:], isDone = false
        page.heard = { message in
            guard message["k"] as? String == "state", !isDone else { return }
            last = message
            if react(web, id, message) { isDone = true; done.fulfill() }
        }
        _ = try await web.evaluateJavaScript("app.answer('\(id)', true); 0")
        await fulfillment(of: [done], timeout: seconds)
        return (web, try await web.evaluateJavaScript("came") as? [Int] ?? [], last, page)
    }

    /// The user drags to a place, and to another one: each comes at once, the rest after it, and all of it in the end.
    func testWhatIsWatchedComesFirst() async throws {
        var asked = 0
        let (_, came, last, page) = try await watch(Self.slowPlayer(parts: 30)) { web, id, state in
            let had = state["h"] as? Double ?? 0
            if asked == 0, had > 3 { asked = 1; web.evaluateJavaScript("app.want('\(id)', [[40, 50], [50, 60]])") { _, _ in } }
            if asked == 1, had > 12 { asked = 2; web.evaluateJavaScript("app.want('\(id)', [[20, 30], [30, 38]])") { _, _ in } }
            return state["ended"] as? Bool == true
        }
        XCTAssertEqual(Set(came), Set(0..<30), "\(came)")
        XCTAssertEqual((last["m"] as? [Any])?.count, 0)
        XCTAssertEqual(last["h"] as? Double ?? 0, 60, accuracy: 0.3)
        let first = Dictionary(came.enumerated().map { ($1, $0) }) { a, _ in a }
        XCTAssertLessThan(first[20]!, first[12]!, "\(came)")
        XCTAssertLessThan(first[10]!, first[29]!, "\(came)")
        XCTAssertLessThan(first[19]!, first[29]!, "what follows comes before the end: \(came)")
        XCTAssertLessThan(first[29]!, first[9]!, "what was left out comes last: \(came)")
        XCTAssertLessThan(came.count, 45, "little comes twice: \(came)")
        let numbers = try await pictures(page)
        XCTAssertEqual(numbers.count, 1500, accuracy: 5)
    }

    /// The page does not bring a part of it: it is tried after the others, and then the app hears what is missing. Once more,
    /// and it comes.
    func testTellsWhatIsMissing() async throws {
        var isMissing = false
        let (_, came, last, page) = try await watch(Self.slowPlayer(parts: 36, off: [8, 9])) { web, id, state in
            if !isMissing, state["n"] as? String == "missing" {
                isMissing = true
                let missing = (state["m"] as? [[Double]])?.first ?? []
                XCTAssertEqual(missing.first ?? 0, 16, accuracy: 0.2)
                XCTAssertEqual(missing.last ?? 0, 20, accuracy: 0.2)
                XCTAssertEqual(state["ended"] as? Bool, false, "the page goes nowhere")
                XCTAssertEqual(state["paused"] as? Bool, true)
                web.evaluateJavaScript("off.clear(); app.again()") { _, _ in }
            }
            return state["ended"] as? Bool == true
        }
        XCTAssertTrue(isMissing)
        XCTAssertEqual(Set(came), Set(0..<36), "\(came)")
        XCTAssertEqual((last["m"] as? [Any])?.count, 0)
        let numbers = try await pictures(page)
        XCTAssertEqual(numbers.count, 1800, accuracy: 5)
    }

    /// A small hole of the film's own is no missing part.
    func testAHoleOfTheFilmsOwn() async throws {
        let (_, came, last, _) = try await watch(Self.slowPlayer(parts: 32).replacingOccurrences(of: "sb.timestampOffset =", with: "sb.appendWindowStart = n === 8 ? 17 : 0; sb.timestampOffset =")) { _, _, state in
            state["ended"] as? Bool == true || state["n"] as? String == "missing"
        }
        XCTAssertEqual(last["ended"] as? Bool, true, "\(last)")
        XCTAssertEqual(((last["l"] as? [[Double]])?.first { $0[0] < 20 })?[0] ?? 0, 16, accuracy: 0.2, "\(last)")
        XCTAssertEqual(Set(came), Set(0..<32))
    }

    /// A broadcast one can look back in: the place first, then on from where it left.
    func testLooksBackInABroadcast() async throws {
        var asked = false
        let (_, came, last, _) = try await watch(Self.slowPlayer(parts: 50, live: "{ start: 80, window: [0, 135] }")) { web, id, state in
            if !asked, state["live"] as? Bool == true, state["h"] as? Double ?? 0 > 3 {
                asked = true
                XCTAssertEqual(state["w"] as? [Double], [0, 135])
                web.evaluateJavaScript("app.want('\(id)', [[50, 60]])") { _, _ in }
            }
            return state["ended"] as? Bool == true
        }
        XCTAssertTrue(asked)
        XCTAssertEqual((last["m"] as? [Any])?.count, 0, "\(last)")
        XCTAssertEqual(Set(came), Set(25..<50), "from where it was looked back to: \(came)")
        let first = Dictionary(came.enumerated().map { ($1, $0) }) { a, _ in a }
        XCTAssertLessThan(first[25]!, first[49]!, "\(came)")
    }

    /// One nobody can look back in: what is new never waits, whatever is asked for.
    func testStaysWithABroadcast() async throws {
        var asked = false
        let (_, came, last, _) = try await watch(Self.slowPlayer(parts: 75, live: "{ start: 90, grows: true }")) { web, id, state in
            if !asked, state["live"] as? Bool == true { asked = true; web.evaluateJavaScript("app.want('\(id)', [[60, 70]])") { _, _ in } }
            return state["ended"] as? Bool == true
        }
        XCTAssertTrue(asked)
        XCTAssertEqual(came, Array(45..<75))
        XCTAssertEqual((last["m"] as? [Any])?.count, 0, "\(last)")
    }

    /// "Cancel": the app hears nothing of it, and is not asked again on this page. (That the real media source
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
