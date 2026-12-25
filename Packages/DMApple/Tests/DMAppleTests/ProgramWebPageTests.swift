import DMCore
@testable import DMApple
import DMRuntime
import DMTestSupport
import WebKit
import XCTest

/// `indium.web` with real WKWebViews: a page of a plugin's program, what it may load, and what comes of it.
@MainActor
final class ProgramWebPageTests: XCTestCase {
    private var root: URL!
    private var server: TestHTTPServer!
    private let pages = PluginWebPages()
    private var events: [String] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("program-page-\(UUID().uuidString)")
        server = try TestHTTPServer { request in
            let html = [("Content-Type", "text/html; charset=utf-8")]
            switch request.path {
            case "/a": return .init(headers: html, body: Data("<title>A</title><script>window.mine = 1</script><a id=l href=/b>b</a><a id=f href=/file>f</a>".utf8))
            case "/b": return .init(headers: html, body: Data("<title>B</title><a id=blob>x</a><p id=agent></p>".utf8))
            case "/file": return .init(headers: [("Content-Type", "application/octet-stream"), ("Content-Disposition", "attachment; filename=\"f.bin\"")], body: Data("12345".utf8))
            default: return .init(status: 404)
            }
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func plugin(_ areas: String, _ files: [String: String] = [:]) throws -> (PluginRegistry, InstalledPlugin) {
        let source = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{ "id": "p", "name": "P", "version": "1", "type": "task", \#(areas) }"#.utf8)
            .write(to: source.appendingPathComponent("plugin.json"))
        for (name, text) in files { try Data(text.utf8).write(to: source.appendingPathComponent(name)) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        return (registry, try registry.install(from: source, namespace: "local"))
    }

    private let area = #""engine": { "env": "js", "entry": "e.js", "accepts": { "urls": ["*://127.0.0.1/*"] }, "permissions": { "web": { "navigate": ["127.0.0.1"] } } }"#

    private func open(rules: [FirewallRules] = [], policy: NetworkPolicy = .allowAll) throws -> ProgramWebPage {
        let (_, plugin) = try plugin(area, ["e.js": ""])
        let order = ProgramPageOrder(plugin: plugin, web: plugin.manifest.engine!.permissions.web!, rules: rules)
        let page = pages.open(order, profile: UUID(), store: .nonPersistent(), agentSuffix: "Version/17.0 Safari/604.1") { policy }
        page.onEvent = { [weak self] event in
            switch event {
            case .navigation(let state, _): self?.events.append(state)
            case .message(let data, let url, let main): self?.events.append("message \(data.jsonString) \(url?.path ?? "") \(main)")
            case .found(let kind, _, _): self?.events.append(kind)
            case .closed(let by): self?.events.append("closed \(by)")
            }
        }
        return page
    }

    private func wait(_ what: String, _ done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "\(what): \(events)", file: file, line: line)
    }

    func testScriptsAndMessages() async throws {
        let page = try open()
        try page.addScript("window.early = document.body === null || document.body === undefined; host.post({ n: [1, '\u{E9}'] });", atEnd: false)
        try await page.navigate(URL(string: "\(server.baseURL)/a")!, timeout: 20, until: .load)
        XCTAssertEqual(page.title, "A")
        await wait("host.post") { self.events.contains(#"message {"n":[1,"\#u{E9}"]} /a true"#) }
        let seen = try await page.evaluate("return { mine: typeof window.mine, early: window.early, arg: arg.x, agent: navigator.userAgent, title: document.title }",
                                           arg: ["x": .array([.number(1), .null])])
        XCTAssertEqual(seen["mine"], .string("undefined"), "a world of its own")
        XCTAssertEqual(seen["early"], .bool(true))
        XCTAssertEqual(seen["arg"], .array([.number(1), .null]))
        XCTAssertTrue(seen["agent"]?.stringValue?.hasSuffix("Version/17.0 Safari/604.1") == true)
        do {
            _ = try await page.evaluate("throw new Error('no')", arg: .null)
            XCTFail("the page's error")
        } catch let error as JSHostError { XCTAssertTrue(error.message.contains("no"), error.message) }

        // A link of the page's, and back.
        events = []
        _ = try await page.evaluate("document.getElementById('l').click()", arg: .null)
        await wait("loaded") { self.events.contains("finished") }
        XCTAssertEqual(page.title, "B")
        page.perform(.back)
        await wait("back") { page.title == "A" }
        page.end()
        page.end()
        XCTAssertEqual(events.filter { $0.hasPrefix("closed") }, ["closed program"])
        do {
            _ = try await page.evaluate("return 1", arg: .null)
            XCTFail("closed")
        } catch {}
    }

    /// `web.navigate`, the user's rules for the plugin, the task's rules: each of them can say no.
    func testWhereItMayGo() async throws {
        let blocked = FirewallRules(packets: [.init(transport: .tcp, endpoints: [FirewallEndpoint("127.0.0.1")!], action: .drop)])
        for (rules, policy, url) in [([], NetworkPolicy.allowAll, "http://localhost:\(server.port)/a"), ([blocked], .allowAll, "\(server.baseURL)/a"),
                                     ([], NetworkPolicy(layers: [blocked]), "\(server.baseURL)/a")] {
            let page = try open(rules: rules, policy: policy)
            do {
                try await page.navigate(URL(string: url)!, timeout: 10, until: .load)
                XCTFail("\(url) loaded")
            } catch let error as JSHostError { XCTAssertEqual(error.name, "NotAllowedError") }
            page.end()
        }
        // A page cannot send itself away either.
        let page = try open()
        try await page.navigate(URL(string: "\(server.baseURL)/a")!, timeout: 20, until: .domcontentloaded)
        events = []
        _ = try await page.evaluate("location.href = 'http://localhost:\(server.port)/b'", arg: .null)
        await wait("refused") { self.events.contains("failed") }
        XCTAssertEqual(page.title, "A")
        XCTAssertFalse(server.requests.contains { $0.headers["host"]?.hasPrefix("localhost") == true })
    }

    /// Something to download is no page, and nobody saves it unless its maker says so.
    func testDownloads() async throws {
        let page = try open()
        let saver = Saver()
        page.page.downloads = saver
        do {
            try await page.navigate(URL(string: "\(server.baseURL)/file")!, timeout: 20, until: .load)
            XCTFail("a file is no page")
        } catch let error as JSHostError { XCTAssertEqual(error.name, "AbortError") }
        XCTAssertEqual(saver.responses, ["f.bin"])
        try await page.navigate(URL(string: "\(server.baseURL)/b")!, timeout: 20, until: .load)
        saver.takes = true
        _ = try await page.evaluate("""
        const a = document.createElement('a'); a.download = 'made.txt'; a.href = URL.createObjectURL(new Blob(['made'])); document.body.append(a); a.click();
        """, arg: .null)
        await wait("made here") { saver.saved.contains(Data("made".utf8)) }
        XCTAssertEqual(saver.actions, ["blob"])
        XCTAssertEqual(page.title, "B")
    }

    /// The whole way: a task's program, its desk, and a page of WebKit's.
    func testATaskReadsAPage() async throws {
        let (registry, plugin) = try plugin(area, ["e.js": """
        indium.engine.onPage(async (e) => {
          if (e.type !== 'message') return;
          const found = await e.page.evaluate((arg) => document.querySelector(arg).href, '#f');
          await indium.create({ files: [{ name: 'f.bin', url: found }] });
        });
        indium.engine.onChild((e) => { if (e.type === 'finished') { indium.files([{ path: 'f.bin', size: 5 }]); indium.state('completed'); } });
        indium.engine.onStart(async (start) => {
          const page = await indium.web.open();
          await page.addScript(() => host.post('here'), { runAt: 'end' });
          await page.navigate(start.descriptor.requests[0].url);
        });
        """])
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let store = TaskStore(fileURL: layout.tasksFile), coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared))
        let desk = ProgramDesk(coordinator: coordinator)
        desk.openPage = { [pages] in pages.open($0, profile: UUID(), store: .nonPersistent(), agentSuffix: nil) { .allowAll } }
        coordinator.onTaskChange = { desk.taskChanged($0) }
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) {
            PluginScriptContext(plugin: plugin, settings: [:], storage: registry.storage(for: plugin.id), logger: PluginLogger { print("[program] \($0.level): \($0.text)") })
        }
        engine.coordinator = coordinator
        engine.desk = desk
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let request = TaskRequest(url: URL(string: "\(server.baseURL)/a")!)
        let task = DownloadTask(title: "x", kind: .unknown, engine: plugin.engineRef!, entries: [TaskEntry(name: "x", request: request)],
                                descriptor: TaskDescriptor(engine: plugin.engineRef!.id, requests: [.request(request)]))
        coordinator.add(task)
        await wait("downloaded") { [.completed, .failed].contains(store.task(task.id)?.state) }
        XCTAssertEqual(store.task(task.id)?.state, .completed, store.task(task.id)?.entries.first?.error ?? "")
        let saved = try XCTUnwrap(store.task(task.id)?.entries.first?.savedPath)
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(saved)), Data("12345".utf8))
    }
}

@MainActor
private final class Saver: NSObject, PluginWebPageDownloads, WKDownloadDelegate {
    var actions: [String] = [], responses: [String] = [], saved: [Data] = [], takes = false
    private var files: [ObjectIdentifier: URL] = [:]

    func decide(_ action: WKNavigationAction, in webView: WKWebView) async -> WKNavigationActionPolicy {
        guard action.shouldPerformDownload else { return .allow }
        actions.append(action.request.url?.scheme ?? "")
        return takes ? .download : .cancel
    }
    func decide(_ response: WKNavigationResponse, in webView: WKWebView) async -> WKNavigationResponsePolicy {
        guard (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") != nil else { return .allow }
        responses.append(response.response.suggestedFilename ?? "")
        return takes ? .download : .cancel
    }
    func began(_ download: WKDownload) { download.delegate = self }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("saver-\(UUID().uuidString)")
        files[ObjectIdentifier(download)] = file
        return file
    }
    func downloadDidFinish(_ download: WKDownload) {
        guard let file = files.removeValue(forKey: ObjectIdentifier(download)) else { return }
        if let data = try? Data(contentsOf: file) { saved.append(data) }
        try? FileManager.default.removeItem(at: file)
    }
}
