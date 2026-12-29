import DMCore
@testable import DMApple
import DMRuntime
import DMWeb
import XCTest

/// `gopeed.runtime.webview` with real WKWebViews against Fixtures/webview-site (python3 serves it).
@MainActor
final class WebViewTests: XCTestCase {
    private static let fixtures = TestFixtures.runtime
    private var server: Process?
    private var serverInput: Pipe?
    private var profile = UUID()

    override func tearDown() async throws {
        serverInput?.fileHandleForWriting.closeFile()
        server?.terminate()
        await WebKitEngine().removeProfile(profile)
        try await super.tearDown()
    }

    func testPageAPI() async throws {
        let port = try await startServer()
        let presenter = RecordingPresenter()
        let storage = MemoryKeyValueStore()
        let host = try makeHost(pages: makePages(presenter), storage: storage)
        _ = try await host.resolve(TaskRequest(url: URL(string: "http://127.0.0.1:\(port)/api")!))

        let json = try XCTUnwrap(storage.get("result"), "the extension stored its results")
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(result["available"] as? Bool, true)
        XCTAssertEqual(result["title"] as? String, "Hello Page")
        XCTAssertEqual(result["sum"] as? Int, 5)
        XCTAssertEqual((result["object"] as? [String: Any])?["list"] as? [AnyHashable], [1, "two"])
        XCTAssertEqual(result["init"] as? Int, 42, "addInitScript applies to the next document")
        XCTAssertEqual(result["agent"] as? String, "DMTest/1.0")
        XCTAssertEqual(result["typed"] as? String, "h\u{E9}llo")
        XCTAssertEqual(result["late"] as? Bool, true)
        XCTAssertEqual(result["missing"] as? Bool, false)
        XCTAssertEqual(result["ready"] as? String, "ready")
        XCTAssertEqual(result["url"] as? String, "http://127.0.0.1:\(port)/moved")
        XCTAssertEqual(result["hasBody"] as? Bool, true)
        XCTAssertEqual(result["cookie"] as? String, "oat")
        XCTAssertEqual(result["cookieAfterDelete"] as? Bool, false)
        XCTAssertEqual(result["thrown"] as? String, "Error: boom", "the page's error, named like Gopeed does")
        XCTAssertEqual(result["blocked"] as? String, "NotAllowedError", "example.com is not in the network permissions")
        XCTAssertEqual(result["afterClose"] as? String, "the webview page is closed")
        XCTAssertEqual(result["seen"] as? [String], ["url /page.html", "load /page.html", "url /moved same"])

        // Both pages were attached hidden; the one the extension left open closed with its runtime.
        try await waitUntil { presenter.removed.count == 2 }
        XCTAssertEqual(hidden, 2)
        XCTAssertTrue(presenter.shown.isEmpty)
    }

    func testUserClosesAVisiblePage() async throws {
        let port = try await startServer()
        let presenter = RecordingPresenter()
        presenter.closeShownPagesAfterLoad = true
        let storage = MemoryKeyValueStore()
        let host = try makeHost(pages: makePages(presenter), storage: storage)
        _ = try await host.resolve(TaskRequest(url: URL(string: "http://127.0.0.1:\(port)/user")!))
        XCTAssertEqual(storage.get("closed"), "user")
        XCTAssertEqual(presenter.shown.first?.options.title, "Sign in")
        XCTAssertEqual(presenter.removed.count, 1)
    }

    /// The user can be faster than the plugin: what listens afterwards is told as well.
    func testAPageThatIsClosedBeforeAnybodyListens() async throws {
        let pages = makePages(RecordingPresenter())
        let page = pages.openPage(profile: UUID(), network: .allowAll, options: PluginWebPageOptions(headless: true))
        page.close(byUser: true)
        page.startListening()
        let first = await page.nextEvent(), second = await page.nextEvent()
        XCTAssertEqual(first?.name, "closed")
        XCTAssertEqual(first?.data["reason"], "user")
        XCTAssertNil(second)
    }

    func testUnavailableWithoutPages() async throws {
        let storage = MemoryKeyValueStore()
        let directory = try makeExtension("""
        gopeed.events.onResolve(async (ctx) => {
          gopeed.storage.set('available', String(gopeed.runtime.webview.isAvailable()));
          try { await gopeed.runtime.webview.open({ headless: true }); } catch (e) { gopeed.storage.set('error', e.message); }
          ctx.res = { files: [{ name: 'x', req: { url: ctx.req.url } }] };
        });
        """)
        let host = GopeedExtensionHost(directory: directory, manifest: try GopeedManifest.load(from: directory),
                                       storage: storage, network: .allowAll, logger: .none, hostVersion: "test")
        _ = try await host.resolve(TaskRequest(url: URL(string: "http://127.0.0.1/x")!))
        XCTAssertEqual(storage.get("available"), "false")
        XCTAssertEqual(storage.get("error"), "gopeed.runtime.webview is not available on this platform")
    }

    // MARK: helpers

    private func makePages(_ presenter: RecordingPresenter) -> PluginWebPages {
        let engine = WebKitEngine(), pages = PluginWebPages(engine)
        engine.hide = { [weak self] _, _ in self?.hidden += 1 }
        pages.presenter = presenter
        presenterRef = presenter
        return pages
    }

    private var hidden = 0
    /// PluginWebPages holds its presenter weakly.
    private var presenterRef: RecordingPresenter?

    private func makeHost(pages: PluginWebPages, storage: KeyValueStore) throws -> GopeedExtensionHost {
        let directory = Self.fixtures.appendingPathComponent("webview")
        return GopeedExtensionHost(directory: directory, manifest: try GopeedManifest.load(from: directory),
                                   storage: storage, network: NetworkPolicy(allowedHosts: [HostPattern("127.0.0.1")]),
                                   logger: PluginLogger { print("[webview-test] \($0.level): \($0.text)") },
                                   hostVersion: "test", webViews: pages, webProfile: profile)
    }

    private func makeExtension(_ script: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("webview-ext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"name":"probe","author":"tests","scripts":[{"event":"onResolve","match":{"urls":["*://127.0.0.1/*"]},"entry":"index.js"}]}"#
            .write(to: directory.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try script.write(to: directory.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func startServer() async throws -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-u", Self.fixtures.appendingPathComponent("webview-site/serve.py").path]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw XCTSkip("python3 is needed for the webview tests: \(error.localizedDescription)")
        }
        server = process
        serverInput = input
        for try await line in output.fileHandleForReading.bytes.lines {
            if let port = Int(line.trimmingCharacters(in: .whitespaces)) { return port }
            break
        }
        throw XCTSkip("the webview test server did not start")
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out", file: file, line: line) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

@MainActor
private final class RecordingPresenter: PluginWebPagePresenter {
    var shown: [PluginWebPage] = []
    var removed: [PluginWebPage] = []
    /// Acts as the user closing a visible page once it has loaded.
    var closeShownPagesAfterLoad = false

    func show(_ page: PluginWebPage) {
        shown.append(page)
        guard closeShownPagesAfterLoad else { return }
        Task { @MainActor in
            while page.web.isLoading || page.web.url == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
            try? await Task.sleep(nanoseconds: 200_000_000)
            page.close(byUser: true)
        }
    }

    func remove(_ page: PluginWebPage) { removed.append(page) }
}
