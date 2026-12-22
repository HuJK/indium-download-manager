import DMCore
@testable import DMRuntime
import Foundation
import XCTest

/// The plug-ins shown in the developer documentation (website/site/examples), run the way the app runs
/// them, so the pages never show something that does not work. The website is a repository of its own:
/// without it these are skipped (INDIUM_DOC_EXAMPLES names another place).
@MainActor
final class DocumentationExamplesTests: XCTestCase {
    private static let folder = ProcessInfo.processInfo.environment["INDIUM_DOC_EXAMPLES"].map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../../website/site/examples").standardizedFileURL

    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private let logs = LogCollector()

    override func setUp() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.folder.path), "no website folder")
        StubTransport.reset()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("examples-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: nil), transport: StubTransport(), stagingDir: layout.stagingDir)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: StubTransport()))
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testEveryExampleIsTested() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path).filter { !$0.hasPrefix(".") }
        XCTAssertEqual(names.sorted(), ["album", "bookmarks", "inbox", "parts", "pictures"])
    }

    func testAlbum() async throws {
        _ = try install("album")
        StubTransport.stubJSON("https://photos.example/api/album/42", """
        { "title": "貓", "photos": [ { "name": "1.jpg", "large": "https://photos.example/l/1.jpg", "small": "https://photos.example/s/1.jpg" },
                                     { "name": "2.jpg", "large": "https://photos.example/l/2.jpg", "small": "https://photos.example/s/2.jpg" } ] }
        """)
        StubTransport.stub("https://photos.example/api/album/9", .init(status: 404))
        let found = try await operations().resolve(TaskRequest(url: URL(string: "https://photos.example/album/42")!))
        XCTAssertEqual(found?.resource.name, "貓")
        XCTAssertEqual(found?.resource.files.map(\.request.url.absoluteString), ["https://photos.example/l/1.jpg", "https://photos.example/l/2.jpg"])
        XCTAssertEqual(found?.resource.files.first?.request.headers["Referer"], "https://photos.example/album/42")
        let small = try await operations().resolve(TaskRequest(url: URL(string: "https://photos.example/album/42")!), options: ["size": .string("small")])
        XCTAssertEqual(small?.resource.files.first?.request.url.absoluteString, "https://photos.example/s/1.jpg")
        do {
            _ = try await operations().resolve(TaskRequest(url: URL(string: "https://photos.example/album/9")!))
            XCTFail("expected the plugin's message")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "找不到這本相簿，可能已經刪除了。")
        }
    }

    func testBookmarks() async throws {
        let plugin = try install("bookmarks")
        let host = host()
        var asked: [PluginTaskProposal] = []
        host.create = { asked.append($0); return asked.count == 1 ? .null : .object(["id": .string(UUID().uuidString), "managed": .bool(false)]) }
        func call(_ method: String, _ path: String, _ body: String? = nil) async throws -> (Int, [String: JSONValue]) {
            let response = await host.request(plugin, PluginHTTPRequest(method: method, path: path, body: body.map { Data($0.utf8) }))
            return (response.status, try JSONDecoder().decode([String: JSONValue].self, from: response.body))
        }
        let empty = try await call("POST", "/api/download")
        XCTAssertEqual(empty.0, 400)
        let bad = try await call("POST", "/api/links", #"{"url":"nonsense"}"#)
        XCTAssertEqual(bad.0, 500)
        _ = try await call("POST", "/api/links", #"{"url":"https://a.test/1.zip"}"#)
        _ = try await call("POST", "/api/links", #"{"url":"https://a.test/1.zip"}"#)
        let links = try await call("GET", "/api/links")
        XCTAssertEqual(links.1["links"], .array([.string("https://a.test/1.zip")]))
        let cancelled = try await call("POST", "/api/download"), created = try await call("POST", "/api/download")
        XCTAssertEqual([cancelled.1["created"], created.1["created"]], [.bool(false), .bool(true)])
        XCTAssertEqual(asked.last?.folder, true, "one link is a folder too")
        XCTAssertNotNil(plugin.manifest.mainPage?.entry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plugin.directory.appendingPathComponent("ui/index.html").path))
    }

    func testPictures() async throws {
        let plugin = try install("pictures")
        let script = try XCTUnwrap(plugin.manifest.operation?.scripts?.first)
        XCTAssertTrue(script.applies(to: URL(string: "https://www.photos.example/a")!))
        XCTAssertFalse(script.applies(to: URL(string: "https://other.example/a")!))
        let host = host()
        var badge: String?, asked: PluginTaskProposal?
        host.browser = { _, action, args in
            switch action {
            case "setBadge": badge = args["text"]?.stringValue; return .null
            case "evaluate": return .array([.string("https://photos.example/1.jpg"), .string("https://photos.example/2.jpg")])
            default: XCTFail(action); return .null
            }
        }
        host.create = { asked = $0; return .null }
        let tab: JSHostValue = ["id": "t1", "url": "https://photos.example/page", "title": "貓", "active": .bool(true)]
        _ = await host.post(plugin, "message", ["data": ["pictures": .number(2)], "tab": tab])?.value
        _ = await host.post(plugin, "toolbar", ["button": "grab", "tab": tab])?.value
        XCTAssertEqual(badge, "2")
        XCTAssertEqual(asked?.resolution.resource.name, "貓")
        XCTAssertEqual(asked?.resolution.resource.files.count, 2)
        XCTAssertEqual(asked?.resolution.resource.files.first?.request.headers["Referer"], "https://photos.example/page")
    }

    func testParts() async throws {
        let plugin = try install("parts")
        StubTransport.stubJSON("https://files.example/split/7", #"{ "name": "big.txt", "parts": ["https://cdn.example/a", "https://cdn.example/b", "https://cdn.example/c"] }"#)
        for (name, text) in [("a", "one "), ("b", "two "), ("c", "three")] { StubTransport.stub("https://cdn.example/\(name)", .init(body: Data(text.utf8))) }
        let engine = ScriptEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let found = try await operations().resolve(TaskRequest(url: URL(string: "https://files.example/split/7")!))
        let id = try add(try XCTUnwrap(found))
        try await waitUntil("the file is joined") { self.store.task(id)?.entries.allSatisfy { [.completed, .failed].contains($0.state) } == true }
        XCTAssertEqual(store.task(id)?.entries.first?.state, .completed, store.task(id)?.entries.first?.error ?? "")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("big.txt"), encoding: .utf8), "one two three")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: layout.downloadsRoot.path), ["big.txt"], "the parts are gone")
    }

    func testInbox() async throws {
        let plugin = try install("inbox")
        for name in ["1", "2", "3"] { StubTransport.stub("https://a.test/\(name).txt", .init(body: Data(name.utf8))) }
        let engine = DaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
        engine.idleTimeout = 0.3
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let operations = operations()
        operations.daemonAdd = { _, request, options in try await engine.add(request, options: options) }
        let found = try await operations.resolve(TaskRequest(url: URL(string: "inbox://a.test/1.txt")!))
        let single = try add(try XCTUnwrap(found))
        try await waitUntil("the typed link") { self.store.task(single)?.entries.allSatisfy { $0.state == .completed } == true }

        // Its page: the first link asks, the next one goes into the same folder task.
        let host = host()
        var asked = 0
        host.create = { proposal in
            asked += 1
            var task = DownloadTask.folder(named: proposal.resolution.resource.name ?? "x", files: proposal.resolution.resource.files,
                                           engine: plugin.engineRef!, source: TaskSource(pluginID: plugin.id))
            task.managedBy = plugin.id
            self.coordinator.add(task)
            return .object(["id": .string(task.id.uuidString), "managed": .bool(true)])
        }
        let handles = PluginTaskHandles(coordinator: coordinator, isActive: { _ in true })
        host.handle = { plugin, action, id, args in try handles.call(plugin, action: action, id: id, args: args) }
        engine.operations = host
        try await waitUntil("the runtime ends, to start again with indium.tasks") { !engine.isRunning }
        for name in ["2", "3"] {
            let response = await engine.request(PluginHTTPRequest(method: "POST", path: "/api/add", body: Data(#"{"url":"https://a.test/\#(name).txt"}"#.utf8)))
            XCTAssertEqual(String(decoding: response.body, as: UTF8.self), #"{"added":true}"#)
        }
        XCTAssertEqual(asked, 1)
        try await waitUntil("both files") {
            self.store.tasks.contains { $0.title == "收件匣" && $0.entries.count == 2 && $0.entries.allSatisfy { $0.state == .completed } }
        }
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("收件匣/3.txt"), encoding: .utf8), "3")
    }

    // MARK: Helpers

    private func install(_ name: String) throws -> InstalledPlugin { try registry.install(from: Self.folder.appendingPathComponent(name), namespace: "local") }

    private func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id), storage: registry.storage(for: plugin.id),
                            transport: StubTransport(), logger: logs.logger)
    }

    private func operations() -> PluginOperations {
        PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { self.context($0) })
    }

    private func host() -> OperationLogicHost { OperationLogicHost { self.context($0) } }

    private func add(_ found: PluginResolution) throws -> UUID {
        var batch = try TaskBatch.from(found.resource, source: TaskSource(pluginID: found.plugin.id), fallbackTitle: "x") { file in
            guard case .chosen(let ref) = try self.coordinator.select(.named(found.engine(for: 0) ?? found.plugin.id), for: [file.request]) else {
                throw EngineSelectionError.noEngine
            }
            return ref
        }
        for (index, options) in found.options.enumerated() where options != nil { batch.tasks[index].descriptor?.options = options! }
        coordinator.add(batch)
        return batch.tasks[0].id
    }

    private func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
