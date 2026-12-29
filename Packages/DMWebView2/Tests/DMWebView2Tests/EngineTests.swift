import DMCore
import DMRuntime
import DMSniff
@testable import DMSockets
import DMTestSupport
import DMWeb
@testable import DMWebView2
import Foundation
import FoundationNetworking
import WinSDK
import XCTest

/// What the engine does not do by itself. (Mostly the same as WebKitGTK's.)
@MainActor
final class EngineTests: XCTestCase {
    private final class Ear: BrowserPageDelegate {
        var asked: [String] = [], ended = 0, deaths = 0, failures: [WebFailure] = [], downloads = 0
        var answers: (WebNavigation) -> WebNavigationAnswer = { _ in .allowHere }
        func page(_ page: any BrowserPage, decide navigation: WebNavigation) async -> WebNavigationAnswer {
            asked.append("\(navigation.request.url?.path ?? "") \(navigation.target)\(navigation.isDownload ? " download" : "")")
            return answers(navigation)
        }
        func pageFinished(_ page: any BrowserPage) { ended += 1 }
        func page(_ page: any BrowserPage, failed: WebFailure) { failures.append(failed) }
        func pageDied(_ page: any BrowserPage) { deaths += 1 }
        func page(_ page: any BrowserPage, began download: any PageDownload) {
            downloads += 1
            download.cancel()
        }
    }

    /// Every host is this computer: a proxy is not asked for the names that are its own.
    private final class Detour: WebProxyNetwork {
        private let inner: SocketProxyNetwork
        init(_ inner: SocketProxyNetwork) { self.inner = inner }
        func listen(_ accept: @escaping @Sendable (any WebProxyLink) -> Void, failed: @escaping @Sendable () -> Void) async throws -> any WebProxyListener { try await inner.listen(accept, failed: failed) }
        func endTLS(of stream: WebProxyStream, host: String) async throws -> any WebProxyLink { try await inner.endTLS(of: stream, host: host) }
        func link(to host: String, port: UInt16, tls: WebProxyTLS?, patience: Int?) -> any WebProxyLink { inner.link(to: "127.0.0.1", port: port, tls: tls, patience: patience) }
        func isOwn(_ leaf: Data) -> Bool { inner.isOwn(leaf) }
        func decoder(_ coding: String) -> (any WebProxyContentDecoding)? { inner.decoder(coding) }
        func failure(of error: any Error) -> URLError.Code { inner.failure(of: error) }
    }

    private var folder: URL!, engine: WebView2Engine!, server: TestHTTPServer!, key: SocketProxyKey!
    private let ear = Ear()

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("web-\(UUID().uuidString)", isDirectory: true)
        key = SocketProxyKey()
        engine = WebPortTests.engine(folder, key)
        server = try TestHTTPServer { request in
            let port = request.headers["host"]?.split(separator: ":").last ?? ""
            let bodies = [
                "/": "<title>Main</title><iframe id=near src=/near></iframe><iframe id=far src=http://localhost:\(port)/far></iframe>",
                "/near": "<title>Near</title><a id=in href=/in-near>x</a><a id=out target=_top href=/from-near>x</a>",
                "/far": "<title>Far</title><script>onmessage = (e) => { location = '/far-self'; }</script>",
                "/redirect-page": "<title>R</title><meta http-equiv=refresh content='0;url=/refreshed'>",
            ]
            if request.path == "/refresh-header" { return .init(headers: [("Content-Type", "text/html"), ("Refresh", "0;url=/after-header")], body: Data("<title>/refresh-header</title>".utf8)) }
            if request.path == "/moved" { return .init(status: 302, headers: [("Location", "/arrived")]) }
            return .init(headers: [("Content-Type", "text/html")], body: Data(("<!doctype html>" + (bodies[request.path] ?? "<title>\(request.path)</title>")).utf8))
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// (A browser that starts writes hundreds of files, which takes half a minute while the computer builds something.)
    private func wait(_ what: String, seconds: Double = 60, _ done: @MainActor () -> Bool) async throws {
        for _ in 0..<Int(seconds * 50) {
            if done() { return }
            // It could not even begin.
            if ear.asked.isEmpty, let failure = ear.failures.first { throw JSHostError("Error", "\(what): \(failure.message)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw JSHostError("Error", "waited in vain for \(what); asked: \(ear.asked)")
    }

    private func open(_ path: String = "/") async throws -> any BrowserPage {
        let page = engine.makePage(engine.profile(UUID()), BrowserPageOptions())
        page.delegate = ear
        page.load(URL(string: server.baseURL + path)!)
        try await wait(path) { self.ear.ended > 0 }
        return page
    }

    /// Whose a navigation is: the engine does not say, and the app's rules for a whole page are others than for a frame.
    func testWhoseNavigation() async throws {
        let page = try await open()
        XCTAssertEqual(ear.asked.sorted(), ["/ main", "/far frame", "/near frame"])
        func goes(_ script: String, _ wanted: String, line: UInt = #line) async throws {
            ear.asked = []
            page.run(script, in: .page, frame: nil)
            do { try await wait(wanted, seconds: 15) { !self.ear.asked.isEmpty } } catch { XCTFail("\(error)", line: line) }
            XCTAssertEqual(ear.asked.first, wanted, line: line)
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        // Stays where it is, so that each begins from the same page.
        ear.answers = { ["/in-near", "/set-near", "/set-far", "/new", "/moved", "/arrived", "/far", "/far-self"].contains($0.request.url!.path) ? .allowHere : .cancel }
        try await goes("near.contentDocument.getElementById('out').click()", "/from-near main")
        try await goes("location = '/by-itself'", "/by-itself main")
        try await goes("history.pushState({}, '', '/pushed'); location = '/after-push'", "/after-push main")
        try await goes("{ const a = document.createElement('a'); a.href = '/link'; document.body.append(a); a.click() }", "/link main")
        try await goes("near.contentDocument.getElementById('in').click()", "/in-near frame")
        try await goes("near.contentWindow.location = '/set-near'", "/set-near frame")
        try await goes("far.contentWindow.location = '/set-far'", "/set-far frame")
        try await goes("far.onload = () => { document.title = 'far is there' }; far.src = 'http://localhost:' + location.port + '/far'", "/far frame")
        try await wait("what listens in it") { page.title == "far is there" }
        try await goes("far.contentWindow.postMessage('', '*')", "/far-self frame")
        try await goes("const f = document.createElement('iframe'); f.src = '/new'; document.body.append(f)", "/new frame")
        try await goes("const box = document.createElement('div'); document.body.append(box); const g = document.createElement('iframe'); g.src = '/new'; box.attachShadow({ mode: 'closed' }).append(g)", "/new frame")
        try await goes("near.contentWindow.location = '/moved'", "/moved frame")
        XCTAssertEqual(ear.asked, ["/moved frame", "/arrived frame"])
        try await goes("const form = document.createElement('form'); form.method = 'post'; form.action = '/posted'; document.body.append(form); form.submit()", "/posted main")
        try await goes("location = 'magnet:?xt=1'", " main")
        try await goes("const m = document.createElement('meta'); m.httpEquiv = 'refresh'; m.content = '0;url=/refreshed'; document.head.append(m)", "/refreshed main")
        page.close()
    }

    /// A page that a header sends on: nothing in it tells, and the first guess is a frame. The app still decides about the page.
    func testGuessedNavigation() async throws {
        let page = try await open()
        ear.answers = { if case .frame = $0.target { .allowHere } else { $0.request.url?.path == "/refresh-header" ? .allowHere : .cancel } }
        ear.asked = []
        page.load(URL(string: server.baseURL + "/refresh-header")!)
        try await wait("the page after it") { self.ear.asked.contains { $0.hasPrefix("/after-header") } }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(ear.asked.last, "/after-header main")
        XCTAssertEqual(page.title, "/refresh-header")
        page.close()
    }

    func testDownloadLinks() async throws {
        let page = try await open()
        let click = "{ const a = document.createElement('a'); a.href = '/kept.bin'; a.download = 'x'; a.click() }"
        ear.asked = []
        ear.answers = { $0.isDownload ? .download : .allowHere }
        page.run(click, in: .page, frame: nil)
        try await wait("the download") { self.ear.downloads == 1 }
        ear.answers = { $0.isDownload ? .cancel : .allowHere }
        page.run(click, in: .page, frame: nil)
        try await wait("the question") { self.ear.asked.count == 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(ear.asked, ["/kept.bin main download", "/kept.bin main download"])
        XCTAssertEqual(ear.downloads, 1)
        // The app wants to see it.
        ear.answers = { _ in .allowHere }
        page.run(click, in: .page, frame: nil)
        try await wait("the page") { page.title == "/kept.bin" }
        XCTAssertEqual(ear.downloads, 1)
        page.close()
    }

    /// Listeners in the page's own world, one that comes late, and a frame of another site.
    func testMessages() async throws {
        let page = engine.makePage(engine.profile(UUID()), BrowserPageOptions())
        page.delegate = ear
        var heard: [String] = []
        let world = WebWorld.named("late")
        page.content.listen("own", in: .page) { _, message in heard.append("\(message.frame.host) \(message.frame.isMain) \(JSHostValue(any: message.body)?.jsonString ?? "?")") }
        page.content.setScripts([WebScript("window.webkit.messageHandlers.own.postMessage({ list: [1, 'a', null, true], none: undefined })", atEnd: true, in: .page)])
        page.load(URL(string: server.baseURL)!)
        try await wait("three frames") { heard.count == 3 }
        XCTAssertEqual(Set(heard.map { $0.split(separator: " ").prefix(2).joined(separator: " ") }), ["127.0.0.1 true", "127.0.0.1 false", "localhost false"])
        XCTAssertTrue(heard.allSatisfy { $0.contains(#""list":[1,"a",null,true]"#) && !$0.contains("none") }, "\(heard)")
        page.content.answer("late", in: world) { _, message, reply in reply(["was": message.body], nil) }
        let answer = try await page.call("return await window.webkit.messageHandlers.late.postMessage('x')", [:], in: world, frame: nil)
        XCTAssertEqual(answer, ["was": "x"])
        page.content.silence()
        let silent = try await page.call("return await window.webkit.messageHandlers.late.postMessage('x').catch((error) => error.message)", [:], in: world, frame: nil)
        XCTAssertEqual(silent, "nobody listens")
        page.close()
    }

    /// The answer to a question may come just when somebody begins to wait for it.
    func testAnAnswerThatComesAtOnce() async throws {
        let all = 20_000
        var heard = 0
        for _ in 0..<all {
            let answer = Web.Answer()
            Task { if try await answer.value() == true { heard += 1 } }
            Task { answer.end(.success(true)) }
            await Task.yield()
        }
        for _ in 0..<100 where heard < all { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(heard, all)
    }

    /// What was asked of a frame that goes away comes to an end, and so does what was asked of a dead process.
    func testGoneFramesAndProcesses() async throws {
        let page = engine.makePage(engine.profile(UUID()), BrowserPageOptions()), world = WebWorld.named("frames")
        page.delegate = ear
        var frames: [String: PageFrame] = [:]
        page.content.listen("here", in: world) { _, message in frames[message.frame.url?.path ?? ""] = message.frame }
        page.content.setScripts([WebScript("window.webkit.messageHandlers.here.postMessage('')", atEnd: true, in: world)])
        page.load(URL(string: server.baseURL)!)
        try await wait("the frames") { frames.count == 3 && self.ear.ended > 0 }
        let near = try XCTUnwrap(frames["/near"]), far = try XCTUnwrap(frames["/far"])
        let title = try await page.call("return document.title + n", ["n": 1], in: world, frame: far)
        XCTAssertEqual(title, "Far1")
        for body in ["return (", "throw new TypeError('no')", "return await Promise.reject(3)"] {
            do {
                _ = try await page.call(body, [:], in: world, frame: near)
                XCTFail(body)
            } catch {}
        }
        async let never = page.call("await new Promise(() => {})", [:], in: world, frame: near)
        try await Task.sleep(nanoseconds: 200_000_000)
        page.run("document.getElementById('near').contentWindow.location = '/elsewhere'", in: .page, frame: nil)
        do {
            _ = try await never
            XCTFail("it came to an end by itself")
        } catch let error as JSHostError { XCTAssertEqual(error.message, "the page is closed") }

        async let dies = page.call("await new Promise(() => {})", [:], in: world, frame: far)
        try await Task.sleep(nanoseconds: 200_000_000)
        (page as! WebView2Page).killForTests()
        try await wait("its death", seconds: 25) { self.ear.deaths == 1 }
        do {
            _ = try await dies
            XCTFail("it came to an end by itself")
        } catch {}
        // Another process, which knows the same.
        frames = [:]
        page.load(URL(string: server.baseURL)!)
        try await wait("the frames again") { frames.count == 3 }
        page.close()
    }

    /// The engine has the codecs that films mostly have, and plays them unseen. (guests.sh brings the film.)
    func testFilm() async throws {
        let guests = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_GUESTS"], "INDIUM_GUESTS"), film = try Data(contentsOf: URL(fileURLWithPath: guests).appendingPathComponent("film.mp4"))
        let films = try TestHTTPServer { request in
            request.path == "/film" ? .init(headers: [("Content-Type", "video/mp4")], body: film) : .init(headers: [("Content-Type", "text/html")], body: Data("<title>Film</title><video src=/film autoplay></video>".utf8))
        }
        let page = engine.makePage(engine.profile(UUID()), BrowserPageOptions())
        page.delegate = ear
        page.load(URL(string: films.baseURL + "/")!)
        let time = "return document.querySelector('video').currentTime"
        var at = 0.0
        for _ in 0..<80 where at < 0.5 {
            try await Task.sleep(nanoseconds: 100_000_000)
            at = (try? await page.call(time, [:], in: .page, frame: nil).doubleValue) ?? 0
        }
        let error = try await page.call("return document.querySelector('video').error?.message ?? ''", [:], in: .page, frame: nil)
        XCTAssertGreaterThan(at, 0.5, error.stringValue ?? "")
        let plays = await page.isPlaying()
        XCTAssertTrue(plays)
        page.pausePlayback()
        try await Task.sleep(nanoseconds: 300_000_000)
        let stillPlays = await page.isPlaying()
        XCTAssertFalse(stillPlays)
        page.close()
    }

    /// The local proxy's own certificates are good for all that a page loads, and only for that.
    func testLocalProxy() async throws {
        final class Handler: WebProxyHandler {
            func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { nil }
            func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool { true }
            func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision { .pass }
        }
        let secure = try SocketListener({ link in
            Task {
                let stream = WebProxyStream(link: link)
                do {
                    try await (link as! SocketLink).endTLS(SocketProxyKey(), begun: Data())
                    while let head = try await stream.head() {
                        let isScript = head.target.contains("script"), port = head.fields.first { $0.name.lowercased() == "host" }?.value.split(separator: ":").last ?? ""
                        let body = isScript ? "window.reached = true" : "<!doctype html><title>Secure</title><script src='https://b.test:\(port)/script'></script>"
                        stream.write(Data("HTTP/1.1 200 OK\r\nContent-Type: text/\(isScript ? "javascript" : "html")\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8))
                    }
                } catch {}
                stream.close()
            }
        }, failed: {})
        let engine = engine!, handler = Handler()
        let proxy = WebProxyServer(network: Detour(SocketProxyNetwork(key: key!)), credential: WebProxyCredential(), handler: handler)
        try await proxy.start()
        // The proxy does not keep its handler.
        defer { withExtendedLifetime(handler) { proxy.stop() } }
        let (port, user, password) = proxy.address(uid: 1), profile = engine.profile(UUID())
        profile.route = .proxy(port: port, user: user, password: password)
        let page = engine.makePage(profile, BrowserPageOptions())
        page.delegate = ear
        page.load(URL(string: "https://a.test:\(secure.port)/")!)
        try await wait("the page") { self.ear.ended > 0 || !self.ear.failures.isEmpty }
        XCTAssertEqual(ear.failures.map(\.message), [])
        XCTAssertEqual(page.title, "Secure")
        XCTAssertTrue(page.isSecure)
        let reached = try await page.call("return window.reached === true", [:], in: .page, frame: nil)
        XCTAssertEqual(reached, true)
        // Without the proxy a certificate like that is nobody's.
        let other = engine.makePage(engine.profile(UUID()), BrowserPageOptions()), second = Ear()
        other.delegate = second
        other.load(URL(string: "https://127.0.0.1:\(secure.port)/")!)
        try await wait("the refusal") { !second.failures.isEmpty }
        XCTAssertEqual(second.failures.first?.code, .serverCertificateUntrusted)
        XCTAssertFalse(second.failures.first?.certificate?.isEmpty ?? true)
        page.close()
        other.close()
    }

    /// A shortcut of the window around the page, pressed there, held, and let go: the window hears it once. (With the messages a keyboard
    /// makes: there may be none.)
    func testAShortcutIsHeardOnce() async throws {
        let page = engine.makePage(engine.profile(UUID()), BrowserPageOptions())
        page.delegate = ear
        page.hide(size: CGSize(width: 800, height: 600))
        page.load(URL(string: server.baseURL + "/one")!)
        try await wait("the page") { self.ear.ended == 1 }
        var heard: [String] = []
        let before = WebView2Page.keyPressed
        WebView2Page.keyPressed = { heard.append($1) }
        defer { WebView2Page.keyPressed = before }

        for window in Self.windowsBelow() where window.name.hasPrefix("Chrome_") {
            let theirs = GetWindowThreadProcessId(window.handle, nil), ours = GetCurrentThreadId()
            AttachThreadInput(ours, theirs, true)
            defer { AttachThreadInput(ours, theirs, false) }
            var state = [UInt8](repeating: 0, count: 256)
            state[Int(VK_CONTROL)] = 0x80
            SetFocus(window.handle)
            SetKeyboardState(&state)
            let t = WPARAM(UInt8(ascii: "T"))
            PostMessageW(window.handle, UINT(WM_KEYDOWN), t, 0x0014_0001)
            for _ in 0..<2 { PostMessageW(window.handle, UINT(WM_KEYDOWN), t, 0x4014_0001) }
            PostMessageW(window.handle, UINT(WM_KEYUP), t, LPARAM(bitPattern: 0xC014_0001))
            try await Task.sleep(for: .milliseconds(500))
            state[Int(VK_CONTROL)] = 0
            SetKeyboardState(&state)
        }
        page.close()
        XCTAssertEqual(heard, ["newTab"])
    }

    /// A button is pressed on the page, and nobody says that it is let go: so it happens while the page takes the keyboard.
    func testAButtonIsLetGoThoughNobodySaysSo() async throws {
        let page = try await open("/one")
        defer { page.close() }
        try XCTSkipIf(Self.windowsBelow().contains { $0.name == "Chrome_RenderWidgetHostHWND" }, "no desktop: the page is a window of the engine's here, which gets the mouse by itself")
        _ = try await page.call("window.heard = []; for (const name of ['pointerdown', 'pointerup']) addEventListener(name, (event) => heard.push(name))", [:], in: .page, frame: nil)
        let id = try XCTUnwrap(page as? WebView2Page).id, window = try XCTUnwrap(WebView2Page.view(of: id)?.assumingMemoryBound(to: HWND__.self))
        defer { WebView2Page.leave(id) }
        SetWindowPos(window, nil, 50, 50, 400, 300, UINT(SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW))
        PostMessageW(window, UINT(WM_LBUTTONDOWN), WPARAM(MK_LBUTTON), 60 << 16 | 40)
        var heard = JSHostValue.null
        for _ in 0..<100 where heard != "pointerdown, pointerup" {
            try await Task.sleep(for: .milliseconds(50))
            heard = try await page.call("return heard.join(', ')", [:], in: .page, frame: nil)
        }
        XCTAssertEqual(heard, "pointerdown, pointerup")
        // It comes after all.
        PostMessageW(window, UINT(WM_LBUTTONUP), 0, 60 << 16 | 40)
        try await Task.sleep(for: .milliseconds(200))
        heard = try await page.call("return heard.join(', ')", [:], in: .page, frame: nil)
        XCTAssertEqual(heard, "pointerdown, pointerup")
        var info = GUITHREADINFO()
        info.cbSize = DWORD(MemoryLayout<GUITHREADINFO>.size)
        XCTAssertTrue(GetGUIThreadInfo(GetWindowThreadProcessId(window, nil), &info) && info.hwndCapture == nil, "it holds the mouse")
    }

    /// The mouse was on the page, and is somewhere else: what a page shows under it goes away.
    func testTheMouseLeaves() async throws {
        let page = try await open("/one")
        defer { page.close() }
        try XCTSkipIf(Self.windowsBelow().contains { $0.name == "Chrome_RenderWidgetHostHWND" }, "no desktop: the page is a window of the engine's here, which gets the mouse by itself")
        _ = try await page.call("window.heard = []; for (const name of ['mouseenter', 'mouseleave']) document.documentElement.addEventListener(name, () => heard.push(name))", [:], in: .page, frame: nil)
        let id = try XCTUnwrap(page as? WebView2Page).id, window = try XCTUnwrap(WebView2Page.view(of: id)?.assumingMemoryBound(to: HWND__.self))
        defer { WebView2Page.leave(id) }
        var mouse = POINT()
        GetCursorPos(&mouse)
        // Beside the real mouse.
        SetWindowPos(window, nil, mouse.x < 500 ? 600 : 0, 50, 400, 300, UINT(SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW))
        var heard = JSHostValue.null
        for _ in 0..<100 where heard != "mouseenter, mouseleave" {
            // (It leaves at once, and a page that gets both together says nothing of it.)
            PostMessageW(window, UINT(WM_MOUSEMOVE), 0, 60 << 16 | 40)
            try await Task.sleep(for: .milliseconds(50))
            heard = try await page.call("return heard.slice(0, 2).join(', ')", [:], in: .page, frame: nil)
        }
        XCTAssertEqual(heard, "mouseenter, mouseleave")
    }

    /// The engine's windows are in another process, below one of ours. (Not those of a browser that somebody uses here.)
    private static func windowsBelow() -> [(handle: HWND, name: String)] {
        final class Found { var all: [HWND] = [] }
        func list(_ enumerate: (@escaping WNDENUMPROC, LPARAM) -> Void) -> [HWND] {
            let found = Found()
            withExtendedLifetime(found) {
                enumerate({ window, to in
                    if let window { Unmanaged<Found>.fromOpaque(UnsafeRawPointer(bitPattern: Int(to))!).takeUnretainedValue().all.append(window) }
                    return true
                }, LPARAM(Int(bitPattern: Unmanaged.passUnretained(found).toOpaque())))
            }
            return found.all
        }
        let ours = list { EnumWindows($0, $1) }.filter { window in
            var process: DWORD = 0
            GetWindowThreadProcessId(window, &process)
            return process == GetCurrentProcessId()
        }
        return ours.flatMap { window in list { EnumChildWindows(window, $0, $1) } }.map { window in
            var room = [WCHAR](repeating: 0, count: 100)
            GetClassNameW(window, &room, 100)
            return (window, String(decodingCString: room, as: UTF16.self))
        }
    }
}
