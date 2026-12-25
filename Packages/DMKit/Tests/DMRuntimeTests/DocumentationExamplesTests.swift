import DMCore
import DMTestSupport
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
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: StubTransport()))
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testEveryExampleIsTested() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path).filter { !$0.hasPrefix(".") }
        XCTAssertEqual(names.sorted(), ["album", "bookmarks", "hello", "hello-linux", "hello-wasm", "inbox", "locker", "parts", "pictures"])
    }

    /// Each function of the interface the other runtimes use is named where the pages explain it, and nothing else is.
    func testThePagesHaveTheWholeInterface() throws {
        let source = Self.folder.appendingPathComponent("../../../Wasm/wit/indium.wit").standardizedFileURL
        let camel = { (name: Substring) -> String in
            let words = name.drop { $0 == "%" }.split(separator: "-")
            return String(words[0]) + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        }
        var interface = "", there: Set<String> = []
        for line in try String(contentsOf: source, encoding: .utf8).split(separator: "\n") {
            if let name = line.firstMatch(of: #/^interface ([a-z-]+) \{/#) { interface = camel(name.1) }
            if let name = line.firstMatch(of: #/^  (%?[a-z-]+): (async )?func\(/#) { there.insert("\(interface).\(camel(name.1))") }
        }
        XCTAssertGreaterThan(there.count, 90)
        var named: Set<String> = []
        for page in try FileManager.default.contentsOfDirectory(at: Self.folder.appendingPathComponent("../content/docs").standardizedFileURL, includingPropertiesForKeys: nil) where page.pathExtension == "md" {
            for match in try String(contentsOf: page, encoding: .utf8).matches(of: #/\{\{(?:call|called) ([^}]+)\}\}/#) { named.formUnion(match.1.split(separator: " ").map(String.init)) }
        }
        XCTAssertEqual(there.subtracting(named).sorted(), [], "not in the pages")
        XCTAssertEqual(named.subtracting(there).sorted(), [], "not in the interface")
    }

    /// The pages themselves: every `indium.*` they name is there, and every piece of plugin.json they show is
    /// read whole, so that a renamed field or function cannot stay behind in the text.
    func testThePagesNameWhatThereIs() async throws {
        let pages = try FileManager.default.contentsOfDirectory(at: Self.folder.appendingPathComponent("../content/docs").standardizedFileURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
        XCTAssertFalse(pages.isEmpty)
        let runtime = JSRuntimeHost(configuration: JSRuntimeConfiguration(defaultTimeout: 10))
        defer { runtime.close() }
        runtime.registerSyncOp("app.now") { _ in .object([:]) }
        _ = try await runtime.evaluate(try Prelude.source("indium"), filename: "indium.js")
        var functions = 0, manifests = 0
        for page in pages {
            let text = try String(contentsOf: page, encoding: .utf8), name = page.lastPathComponent
            for path in Set(text.matches(of: #/indium((?:\.[A-Za-z][A-Za-z0-9]*)+)/#).map { String($0.1.dropFirst()) }) {
                if ["settings.", "js", "wit"].contains(where: { path.hasPrefix($0) }) { continue } // a plugin's own values, file names
                let there = try await runtime.evaluate("'\(path)'.split('.').reduce((at, key) => at == null ? at : at[key], indium) !== undefined", as: Bool.self)
                XCTAssertTrue(there, "\(name): indium.\(path)")
                functions += 1
            }
            for block in text.matches(of: #/(?s)```json\n(.*?)```/#).map({ String($0.1) }) {
                if block.hasPrefix("{ \"op\"") || block.hasPrefix("{ \"type\"") { // messages, one a line
                    for line in block.split(separator: "\n") { XCTAssertNoThrow(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)), "\(name): \(line)") }
                    continue
                }
                var shown = try XCTUnwrap(try? JSONDecoder().decode([String: JSONValue].self, from: Data((block.hasPrefix("{") ? block : "{\(block)}").utf8)), "\(name): \(block)")
                if let rules = shown["firewall"] { shown = ["operation": .object(["permissions": .object(["firewall": rules])])] }
                if let attach = shown["attach"] { shown = ["operation": .object(["browser": .object(["attach": attach])])] }
                if name == "locales.md", shown["texts"] != nil { // a file of `locales`
                    let read = try JSONDecoder().decode(PluginTexts.self, from: Data(block.utf8))
                    XCTAssertEqual(try lost(.object(shown), read), [], name)
                    continue
                }
                if let permissions = shown.removeValue(forKey: "permissions") { shown["operation"] = .object(["permissions": permissions]) } // a ported plugin's
                shown["id"] = shown["id"] ?? .string("x")
                let manifest = try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(shown))
                XCTAssertEqual(try lost(.object(shown), manifest), [], name)
                manifests += 1
            }
        }
        XCTAssertGreaterThan(functions, 40)
        XCTAssertGreaterThan(manifests, 8)
    }

    /// The other way round: every function there is has a place in the pages, under its own name.
    func testThePagesHaveEveryFunction() async throws {
        let folder = Self.folder.appendingPathComponent("../content/docs").standardizedFileURL
        let runtime = JSRuntimeHost(configuration: JSRuntimeConfiguration(defaultTimeout: 10))
        defer { runtime.close() }
        runtime.registerSyncOp("app.now") { _ in .object([:]) }
        _ = try await runtime.evaluate(try Prelude.source("indium"), filename: "indium.js")
        let all = try await runtime.evaluate("""
        Object.entries(Object.getOwnPropertyDescriptors(indium)).flatMap(([name, { value }]) =>
          value && typeof value === 'object' ? Object.keys(value).map((key) => name + '.' + key) : [name])
        """, as: [String].self)
        XCTAssertGreaterThan(all.count, 60)
        var pages = ""
        for page in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where page.pathExtension == "md" {
            pages += try String(contentsOf: page, encoding: .utf8)
        }
        for name in all {
            let said = ["indium.\(name)(", "indium.\(name):", "new \(name)("].contains { pages.contains($0) }
            XCTAssertTrue(said, "no signature of indium.\(name)")
        }
    }

    /// What of `shown` is not in `read` any more: names nobody reads.
    private func lost<T: Encodable>(_ shown: JSONValue, _ read: T) throws -> [String] {
        func missing(_ a: JSONValue, _ b: JSONValue?, _ path: String) -> [String] {
            guard let b else { return [path] }
            if let object = a.objectValue { return object.flatMap { missing($0.value, b[$0.key], "\(path).\($0.key)") } }
            if let list = a.arrayValue, let other = b.arrayValue, list.count == other.count { return zip(list, other).enumerated().flatMap { missing($1.0, $1.1, "\(path)[\($0)]") } }
            return []
        }
        return missing(shown, try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(read)), "").sorted()
    }

    func testHello() async throws {
        try run(try install("hello"))
        let found = try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: "hello://world")!)))
        XCTAssertEqual(found.files.map(\.name), ["world.txt"])
        let id = try await coordinator.make("hello://world")
        try await waitUntil("the file is written") { [.completed, .failed].contains(self.store.task(id)?.state) }
        XCTAssertEqual(store.task(id)?.state, .completed, store.task(id)?.entries.first?.error ?? "")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("world.txt"), encoding: .utf8), "Hello")
    }

    func testAlbum() async throws {
        try run(try install("album"))
        StubTransport.stubJSON("https://photos.example/api/album/42", """
        { "title": "Cats", "photos": [ { "name": "1.jpg", "large": "https://photos.example/l/1.jpg", "small": "https://photos.example/s/1.jpg" },
                                     { "name": "2.jpg", "large": "https://photos.example/l/2.jpg", "small": "https://photos.example/s/2.jpg" } ] }
        """)
        StubTransport.stub("https://photos.example/api/album/9", .init(status: 404))
        for (name, text) in [("1", "one"), ("2", "two")] { StubTransport.stub("https://photos.example/l/\(name).jpg", .init(body: Data(text.utf8))) }
        let address = URL(string: "https://photos.example/album/42")!, found = try await coordinator.workOut(EngineOffer(TaskRequest(url: address)))
        XCTAssertEqual(found.answer.name, "Cats")
        XCTAssertEqual(found.files.map(\.request.url.absoluteString), ["https://photos.example/l/1.jpg", "https://photos.example/l/2.jpg"])
        XCTAssertEqual(found.files.first?.request.headers["Referer"], "https://photos.example/album/42")
        let small = try await coordinator.workOut(EngineOffer(TaskRequest(url: address), options: ["size": .string("small")]))
        XCTAssertEqual(small.files.first?.request.url.absoluteString, "https://photos.example/s/1.jpg")
        let id = try await coordinator.make(EngineOffer(TaskRequest(url: address)))
        try await waitUntil("the app gets the pictures") { self.store.task(id)?.state == .completed }
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("Cats/2.jpg"), encoding: .utf8), "two")
        do {
            _ = try await coordinator.make("https://photos.example/album/9")
            XCTFail("expected the plugin's message")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "This album wasn't found. It may have been deleted.")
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
        let tab: JSHostValue = ["id": "t1", "url": "https://photos.example/page", "title": "Cats", "active": .bool(true)]
        _ = await host.post(plugin, "message", ["data": ["pictures": .number(2)], "tab": tab])?.value
        _ = await host.post(plugin, "toolbar", ["button": "grab", "tab": tab])?.value
        XCTAssertEqual(badge, "2")
        XCTAssertEqual(asked?.name, "Cats")
        XCTAssertEqual(asked?.files.count, 2)
        XCTAssertEqual(asked?.files.first?.request.headers["Referer"], "https://photos.example/page")
    }

    func testParts() async throws {
        let plugin = try install("parts")
        StubTransport.stubJSON("https://files.example/split/7", #"{ "name": "big.txt", "parts": ["https://cdn.example/a", "https://cdn.example/b", "https://cdn.example/c"] }"#)
        for (name, text) in [("a", "one "), ("b", "two "), ("c", "three")] { StubTransport.stub("https://cdn.example/\(name)", .init(body: Data(text.utf8))) }
        try run(plugin)
        let id = try await coordinator.make("https://files.example/split/7")
        try await waitUntil("the file is joined") { self.store.task(id)?.entries.allSatisfy { [.completed, .failed].contains($0.state) } == true }
        XCTAssertEqual(store.task(id)?.entries.first?.state, .completed, store.task(id)?.entries.first?.error ?? "")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("big.txt"), encoding: .utf8), "one two three")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: layout.downloadsRoot.path), ["big.txt"], "the parts are gone")
    }

    func testLocker() async throws {
        let plugin = try install("locker"), file = "https://dl.locker.example/secret.zip"
        StubTransport.stub(file, .init(body: Data("inside".utf8)))
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        let desk = ProgramDesk(coordinator: coordinator), user = FakeUser(), page = FakePage()
        var opened = 0
        desk.prompter = user
        desk.plugin = { [registry] in registry?.plugin($0) }
        desk.openPage = { _ in
            opened += 1
            return page
        }
        coordinator.onTaskChange = { desk.taskChanged($0) }
        engine.coordinator = coordinator
        engine.desk = desk
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let request = TaskRequest(url: URL(string: "https://locker.example/f/1")!)
        guard case .chosen(let ref) = try coordinator.select(.auto, for: [request]) else { return XCTFail("nobody takes the link") }
        XCTAssertEqual(ref, plugin.engineRef)
        let task = DownloadTask(title: "1", kind: .unknown, engine: ref, entries: [TaskEntry(name: "1", request: request)],
                                descriptor: TaskDescriptor(engine: ref.id, requests: [.request(request)]))
        coordinator.add(task)
        try await waitUntil("it asks for the password") { user.shown.count == 1 }
        XCTAssertEqual(page.url, request.url)
        XCTAssertEqual(user.shown[0].prompt.missing(in: [:]).count, 1)
        user.shown[0].answer(user.shown[0].prompt.answer(["password": .string("1234")]))
        try await waitUntil("the task goes on") { self.store.task(task.id)?.prompts?.isEmpty != false }
        page.onEvent?(.found(kind: "download", PluginRequestRef(request: TaskRequest(url: URL(string: file)!), name: "secret.zip"),
                             details: ["name": "secret.zip", "url": .string(file)]))
        try await waitUntil("the file is there") { [.completed, .failed].contains(self.store.task(task.id)?.state) }
        XCTAssertEqual(store.task(task.id)?.state, .completed, store.task(task.id)?.entries.first?.error ?? "")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("secret.zip"), encoding: .utf8), "inside")
        XCTAssertEqual(opened, 1)
    }

    /// Its program ended while the subtask went on: all it gets is another start.
    func testLockerStartedAgain() async throws {
        let plugin = try install("locker"), ref = plugin.engineRef!
        let engine = PluginTaskEngine(ref: ref, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        for (state, error) in [(TaskState.completed, nil), (.failed, "HTTP 404")] as [(TaskState, String?)] {
            let request = TaskRequest(url: URL(string: "https://locker.example/f/1")!)
            let task = DownloadTask(title: "1", kind: .unknown, engine: ref, entries: [TaskEntry(name: "1", request: request)],
                                    descriptor: TaskDescriptor(engine: ref.id, requests: [.request(request)]))
            store.add(task)
            var child = DownloadTask(title: "a.zip", kind: .file, engine: .http, entries: [TaskEntry(name: "a.zip", request: request)])
            child.entries[0].state = state
            child.entries[0].error = error
            var start = coordinator.startMessage(for: task)
            try FileManager.default.createDirectory(at: start.folder, withIntermediateDirectories: true)
            if error == nil { try Data("inside".utf8).write(to: start.folder.appendingPathComponent("a.zip")) }
            start.subtasks = [SubtaskStatus(child)]
            engine.start(start)
            try await waitUntil("it ends") { [.completed, .failed].contains(self.store.task(task.id)?.state) }
            XCTAssertEqual(store.task(task.id)?.state, state)
            XCTAssertEqual(store.task(task.id)?.entries.first?.error, error)
        }
    }

    func testInbox() async throws {
        let plugin = try install("inbox")
        for name in ["1", "2", "3"] { StubTransport.stub("https://a.test/\(name).txt", .init(body: Data(name.utf8))) }
        let engine = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
        engine.idleTimeout = 0.3
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let single = try await coordinator.make("inbox://a.test/1.txt")
        try await waitUntil("the typed link") { self.store.task(single)?.entries.allSatisfy { $0.state == .completed } == true }

        // Its page: the first link asks, the next one goes into the same folder task.
        let host = host()
        var asked = 0
        host.create = { proposal in
            asked += 1
            var task = DownloadTask.made(of: proposal.files, named: proposal.name, engine: plugin.engineRef!, source: TaskSource(pluginID: plugin.id))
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
            self.store.tasks.contains { $0.title == "Inbox" && $0.entries.count == 2 && $0.entries.allSatisfy { $0.state == .completed } }
        }
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("Inbox/3.txt"), encoding: .utf8), "3")
    }

    // MARK: Helpers

    private func install(_ name: String) throws -> InstalledPlugin { try registry.install(from: Self.folder.appendingPathComponent(name), namespace: "local") }

    private func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id), storage: registry.storage(for: plugin.id),
                            transport: StubTransport(), logger: logs.logger)
    }

    private func run(_ plugin: InstalledPlugin) throws {
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
    }

    private func host() -> OperationLogicHost { OperationLogicHost { self.context($0) } }

    private func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
