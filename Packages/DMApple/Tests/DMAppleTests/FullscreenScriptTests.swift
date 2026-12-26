import WebKit
import XCTest

/// `DMApp/Core/Browser/FullscreenScript.js` in a real WebKit page: the app hears which video is about to go full screen and what
/// it plays, and the video waits. (That the system's own button is noticed needs an iPhone: checked in the simulator.)
@MainActor
final class FullscreenScriptTests: XCTestCase {
    private final class Ear: NSObject, WKScriptMessageHandler {
        var messages: [[String: Any]] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { messages.append(body) }
        }
    }

    private var ear = Ear()

    /// `went`: the videos WebKit was told to show full screen.
    private func open(asks: Bool = true) async throws -> WKWebView {
        ear = Ear()
        let configuration = WKWebViewConfiguration()
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.userContentController.add(ear, contentWorld: .page, name: "full")
        let real = "window.went = []; for (const n of ['webkitEnterFullscreen', 'webkitEnterFullScreen']) HTMLVideoElement.prototype[n] = function () { went.push(this.id); };"
        let script = MediaSourceScriptTests.text("FullscreenScript").replacingOccurrences(of: "__NAME__", with: "full")
            .replacingOccurrences(of: "__MEDIA__", with: "none").replacingOccurrences(of: "__ASKS__", with: "\(asks)")
        for source in [real, script] {
            configuration.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        }
        let web = WKWebView(frame: .init(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        web.loadHTMLString("<title>Two films</title><video id=a src='https://media.invalid/a/master.m3u8'></video><video id=b src='https://media.invalid/b.mp4'></video><video id=c></video>",
                           baseURL: URL(string: "https://page.invalid/")!)
        try await wait { try await web.evaluateJavaScript("!!window.c") as? Bool == true }
        return web
    }

    private func wait(_ done: () async throws -> Bool) async throws {
        for _ in 0..<100 where try await !done() { try await Task.sleep(for: .milliseconds(50)) }
    }
    private var asked: [[String: Any]] { ear.messages.filter { $0["k"] as? String == "ask" } }
    private func went(_ web: WKWebView) async throws -> [String] { try await web.evaluateJavaScript("went") as? [String] ?? [] }

    func testTellsWhichVideoAndWaits() async throws {
        let web = try await open()
        _ = try await web.evaluateJavaScript("b.webkitEnterFullscreen(); 0")
        try await wait { !asked.isEmpty }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?["src"] as? String, "https://media.invalid/b.mp4")
        XCTAssertEqual(asked.first?["title"] as? String, "Two films")
        // Again, and another one meanwhile: still the one question. The other one goes its way.
        _ = try await web.evaluateJavaScript("b.webkitEnterFullscreen(); a.webkitEnterFullscreen(); 0")
        var gone = try await went(web)
        XCTAssertEqual(gone, ["a"])
        let id = try XCTUnwrap(asked.first?["q"] as? String)
        _ = try await web.evaluateJavaScript("full.answer('\(id)', false); 0")
        gone = try await went(web)
        XCTAssertEqual(gone, ["a", "b"], "\"no\": as if nobody had asked")
        XCTAssertEqual(asked.count, 1)
    }

    /// Every time, and nothing goes full screen once there is a task.
    func testAsksAgain() async throws {
        let web = try await open()
        for n in 1...2 {
            _ = try await web.evaluateJavaScript("a.webkitEnterFullscreen(); 0")
            try await wait { asked.count == n }
            XCTAssertEqual(asked.count, n)
            let id = try XCTUnwrap(asked.last?["q"] as? String)
            _ = try await web.evaluateJavaScript("full.answer('\(id)', true); 0")
        }
        let gone = try await went(web)
        XCTAssertEqual(gone, [])
    }

    /// The page's own file: what kind it is comes along, for nothing in its address says so.
    func testAFileOfThePagesOwn() async throws {
        let web = try await open()
        _ = try await web.evaluateJavaScript("c.src = URL.createObjectURL(new Blob(['x'], { type: 'video/mp4' })); 0")
        _ = try await web.evaluateJavaScript("c.webkitEnterFullscreen(); 0")
        try await wait { !asked.isEmpty }
        XCTAssertTrue((asked.first?["src"] as? String)?.hasPrefix("blob:") == true)
        XCTAssertEqual(asked.first?["type"] as? String, "video/mp4")
    }

    /// Nothing to download, or nobody wants to be asked.
    func testGoesFullScreenAtOnce() async throws {
        var web = try await open()
        _ = try await web.evaluateJavaScript("c.srcObject = new MediaStream(); c.webkitEnterFullscreen(); 0")
        var gone = try await went(web)
        XCTAssertEqual(gone, ["c"])
        web = try await open(asks: false)
        _ = try await web.evaluateJavaScript("a.webkitEnterFullscreen(); 0")
        gone = try await went(web)
        XCTAssertEqual(gone, ["a"])
        XCTAssertEqual(asked.count, 0)
    }
}
