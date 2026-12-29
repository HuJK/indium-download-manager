import AppKit
import DMCore
import WebKit
import XCTest

/// `DMApp/Core/Browser/MediaSourceScript.js` in a real WebKit page: a small player that loads what its video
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

    static func text(_ name: String) -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try! String(contentsOf: root.appendingPathComponent("Packages/DMApp/Sources/DMApp/Core/Browser/\(name).js"), encoding: .utf8)
    }

    private static let script = text("MediaSourceScript").replacingOccurrences(of: "__NAME__", with: "app")
        .replacingOccurrences(of: "const PATIENCE = 10000", with: "const PATIENCE = 800")
    private static let fullscreen = text("FullscreenScript").replacingOccurrences(of: "__NAME__", with: "full")
        .replacingOccurrences(of: "__MEDIA__", with: "app").replacingOccurrences(of: "__ASKS__", with: "true")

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
          window.tries = 0; let newest = 0;
          if (live && live.edge) v.addEventListener('seeking', () => { if (v.currentTime < live.start) { tries++; v.currentTime = Math.max(live.start, newest * 2); } });
          const has = (t) => [...Array(v.buffered.length).keys()].some((i) => v.buffered.start(i) <= t + 0.1 && v.buffered.end(i) > t + 0.1);
          for (;;) {
            let n = Math.floor((Math.max(v.currentTime, live && live.edge ? live.start : 0) + 0.1) / 2);
            while (n * 2 < END && n * 2 < v.currentTime + 16 && has(n * 2 + 1)) n++;
            await wait(100);
            if (live && live.grows && ms.duration < n * 2 + 20) ms.duration = n * 2 + 20;
            if (n * 2 < END && n * 2 < v.currentTime + 16) { if (!off.has(n)) { sb.timestampOffset = Math.floor(n / 6) * 12; await put(n % 6 + 1); came.push(n); newest = n; } }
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

    private var windows: [NSWindow] = []
    private func open(start: Int = 0, _ player: String? = nil, plays: Bool = false) async throws -> (web: WKWebView, page: Page) {
        let page = Page()
        for (i, part) in try await MediaRecordingTests().media().low.enumerated() { page.files["\(i).bin"] = part }
        page.files["index.html"] = Data((player ?? Self.player(start: start)).utf8)
        let configuration = WKWebViewConfiguration()
        // In no window here: WebKit would stop its timers for half a minute after a few seconds.
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.setURLSchemeHandler(page, forURLScheme: "test")
        configuration.userContentController.add(page, contentWorld: .page, name: "app")
        configuration.userContentController.add(page, contentWorld: .page, name: "full")
        let script = Self.script.replacingOccurrences(of: "__ASKS__", with: "\(!plays)").replacingOccurrences(of: "__KEEPS__", with: "\(plays)")
        for source in plays ? [script, Self.fullscreen] : [script] {
            configuration.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        }
        let web = WKWebView(frame: .init(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        // A real media source opens only in a window. This one is never shown.
        if plays {
            let window = NSWindow(contentRect: web.frame, styleMask: [], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = web
            windows.append(window)
        }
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

    /// A page that goes full screen once the first half of the video is there.
    private static let watched = player(start: 0)
        .replacingOccurrences(of: "if (v.currentTime > 5 && has(0))", with: "if (!window.went && v.buffered.length && v.buffered.end(0) > 5) { window.went = true; v.webkitEnterFullscreen(); }\n            if (v.currentTime > 5 && has(0))")

    /// Nothing is asked while the page only plays. When it goes full screen the task takes over from the middle: what the
    /// real media source had is kept, and the page's player goes on as if nothing had happened.
    func testTakesOverFromTheMiddle() async throws {
        let (web, page) = try await open(Self.watched, plays: true)
        let ask = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }), id = try XCTUnwrap(ask["s"] as? String)
        XCTAssertEqual(ask["d"] as? Double ?? 0, 12, accuracy: 0.1)
        XCTAssertTrue(page.messages.contains { $0["k"] as? String == "data" }, "kept while it was watched")
        let before = try await web.evaluateJavaScript("[ms.readyState, v.buffered.length ? v.buffered.end(0) : 0].join()") as? String
        XCTAssertTrue(before?.hasPrefix("open,") == true, before ?? "")
        let ended = expectation(description: "ended")
        page.heard = { if $0["k"] as? String == "state", $0["ended"] as? Bool == true { ended.fulfill(); page.heard = nil } }
        _ = try await web.evaluateJavaScript("app.answer('\(id)', true); 0")
        await fulfillment(of: [ended], timeout: 30)
        let numbers = try await pictures(page)
        XCTAssertEqual(numbers, Array(0..<300))
        let after = try await web.evaluateJavaScript("[v.ended, v.duration, log.filter((n) => n === 'loadedmetadata').length].join()") as? String
        XCTAssertEqual(after, "true,12,1", "the page did not see the change")
    }

    /// While the user reads the question the page puts another media source in the element: the answer is about that one.
    func testAnotherOneBeforeTheAnswer() async throws {
        let player = Self.watched.replacingOccurrences(of: "v.disableRemotePlayback = true; v.src", with: "function begin() { const ms = new MS(); let sb; v.disableRemotePlayback = true; v.src")
            .replacingOccurrences(of: "if (window.sb) return;", with: "if (sb) return;").replacingOccurrences(of: "window.sb = ", with: "sb = window.sb = ")
            .replacingOccurrences(of: "</script>", with: "} begin(); </script>")
        let (web, page) = try await open(player, plays: true)
        let old = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["s"] as? String)
        let changed = expectation(description: "changed"), ended = expectation(description: "ended")
        page.heard = { if $0["k"] as? String == "instead", $0["was"] as? String == old { changed.fulfill(); page.heard = nil } }
        _ = try await web.evaluateJavaScript("v.removeAttribute('src'); v.load(); begin(); 0")
        await fulfillment(of: [changed], timeout: 10)
        let new = try XCTUnwrap(page.messages.last { $0["k"] as? String == "instead" }?["s"] as? String)
        try await Task.sleep(for: .seconds(0.5))
        page.heard = { if $0["k"] as? String == "state", $0["ended"] as? Bool == true { ended.fulfill(); page.heard = nil } }
        _ = try await web.evaluateJavaScript("app.answer('\(new)', true); 0")
        await fulfillment(of: [ended], timeout: 30)
        page.messages.removeAll { $0["s"] as? String != new }
        let numbers = try await pictures(page)
        XCTAssertEqual(numbers, Array(0..<300))
    }

    /// Only a part of it is wanted: whole segments, and no more of them than that. The page is not told that its video is over.
    func testOnlyAPart() async throws {
        let (web, page) = try await open(Self.slowPlayer(parts: 40)), id = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["s"] as? String)
        let enough = expectation(description: "enough")
        page.heard = { if $0["n"] as? String == "enough" { enough.fulfill(); page.heard = nil } }
        _ = try await web.evaluateJavaScript("v.addEventListener('ended', () => { window.over = true; }); app.answer('\(id)', true, { from: 20, to: 30 }); 0")
        await fulfillment(of: [enough], timeout: 30)
        let came = try await web.evaluateJavaScript("came") as? [Int] ?? []
        XCTAssertTrue(Set(10...14).isSubset(of: came), "\(came)")
        XCTAssertLessThan(came.count, 25, "\(came)")
        let over = try await web.evaluateJavaScript("!!window.over") as? Bool
        XCTAssertEqual(over, false)
    }

    /// Of a very long one, from ten minutes before where it is.
    func testALongOneBeginsNearby() async throws {
        let player = Self.slowPlayer(parts: 4000).replacingOccurrences(of: "await put(0);", with: "await put(0); v.currentTime = 5000;")
        let (_, _, last, _) = try await watch(player) { _, _, state in (state["r"] as? [Double])?.first ?? 0 > 0 }
        XCTAssertEqual((last["r"] as? [Double])?.first ?? 0, 4400, accuracy: 20)
    }

    /// The page cannot give the beginning any more: its player goes to the earliest it has, and that is where it begins.
    func testTheEarliestThereIs() async throws {
        let player = Self.slowPlayer(parts: 40, off: Array(0..<12)).replacingOccurrences(of: "await put(0);", with: "await put(0); v.addEventListener('seeking', () => { if (v.currentTime < 24) v.currentTime = 24; }); v.currentTime = 50;")
        let (_, came, last, _) = try await watch(player) { _, _, state in state["ended"] as? Bool == true }
        XCTAssertEqual(came.min(), 12, "\(came)")
        XCTAssertEqual((last["m"] as? [Any])?.count, 0)
    }

    /// "No", and later yes: the page goes on with the real one meanwhile, and all of it is there in the end.
    func testWatchedRefusedAndTaken() async throws {
        // Without its sound it may begin by itself.
        let (web, page) = try await open(Self.watched.replacingOccurrences(of: "v.play()", with: "v.muted = true; v.play()"), plays: true)
        let first = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["q"] as? String)
        let waits = try await web.evaluateJavaScript("v.paused") as? Bool
        XCTAssertEqual(waits, true, "stopped while the user reads")
        _ = try await web.evaluateJavaScript("full.answer('\(first)', false); 0")
        let state = try await web.evaluateJavaScript("[v.paused, ms.readyState].join()") as? String
        XCTAssertEqual(state, "false,open")
        try await Task.sleep(for: .seconds(1))
        let asked = expectation(description: "asked again"), ended = expectation(description: "ended")
        page.heard = { if $0["k"] as? String == "ask" { asked.fulfill(); page.heard = nil } }
        _ = try await web.evaluateJavaScript("v.webkitEnterFullscreen(); 0")
        await fulfillment(of: [asked], timeout: 10)
        let id = try XCTUnwrap(page.messages.last { $0["k"] as? String == "ask" }?["s"] as? String)
        page.heard = { if $0["k"] as? String == "state", $0["ended"] as? Bool == true { ended.fulfill(); page.heard = nil } }
        _ = try await web.evaluateJavaScript("app.answer('\(id)', true); 0")
        await fulfillment(of: [ended], timeout: 30)
        let numbers = try await pictures(page)
        XCTAssertEqual(numbers, Array(0..<300))
    }

    /// The page goes on where the user left off last time: the beginning is loaded too.
    func testThePartBeforeTheStart() async throws {
        let numbers = try await pictures(try await record(start: 7).page)
        XCTAssertEqual(numbers, Array(0..<300))
    }

    /// The page's player begins, and what `react` does with it goes on until it says that is all.
    private func watch(_ player: String, seconds: Double = 40, options: String = "null", _ react: @escaping (WKWebView, String, [String: Any]) -> Bool) async throws -> (web: WKWebView, came: [Int], last: [String: Any], page: Page) {
        let (web, page) = try await open(player), id = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["s"] as? String)
        let done = expectation(description: "done")
        var last: [String: Any] = [:], isDone = false
        page.heard = { message in
            guard message["k"] as? String == "state", !isDone else { return }
            last = message
            if react(web, id, message) { isDone = true; done.fulfill() }
        }
        _ = try await web.evaluateJavaScript("app.answer('\(id)', true, \(options)); 0")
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
        XCTAssertLessThan(first[20] ?? .max, first[12] ?? 0, "\(came)")
        XCTAssertLessThan(first[10] ?? .max, first[29] ?? 0, "\(came)")
        XCTAssertLessThan(first[19] ?? .max, first[29] ?? 0, "what follows comes before the end: \(came)")
        XCTAssertLessThan(first[29] ?? .max, first[9] ?? 0, "what was left out comes last: \(came)")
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
        let (_, came, last, _) = try await watch(Self.slowPlayer(parts: 50, live: "{ start: 80, window: [0, 135] }"), options: "{ from: 70 }") { web, id, state in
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
        XCTAssertLessThan(first[25] ?? .max, first[49] ?? 0, "\(came)")
    }

    /// One that only gives itself a length (YouTube) can be looked back in all the same: from where the part begins.
    func testGoesBackInABroadcastWithALength() async throws {
        let (_, came, last, _) = try await watch(Self.slowPlayer(parts: 75, live: "{ start: 90, grows: true }"), options: "{ from: 60 }") { $2["ended"] as? Bool == true }
        XCTAssertEqual(Set(came), Set(30..<75), "\(came)")
        XCTAssertEqual((last["m"] as? [Any])?.count, 0, "\(last)")
    }

    /// Its past is gone: the recording gives up on it soon, and stays with what is new.
    func testABroadcastWithoutItsPast() async throws {
        let (_, came, last, _) = try await watch(Self.slowPlayer(parts: 75, off: Array(20..<40), live: "{ start: 90, grows: true }"), options: "{ from: 60 }") { $2["ended"] as? Bool == true }
        XCTAssertTrue(Set(45..<75).isSubset(of: came), "\(came)")
        XCTAssertEqual((last["m"] as? [Any])?.count, 0, "\(last)")
    }

    /// The page puts its player back at once, whatever is asked for (YouTube, where the channel forbids looking back):
    /// asked for it again and again, it would begin anew.
    func testABroadcastThatStaysAtItsEdge() async throws {
        let (web, came, last, _) = try await watch(Self.slowPlayer(parts: 75, live: "{ start: 90, grows: true, edge: true }"), options: "{ from: 60 }") { $2["ended"] as? Bool == true }
        XCTAssertEqual(Set(came), Set(45..<75), "\(came)")
        XCTAssertEqual((last["m"] as? [Any])?.count, 0, "\(last)")
        let tries = try await web.evaluateJavaScript("tries") as? Int
        XCTAssertTrue((1...3).contains(tries ?? 0), "\(String(describing: tries))")
    }

    /// One nobody can look back in: what is new never waits, whatever is asked for.
    func testStaysWithABroadcast() async throws {
        var asked = false
        let (_, came, last, _) = try await watch(Self.slowPlayer(parts: 75, live: "{ start: 90, grows: true }"), options: "{ from: 90 }") { web, id, state in
            if !asked, state["live"] as? Bool == true { asked = true; web.evaluateJavaScript("app.want('\(id)', [[60, 70]])") { _, _ in } }
            return state["ended"] as? Bool == true
        }
        XCTAssertTrue(asked)
        XCTAssertEqual(came, Array(45..<75))
        XCTAssertEqual((last["m"] as? [Any])?.count, 0, "\(last)")
    }

    /// "Cancel": the app hears nothing of it, and is not asked again on this page. (That the real media source
    /// then plays needs a page on screen: checked in the simulator.)
    /// What a site does for the system's controls (YouTube, for one): they may pause it, and it says that it plays.
    private static func withControls(_ player: String) -> String {
        player.replacingOccurrences(of: "v.play().catch(() => {});", with: """
        const calls = [], system = navigator.mediaSession;
        system.setActionHandler('pause', () => { calls.push('pause'); v.pause(); });
        system.setActionHandler('play', () => { calls.push('play'); v.play(); });
        for (const n of ['play', 'playing']) v.addEventListener(n, () => { system.playbackState = 'playing'; });
        v.addEventListener('pause', () => { system.playbackState = 'paused'; });
        v.play().catch(() => {});
        """)
    }

    /// Another sound begins, the app's own player for one. WebKit then has the page's controls pause it: a recording
    /// makes no sound and goes on. (`setAllMediaPlaybackSuspended` is the same to WebKit as an interrupted audio session.)
    func testAnotherSoundDoesNotStopIt() async throws {
        var interrupted = false
        let (web, _, _, page) = try await watch(Self.withControls(Self.slowPlayer(parts: 15))) { web, event, body in
            if !interrupted, (body["h"] as? Double ?? 0) > 6 {
                interrupted = true
                web.setAllMediaPlaybackSuspended(true)
            }
            return body["ended"] as? Bool == true
        }
        XCTAssertTrue(interrupted)
        XCTAssertFalse(page.messages.contains { $0["n"] as? String == "pause" }, "it was paused")
        let calls = try await web.evaluateJavaScript("calls.join()") as? String
        XCTAssertEqual(calls, "")
    }

    /// Paused in the page, whoever did it, twice: it stops, and goes on by itself. The page's player is told, not only its
    /// element: this one loads nothing while it is paused.
    func testGoesOnAfterAPause() async throws {
        let player = Self.withControls(Self.slowPlayer(parts: 15)).replacingOccurrences(of: "await wait(100);", with: "await wait(100); if (v.paused) continue;")
        var stops = 0
        let (web, came, last, _) = try await watch(player) { web, _, body in
            if stops < 2, (body["h"] as? Double ?? 0) > Double(6 + stops * 8) {
                stops += 1
                web.evaluateJavaScript("v.pause()") { _, _ in }
            }
            return body["ended"] as? Bool == true
        }
        XCTAssertEqual(stops, 2)
        XCTAssertEqual(Set(came), Set(0..<15))
        XCTAssertEqual((last["m"] as? [Any])?.count, 0)
        let calls = try await web.evaluateJavaScript("calls.join()") as? String
        XCTAssertEqual(calls, "play,play")
    }

    /// Runs `code` once some of it is there, and says after three seconds whether the video stands still.
    private func isStill(after code: String, then: String? = nil) async throws -> (still: Bool, web: WKWebView) {
        var done = false
        let (web, _, _, _) = try await watch(Self.slowPlayer(parts: 30)) { web, _, body in
            guard !done, (body["h"] as? Double ?? 0) > 6 else { return done }
            done = true
            return true
        }
        _ = try await web.evaluateJavaScript(code + "; 0")
        try await Task.sleep(for: .seconds(1.5))
        if let then { _ = try await web.evaluateJavaScript(then + "; 0") }
        let before = try await web.evaluateJavaScript("v.currentTime") as? Double
        try await Task.sleep(for: .seconds(2.5))
        let after = try await web.evaluateJavaScript("v.currentTime") as? Double
        return (before == after, web)
    }

    /// The user paused the task, before or after the page did.
    func testStaysPausedForTheUser() async throws {
        let (still, web) = try await isStill(after: "app.pause()")
        XCTAssertTrue(still)
        _ = try await web.evaluateJavaScript("app.play(); 0")
        let paused = try await web.evaluateJavaScript("v.paused") as? Bool
        XCTAssertEqual(paused, false, "the task goes on, and so does the video")
    }

    func testStaysPausedWhenThePageWasFirst() async throws {
        let (still, _) = try await isStill(after: "v.pause(); app.pause()")
        XCTAssertTrue(still)
    }

    /// The page has gone on to another video: the one before stays as it is, also when the other one stops.
    func testLeavesTheOneBeforeAlone() async throws {
        let other = "v.pause(); window.w = document.createElement('video'); w.disableRemotePlayback = true; w.src = URL.createObjectURL(new MS()); w.play().catch(() => {})"
        let (still, web) = try await isStill(after: other, then: "w.pause()")
        XCTAssertTrue(still)
        let state = try await web.evaluateJavaScript("[v.paused, w.paused].join()") as? String
        XCTAssertEqual(state, "true,false")
    }

    func testRefused() async throws {
        let (web, page) = try await open()
        let id = try XCTUnwrap(page.messages.first { $0["k"] as? String == "ask" }?["s"] as? String)
        _ = try await web.evaluateJavaScript("app.answer('\(id)', false); 0")
        let again = "const w = document.createElement('video'), m = new MS(); w.src = URL.createObjectURL(m); document.body.append(w); 0"
        _ = try await web.evaluateJavaScript(again)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(page.messages.compactMap { $0["k"] as? String }, ["ask"])
    }

    /// Only a part is wanted: the finished film begins at a whole picture before it, at 0, and ends where it does.
    func testTheFilmIsCutToThePart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cut-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = RecordedFile(folder.appendingPathComponent("1.mp4"))
        file.open(buffer: 0, type: "video/mp4")
        for part in try await MediaRecordingTests().media().low { file.append(part, buffer: 0) }
        file.keep(from: 5, to: 8)
        let done = try await file.finish(), numbers = try await MediaRecordingTests.pictures(file.url).map(\.number)
        XCTAssertEqual(numbers.last, 199)
        XCTAssertTrue((100...125).contains(numbers.first ?? -1), "\(numbers.first ?? -1)")
        XCTAssertEqual(numbers, Array(numbers[0]...199))
        XCTAssertEqual(done.seconds, Double(numbers.count) / 25, accuracy: 0.05)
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
