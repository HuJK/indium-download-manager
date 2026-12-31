import CWebKitGTK
import DMCore
import DMRuntime
import DMSniff
@testable import DMSockets
import DMTestSupport
@testable import DMWebKitGTK
import DMWeb
import Foundation
import FoundationNetworking
import Glibc
import XCTest

/// What WebKitGTK does not do by itself.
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

    private var folder: URL!, engine: WebKitGTKEngine!, server: TestHTTPServer!
    private let ear = Ear()

    override func setUp() async throws {
        WebPortTests.gtk
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("web-\(UUID().uuidString)", isDirectory: true)
        let helper = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_WEB_PROCESS"], "INDIUM_WEB_PROCESS")
        engine = WebKitGTKEngine(.init(data: folder.appendingPathComponent("data"), cache: folder.appendingPathComponent("cache"), helper: URL(fileURLWithPath: helper)))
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

    private func wait(_ what: String, seconds: Double = 8, _ done: @MainActor () -> Bool) async throws {
        for _ in 0..<Int(seconds * 50) {
            if done() { return }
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
            do { try await wait(wanted, seconds: 3) { !self.ear.asked.isEmpty } } catch { XCTFail("\(error)", line: line) }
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
        try await goes("far.src = 'http://localhost:' + location.port + '/far'", "/far frame")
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
        (page as! WebKitGTKPage).killForTests()
        try await wait("its death") { self.ear.deaths == 1 }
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

    /// WebKit may make the folder anew, seconds after the page was closed.
    func testRemovedDataStaysAway() async throws {
        let id = UUID(), page = engine.makePage(engine.profile(id), BrowserPageOptions()), data = folder.appendingPathComponent("data"), cache = folder.appendingPathComponent("cache")
        func left() -> [String] { [data, cache].flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] }.sorted() }
        page.delegate = ear
        page.load(URL(string: server.baseURL + "/near")!)
        try await wait("/near") { self.ear.ended > 0 }
        let name = id.uuidString.lowercased()
        XCTAssertEqual(left(), [name, name])
        page.close()
        await engine.removeProfile(id)
        XCTAssertEqual(left(), [name + ".gone"])
        for place in [data, cache] { try FileManager.default.createDirectory(at: place.appendingPathComponent(name + "/localstorage"), withIntermediateDirectories: true) }
        try await wait("the end of them", seconds: 25) { left().isEmpty }
    }

    /// The app was quit before that.
    func testRemovedDataGoesAtTheNextStart() async throws {
        let data = folder.appendingPathComponent("again/data"), cache = folder.appendingPathComponent("again/cache"), names = [UUID().uuidString.lowercased(), "kept"]
        for place in [data, cache] {
            for name in names { try FileManager.default.createDirectory(at: place.appendingPathComponent("\(name)/localstorage"), withIntermediateDirectories: true) }
        }
        try Data().write(to: data.appendingPathComponent(names[0] + ".gone"))
        let second = WebKitGTKEngine(.init(data: data, cache: cache, helper: folder))
        try await wait("the folders") { [data, cache].allSatisfy { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) == ["kept"] } }
        _ = second
    }

    /// A page's process has nothing of the app's: with a connection of its own it would be on the network, and the other end would never
    /// hear that the app has closed it.
    func testPagesHaveNothingOfTheApps() async throws {
        let (client, mine) = (socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0), Glibc.open(folder.path + ".ours", O_CREAT | O_RDWR, 0o600))
        defer { [client, mine].forEach { close($0) }; unlink(folder.path + ".ours") }
        XCTAssertEqual([fcntl(client, F_GETFD), fcntl(mine, F_GETFD)], [0, 0], "they would be handed over")
        func link(_ path: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path) }
        let ours = Set([client, mine].compactMap { link("/proc/self/fd/\($0)") }), me = "\(ProcessInfo.processInfo.processIdentifier)"
        XCTAssertEqual(ours.count, 2)
        let page = try await open("/")
        defer { page.close() }
        var seen = 0
        for process in try FileManager.default.contentsOfDirectory(atPath: "/proc") where Int(process) != nil && process != me {
            guard let open = try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(process)/fd") else { continue }
            let name = (try? String(contentsOfFile: "/proc/\(process)/comm", encoding: .utf8)) ?? ""
            if name.hasPrefix("WebKit") { seen += 1 }
            XCTAssertEqual(open.compactMap { link("/proc/\(process)/fd/\($0)") }.filter(ours.contains), [], name)
        }
        XCTAssertGreaterThan(seen, 0)
    }

    /// What the page does not use of the keys WebKit hands on to the window, which had them before: a shortcut would count twice, and
    /// Ctrl as held if it came back after it was let go.
    func testKeysCountOnce() async throws {
        final class Heard: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            var all: [String] { lock.withLock { lines } }
            func add(_ line: String) { lock.withLock { lines.append(line) } }
        }
        let page = try await open("/keys"), id = try XCTUnwrap((page as? WebKitGTKPage)?.id), heard = Heard()
        _ = try await page.call("window.seen = []; onkeydown = (event) => seen.push(event.key); return 0", [:], in: .page, frame: nil)
        nonisolated(unsafe) var window: UnsafeMutablePointer<GtkWidget>?
        func press(_ keys: [(down: Bool, value: Int32, code: UInt16, state: UInt32)]) {
            Gtk.run {
                for key in keys {
                    let event = gdk_event_new(key.down ? GDK_KEY_PRESS : GDK_KEY_RELEASE)!
                    event.pointee.key.window = gtk_widget_get_window(window)
                    g_object_ref(UnsafeMutableRawPointer(event.pointee.key.window))
                    event.pointee.key.time = UInt32(truncatingIfNeeded: Int(ProcessInfo.processInfo.systemUptime * 1000))
                    (event.pointee.key.keyval, event.pointee.key.hardware_keycode, event.pointee.key.state) = (guint(key.value), key.code, GdkModifierType(rawValue: key.state).rawValue)
                    gdk_event_set_device(event, gdk_seat_get_keyboard(gdk_display_get_default_seat(gdk_display_get_default())))
                    gtk_main_do_event(event)
                    gdk_event_free(event)
                }
            }
        }
        Gtk.run {
            window = gtk_window_new(GTK_WINDOW_TOPLEVEL)
            let frame = PageCore.show(id)!.assumingMemoryBound(to: GtkWidget.self)
            let hears: @convention(c) (gpointer, UnsafeMutablePointer<GdkEventKey>, gpointer) -> gboolean = { _, event, heard in
                Unmanaged<Heard>.fromOpaque(heard).takeUnretainedValue().add((event.pointee.type == GDK_KEY_PRESS ? "down " : "up ") + String(cString: gdk_keyval_name(event.pointee.keyval)))
                // The screens' library keeps what its input method takes: each key that writes something.
                return event.pointee.keyval == guint(GDK_KEY_y) ? 1 : 0
            }
            for signal in ["key-press-event", "key-release-event"] { Gtk.connect(window!, signal, heard, unsafeBitCast(hears, to: Gtk.Handler.self)) }
            gtk_container_add(UnsafeMutableRawPointer(window!).assumingMemoryBound(to: GtkContainer.self), frame)
            gtk_widget_show_all(window)
            gtk_widget_grab_focus(gtk_bin_get_child(UnsafeMutableRawPointer(frame).assumingMemoryBound(to: GtkBin.self)))
        }
        // Let go before the page has said anything.
        press([(true, GDK_KEY_Control_L, 37, 0), (true, GDK_KEY_t, 28, 4), (false, GDK_KEY_t, 28, 4), (false, GDK_KEY_Control_L, 37, 4)])
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(heard.all, ["down Control_L", "down t", "up t", "up Control_L"])
        // The page hears each once, also the one after those that came back.
        press([(true, GDK_KEY_x, 53, 0), (false, GDK_KEY_x, 53, 0)])
        try await Task.sleep(nanoseconds: 500_000_000)
        let seen = try await page.call("return seen.join(' ')", [:], in: .page, frame: nil)
        XCTAssertEqual(seen, "Control t x")
        XCTAssertEqual(heard.all.suffix(2), ["down x", "up x"])
        // One that the window keeps is still for the page, but not while a field of the window is written in.
        func type(_ value: Int32, _ code: UInt16) async throws {
            press([(true, value, code, 0), (false, value, code, 0)])
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try await type(GDK_KEY_y, 29)
        Gtk.run { PageCore.keys(id, false) }
        try await type(GDK_KEY_z, 52)
        try await type(GDK_KEY_y, 29)
        Gtk.run { PageCore.keys(id, true) }
        try await type(GDK_KEY_w, 25)
        let rest = try await page.call("return seen.join(' ')", [:], in: .page, frame: nil)
        XCTAssertEqual(rest, "Control t x y w")
        withExtendedLifetime(heard) { page.close() }
        Gtk.run { gtk_widget_destroy(window) }
        try await Task.sleep(nanoseconds: 100_000_000)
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
        let engine = engine!, handler = Handler(), key = SocketProxyKey(introduce: { host, leaf in await engine.accept(leaf, for: host) })
        let proxy = WebProxyServer(network: Detour(SocketProxyNetwork(key: key)), credential: WebProxyCredential(), handler: handler)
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
}
