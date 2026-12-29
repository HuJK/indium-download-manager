import DMCore
import DMRuntime
import DMWeb
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What every web engine behind the port has to do, against a real page on this machine. WebKit's answers are the right ones:
/// another engine passes when its answers are the same.
@MainActor
public final class WebPortCases {
    private let engine: any WebEngine
    private let profile: any WebProfile
    private let server: TestHTTPServer
    private var base: String { server.baseURL }

    public init(_ engine: any WebEngine, profile: any WebProfile) throws {
        self.engine = engine
        self.profile = profile
        let count = Count()
        server = try TestHTTPServer { request in
            let html = [("Content-Type", "text/html; charset=utf-8")]
            func page(_ text: String) -> TestHTTPServer.Reply { .init(headers: html, body: Data("<!doctype html><meta charset=utf-8>\(text)".utf8)) }
            switch request.path {
            case "/": return page("<title>One</title><script>window.mine = window.early || 'none'</script><iframe src=/frame></iframe><a id=to href=/two>two</a>")
            case "/frame": return page("<title>Frame</title><script>window.inside = 7</script>")
            case "/two": return page("<title>Two</title>")
            case "/opener": return page("<title>Opener</title><button id=b onclick=\"window.other = window.open('/opened')\">x</button>")
            case "/opened": return page("<title>Opened</title><script>opener.reached = 'yes'</script>")
            case "/blob": return page("<title>Blob</title><a id=d download=made.txt>x</a><script>d.href = URL.createObjectURL(new Blob(['made here']))</script>")
            case "/file": return .init(headers: [("Content-Type", "application/octet-stream"), ("Content-Disposition", "attachment; filename=\"f.bin\"")], body: Data("12345".utf8))
            case "/cookies": return .init(headers: html + [("Set-Cookie", "seen=1; Path=/"), ("Set-Cookie", "hidden=2; Path=/; HttpOnly")], body: Data("<title>Cookies</title>".utf8))
            case "/who": return .init(headers: [("Content-Type", "text/plain"), ("Cache-Control", "no-store")], body: Data((request.headers["cookie"] ?? "").utf8))
            case "/counted": return .init(headers: [("Content-Type", "text/plain"), ("Cache-Control", "max-age=600")], body: Data("\(count.next())".utf8))
            case "/agent": return page(request.headers["user-agent"] ?? "")
            default: return .init(status: 404, headers: html, body: Data("<title>None</title>".utf8))
            }
        }
    }

    public var all: [(name: String, run: @MainActor () async throws -> Void)] {
        [("loading", loading), ("scripts and worlds", scripts), ("messages", messages), ("frames", frames), ("answers", answers), ("windows", windows),
         ("downloads", downloads), ("failures", failures), ("cookies", cookies), ("profiles apart", profilesApart), ("own pages", ownPages), ("a proxy", proxy)]
    }

    // MARK: Cases

    private func loading() async throws {
        let (page, ear) = open(BrowserPageOptions(agentSuffix: "Suffix/1.0"))
        try await go(page, ear, "/")
        try expect(page.title, "One")
        try expect(page.url?.path, "/")
        try expect(page.documentURL?.path, "/")
        try expect(page.canGoBack, false)
        try await go(page, ear, "/two")
        try expect(page.canGoBack, true)
        try expect(ear.log.filter { ["started", "committed", "finished"].contains($0) }, ["started", "committed", "finished", "started", "committed", "finished"])
        page.perform(.back)
        try await wait("back") { page.title == "One" && !page.isLoading }
        try expect(page.canGoForward, true)
        try expect(await page.userAgent()?.hasSuffix("Suffix/1.0"), true)
        page.close()
    }

    private func scripts() async throws {
        let (page, ear) = open(), other = WebWorld.named("other")
        page.content.setScripts([WebScript("window.early = 'page'", in: .page), WebScript("window.early = 'other'", in: other), WebScript("window.late = document.title", atEnd: true, in: other)])
        try await go(page, ear, "/")
        // Before the page's own scripts, and each world by itself.
        try expect(try await page.evaluate("return window.mine", arg: .null, in: .page), .string("page"))
        try expect(try await page.evaluate("return window.early", arg: .null, in: other), .string("other"))
        try expect(try await page.evaluate("return window.late", arg: .null, in: other), .string("One"))
        try expect(try await page.evaluate("return window.late === undefined", arg: .null, in: .page), .bool(true))
        // An async function's body, with its arguments and what goes wrong in it.
        try expect(try await page.evaluate("await new Promise((done) => setTimeout(done, 20)); return { twice: arg.n * 2 }", arg: .object(["n": .number(21)]), in: other), .object(["twice": .number(42)]))
        do {
            _ = try await page.evaluate("throw new Error('broken')", arg: .null, in: other)
            throw CaseFailure("an error in the page was not told")
        } catch let error as JSHostError { try expect(error.message.contains("broken"), true) }
        page.close()
    }

    private func messages() async throws {
        let (page, ear) = open(), world = WebWorld.named("talk")
        var heard: [String] = []
        page.content.listen("tell", in: world) { from, message in heard.append("\(message.body as? String ?? "?") \(message.frame.isMain) \(message.frame.url?.path ?? "") \(from === page)") }
        // The second for the same name and world does not count.
        page.content.listen("tell", in: world) { _, _ in heard.append("second") }
        page.content.answer("ask", in: world) { _, message, reply in
            if let number = message.body as? Double { reply(number + 1, nil) } else { reply(nil, "no number") }
        }
        page.content.setScripts([WebScript("window.webkit.messageHandlers.tell.postMessage('hello')", atEnd: true, in: world)])
        try await go(page, ear, "/")
        do { try await wait("both frames") { heard.count >= 2 } } catch {
            let state = "return JSON.stringify([document.readyState, location.pathname, [...document.querySelectorAll('iframe')].map((one) => [one.src, one.contentDocument?.readyState, one.contentWindow?.location.pathname]), typeof window.webkit?.messageHandlers?.tell])"
            throw CaseFailure("\(error); heard: \(heard), page: \((try? await page.evaluate(state, arg: .null, in: world)).map { "\($0)" } ?? "does not answer"), told: \(ear.log)")
        }
        try expect(heard.sorted(), ["hello false /frame true", "hello true / true"])
        try expect(try await page.evaluate("return await window.webkit.messageHandlers.ask.postMessage(4)", arg: .null, in: world), .number(5))
        try expect(try await page.evaluate("return await window.webkit.messageHandlers.ask.postMessage('x').catch(() => 'refused')", arg: .null, in: world), .string("refused"))
        // The page's own scripts see none of it.
        try expect(try await page.evaluate("return !window.webkit?.messageHandlers?.tell", arg: .null, in: .page), .bool(true))
        page.close()
    }

    private func frames() async throws {
        let (page, ear) = open(), world = WebWorld.named("frames")
        var inner: PageFrame?
        page.content.listen("here", in: world) { _, message in if !message.frame.isMain { inner = message.frame } }
        page.content.setScripts([WebScript("window.webkit.messageHandlers.here.postMessage('')", atEnd: true, in: world)])
        try await go(page, ear, "/")
        try await wait("the frame") { inner != nil }
        try expect(try await page.call("return window.inside", [:], in: .page, frame: inner), .number(7))
        page.run("window.inside = 8", in: .page, frame: inner)
        try expect(try await page.call("return window.inside", [:], in: .page, frame: inner), .number(8))
        try expect(try await page.call("return window.inside === undefined", [:], in: .page, frame: nil), .bool(true))
        page.close()
    }

    private func answers() async throws {
        let (page, ear) = open()
        try await go(page, ear, "/")
        ear.navigates = { $0.request.url?.path == "/two" ? .cancel : .allowHere }
        page.run("document.getElementById('to').click()", in: .page, frame: nil)
        try await wait("the link") { ear.log.contains("asked /two link") }
        try? await Task.sleep(nanoseconds: 200_000_000)
        try expect(page.title, "One")
        ear.navigates = { _ in .allowHere }
        page.run("document.getElementById('to').click()", in: .page, frame: nil)
        try await wait("the page") { page.title == "Two" }
        page.close()
    }

    private func windows() async throws {
        let (page, ear) = open()
        try await go(page, ear, "/opener")
        var made: (any BrowserPage)?
        let second = Ear()
        ear.opens = { _, make in
            made = make()
            made?.delegate = second
            return made
        }
        page.run("document.getElementById('b').click()", in: .page, frame: nil)
        try await wait("the window") { made?.title == "Opened" }
        // It knows who opened it, and has the same scripts and listeners.
        try expect(try await page.evaluate("return window.reached", arg: .null, in: .page), .string("yes"))
        try expect(made?.content === page.content, true)
        made?.run("window.close()", in: .page, frame: nil)
        try await wait("its end") { second.log.contains("closed") }
        made?.close()
        page.close()
    }

    private func downloads() async throws {
        let (page, ear) = open(), file = FileManager.default.temporaryDirectory.appendingPathComponent("port-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try await go(page, ear, "/blob")
        ear.navigates = { $0.isDownload ? .download : .allowHere }
        var end: String?, name: String?
        ear.began = { download in
            download.save(to: { name = $0.name; return file }, progress: { _, _ in }, done: { end = $0.map { "\($0)" } ?? "" })
        }
        page.run("document.getElementById('d').click()", in: .page, frame: nil)
        try await wait("the file") { end != nil }
        try expect(end, "")
        try expect(name, "made.txt")
        try expect(try Data(contentsOf: file), Data("made here".utf8))
        // One that comes with an answer's head.
        var head: WebResponse?
        ear.responds = { response in
            guard response.headers["content-disposition"] != nil else { return .allow }
            head = response
            return .cancel
        }
        page.load(URL(string: base + "/file")!)
        try await wait("the head") { head != nil }
        try expect(head?.name, "f.bin")
        try expect(head?.size, 5)
        try expect(head?.status, 200)
        try await wait("no failure of the page") { ear.log.contains { $0.hasPrefix("failed download") } }
        page.close()
    }

    private func failures() async throws {
        let (page, ear) = open()
        try await go(page, ear, "/")
        // Nobody listens there any more.
        let gone = try TestHTTPServer { _ in .init() }
        gone.stop()
        page.load(URL(string: gone.baseURL + "/")!)
        try await wait("the failure") { ear.failure != nil }
        try expect(ear.failure?.code, .cannotConnectToHost)
        try expect(ear.failure?.isProvisional, true)
        try expect(page.title, "One")
        page.close()
    }

    private func cookies() async throws {
        let (page, ear) = open()
        var changes = 0
        let observer = profile.observeCookies { changes += 1 }
        try await go(page, ear, "/cookies")
        try await wait("the change") { changes > 0 }
        profile.stopObserving(observer)
        let all = await profile.cookies().filter { $0.domain == "127.0.0.1" }
        try expect(all.map { "\($0.name)=\($0.value) \($0.isHTTPOnly)" }.sorted(), ["hidden=2 true", "seen=1 false"])
        for cookie in all { await profile.deleteCookie(cookie) }
        await profile.setCookie(HTTPCookie(properties: [.name: "own", .value: "3", .domain: "127.0.0.1", .path: "/"])!)
        try expect(try await page.evaluate("return document.cookie", arg: .null, in: .page), .string("own=3"))
        await profile.clear()
        try expect(await profile.cookies().isEmpty, true)
        page.close()
    }

    /// Two plug-ins on the same site, at the same time: neither has anything of the other's.
    private func profilesApart() async throws {
        let id = UUID(), second = engine.profile(id)
        // (The third is of the first one's profile: that has to see it all, or this shows nothing.)
        let (one, oneEar) = open(), (two, twoEar) = open(in: second), (beside, besideEar) = open()
        for (page, ear) in [(one, oneEar), (two, twoEar), (beside, besideEar)] { try await go(page, ear, "/two") }
        let database = """
        const db = await new Promise((done, no) => {
          const asked = indexedDB.open('who', 1);
          asked.onupgradeneeded = () => asked.result.createObjectStore('all');
          asked.onsuccess = () => done(asked.result); asked.onerror = () => no(asked.error);
        });
        const stored = (mode, work) => new Promise((done, no) => { const asked = work(db.transaction('all', mode).objectStore('all')); asked.onsuccess = () => done(asked.result); asked.onerror = () => no(asked.error); });
        """
        func write(_ page: any BrowserPage, _ name: String) async throws {
            _ = try await page.evaluate(database + """
            document.cookie = 'who=' + arg + '; path=/';
            localStorage.who = arg;
            await stored('readwrite', (all) => all.put(arg, 'who'));
            db.close();
            if (window.caches) await (await caches.open('who')).put('/kept', new Response(arg));
            return null;
            """, arg: .string(name), in: .page)
        }
        func read(_ page: any BrowserPage) async throws -> JSHostValue {
            try await page.evaluate(database + """
            const indexed = await stored('readonly', (all) => all.get('who')) ?? '';
            db.close();
            const kept = window.caches ? await (await (await caches.open('who')).match('/kept'))?.text() ?? '' : localStorage.who ?? '';
            return [document.cookie, await (await fetch('/who')).text(), localStorage.who ?? '', indexed, kept];
            """, arg: .null, in: .page)
        }
        func all(_ name: String) -> JSHostValue { .array(name.isEmpty ? Array(repeating: .string(""), count: 5) : ["who=\(name)", "who=\(name)", name, name, name].map { .string($0) }) }
        func counted(_ page: any BrowserPage) async throws -> JSHostValue { try await page.evaluate("return await (await fetch('/counted')).text()", arg: .null, in: .page) }

        _ = try await one.evaluate("window.heard = []; window.channel = new BroadcastChannel('who'); channel.onmessage = (e) => heard.push(e.data); return null", arg: .null, in: .page)
        try await write(one, "one")
        try expect(try await read(two), all(""))
        try expect(try await read(beside), all("one"))
        try await write(two, "two")
        try expect(try await read(one), all("one"))
        try expect(try await read(two), all("two"))
        // What came from the network before is not there for the other one either.
        try expect(try await counted(one), .string("1"))
        try expect(try await counted(beside), .string("1"))
        try expect(try await counted(two), .string("2"))
        for (page, name) in [(two, "two"), (beside, "beside")] { _ = try await page.evaluate("new BroadcastChannel('who').postMessage(arg); return null", arg: .string(name), in: .page) }
        _ = try await one.evaluate("for (let i = 0; i < 100 && !heard.length; i++) await new Promise((done) => setTimeout(done, 20)); return null", arg: .null, in: .page)
        try expect(try await one.evaluate("return heard", arg: .null, in: .page), .array([.string("beside")]))
        // One of them is emptied.
        two.close()
        await second.clear()
        try expect(try await read(one), all("one"))
        try expect(await second.cookies().isEmpty, true)
        [one, beside].forEach { $0.close() }
        await profile.clear()
        await engine.removeProfile(id)
    }

    private func ownPages() async throws {
        let (page, ear) = open(BrowserPageOptions(server: Pages()))
        page.load(URL(string: "\(Pages.scheme)://the.plugin/start")!)
        try await wait("the plug-in's page") { page.title == "Own" && ear.log.contains("finished") }
        try expect(try await page.evaluate("return await (await fetch('/api/echo?x=1', { method: 'POST', body: 'text' })).json()", arg: .null, in: .page),
                   .object(["method": .string("POST"), "query": .string("x=1"), "body": .string("text")]))
        page.close()
    }

    private func proxy() async throws {
        // Nothing listens there, and no request goes around it. (Loopback itself is never sent through a proxy.)
        profile.route = .proxy(port: 1, user: "u", password: "p")
        let (page, ear) = open()
        page.load(URL(string: "http://indium.invalid/")!)
        try await wait("the failure") { ear.failure != nil }
        try expect(ear.failure?.code != .cannotFindHost, true)
        profile.route = .direct
        page.close()
    }

    // MARK: Helpers

    private func open(_ options: BrowserPageOptions = BrowserPageOptions(), in own: (any WebProfile)? = nil) -> (any BrowserPage, Ear) {
        let page = engine.makePage(own ?? profile, options), ear = Ear()
        page.delegate = ear
        page.hide(size: CGSize(width: 800, height: 600))
        ears.append(ear)
        return (page, ear)
    }
    /// A page does not keep its delegate.
    private var ears: [Ear] = []

    private func go(_ page: any BrowserPage, _ ear: Ear, _ path: String) async throws {
        let before = ear.log.filter { $0 == "finished" }.count
        page.load(URL(string: base + path)!)
        try await wait(path) { ear.log.filter { $0 == "finished" }.count > before }
        // The title comes a little after the load.
        _ = try? await page.evaluate("return null", arg: .null, in: .page)
    }

    private func wait(_ what: String, _ done: @MainActor () -> Bool) async throws {
        // (A browser that starts writes hundreds of files, which took over a minute while the computer did something else.)
        let start = Date()
        for _ in 0..<9000 {
            if done() {
                if start.timeIntervalSinceNow < -3 { print("  waited \(Int(-start.timeIntervalSinceNow)) s for \(what)") }
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        throw CaseFailure("waited in vain for \(what)")
    }

    private func expect<T: Equatable>(_ value: T, _ wanted: T, line: Int = #line) throws {
        if value != wanted { throw CaseFailure("line \(line): \(value) instead of \(wanted)") }
    }

    public struct CaseFailure: Error, CustomStringConvertible {
        public let description: String
        init(_ text: String) { description = text }
    }

    private final class Ear: BrowserPageDelegate {
        var log: [String] = []
        var failure: WebFailure?
        var navigates: (WebNavigation) -> WebNavigationAnswer = { _ in .allowHere }
        var responds: (WebResponse) -> WebResponseAnswer = { $0.canShow ? .allow : .cancel }
        var opens: (WebNavigation, () -> any BrowserPage) -> (any BrowserPage)? = { _, _ in nil }
        var began: (any PageDownload) -> Void = { $0.cancel() }

        func page(_ page: any BrowserPage, decide navigation: WebNavigation) async -> WebNavigationAnswer {
            log.append("asked \(navigation.request.url?.path ?? "")" + (navigation.isLink ? " link" : ""))
            return navigates(navigation)
        }
        func page(_ page: any BrowserPage, decide response: WebResponse) async -> WebResponseAnswer { responds(response) }
        func page(_ page: any BrowserPage, began download: any PageDownload) { began(download) }
        func pageStarted(_ page: any BrowserPage) { log.append("started") }
        func pageCommitted(_ page: any BrowserPage) { log.append("committed") }
        func pageFinished(_ page: any BrowserPage) { log.append("finished") }
        func page(_ page: any BrowserPage, failed failure: WebFailure) {
            log.append("failed \(failure.isDownload ? "download" : "\(failure.code.map { "\($0.rawValue)" } ?? "")") \(failure.message)")
            if !failure.isDownload { self.failure = failure }
        }
        func page(_ page: any BrowserPage, opens navigation: WebNavigation, make: @MainActor () -> any BrowserPage) -> (any BrowserPage)? {
            withoutActuallyEscaping(make) { opens(navigation, $0) }
        }
        func pageClosed(_ page: any BrowserPage) { log.append("closed") }
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var number = 0
        func next() -> Int { lock.withLock { number += 1; return number } }
    }

    private final class Pages: PageServer {
        static let scheme = "ext"
        func respond(to request: PluginHTTPRequest) async -> PluginHTTPResponse {
            if request.path == "/api/echo" {
                let answer = JSHostValue.object(["method": .string(request.method), "query": .string(request.query ?? ""), "body": .string(String(decoding: request.body ?? Data(), as: UTF8.self))])
                return PluginHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data(answer.jsonString.utf8))
            }
            return PluginHTTPResponse(status: 200, headers: ["content-type": "text/html; charset=utf-8"], body: Data("<title>Own</title>".utf8))
        }
    }
}
