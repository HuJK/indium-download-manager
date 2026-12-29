@testable import DMCore
import DMTestSupport
import XCTest

/// Subtasks (docs/architecture-next.md, subtasks): what a task's program asks the app to do for it.
@MainActor
final class SubtaskTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var engine: ContractEngine!
    private var server: TestHTTPServer!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("subtask-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: 1)
        engine = ContractEngine(EngineRef(id: "m/p", displayName: "P", backgroundCapable: false), store: store)
        coordinator.register(engine)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: FirewallTransport(URLSessionTransport.shared)))
        server = try TestHTTPServer { request in
            if request.path == "/missing" { return .init(status: 404) }
            if request.path == "/slow" { Thread.sleep(forTimeInterval: 0.6) }
            return .init(body: Data("got:\(request.path)".utf8))
        }
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func parent(_ kind: TaskKind = .file, plugin: String? = nil) -> DownloadTask {
        var task = DownloadTask(title: "p", kind: kind, engine: engine.ref, source: TaskSource(pluginID: plugin), folderName: kind == .folder ? "P" : nil,
                                entries: [TaskEntry(name: "p.bin", request: TaskRequest(url: URL(string: "https://a.test/p")!))])
        task.descriptor = TaskDescriptor(engine: engine.ref.id)
        return task
    }

    private func order(_ path: String, name: String = "", in folder: String = "") -> SubtaskOrder {
        SubtaskOrder(files: [ResolvedFile(name: name, path: folder, request: TaskRequest(url: URL(string: server.baseURL + path)!))])
    }

    private func wait(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<300 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), what)
    }

    private func events(_ kind: SubtaskEvent.Kind) -> [SubtaskStatus] { engine.children.filter { $0.kind == kind }.map(\.subtask) }

    func testItsFilesGoToTheTaskThatAskedAndNobodyElseSeesIt() async throws {
        let task = parent()
        coordinator.add(task)
        let id = try coordinator.engine(task.id, create: order("/a", name: "a.bin", in: "sub/deep"), handle: nil)
        XCTAssertEqual(store.tasks.map(\.id), [task.id], "no row of its own")
        XCTAssertEqual(store.subtasks(of: task.id).map(\.id), [id])
        XCTAssertEqual(coordinator.runningCount, 1, "and no slot")
        await wait("finished") { !self.events(.finished).isEmpty }
        let done = try XCTUnwrap(events(.finished).first)
        XCTAssertEqual(done.id, id)
        XCTAssertEqual(done.engine, "builtin/http")
        XCTAssertEqual(done.files, [EngineFileInfo(path: "sub/deep/a.bin", size: 6, receivedBytes: 6)])
        let folder = coordinator.folder(for: task)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("sub/deep/a.bin"), encoding: .utf8), "got:/a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.downloadsRoot.appendingPathComponent("sub").path))
        XCTAssertEqual(events(.finished).count, 1)

        // The next start says so too, and the end of the task takes it away.
        XCTAssertEqual(coordinator.startMessage(for: store.task(task.id)!).subtasks, [done])
        coordinator.engine(task.id, state: .completed)
        XCTAssertTrue(store.subtasks.isEmpty)
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: layout.stagingDir.appendingPathComponent("subtasks").path)) ?? []).isEmpty)
    }

    /// Its file is here, but the disk of the task it works for is full: it tries again without the server.
    func testAFileThatCouldNotGetToTheTaskIsFetchedOnce() async throws {
        let task = parent(.folder)
        coordinator.add(task)
        let folder = coordinator.folder(for: task)
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        let id = try coordinator.engine(task.id, create: order("/a", name: "a.bin"), handle: nil)
        await wait("it can't get there") { self.store.task(id)?.state == .failed }
        try FileManager.default.removeItem(at: folder)
        coordinator.begin(id)
        await wait("it is there") { !self.events(.finished).isEmpty }
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("a.bin"), encoding: .utf8), "got:/a")
        XCTAssertEqual(server.requests.count, 1)
    }

    func testANameLeftOutIsTheServers() async throws {
        let task = parent(.folder)
        coordinator.add(task)
        var several = order("/one.txt", in: "x")
        several.files += order("/two.txt", name: "2.txt").files
        try coordinator.engine(task.id, create: several, handle: nil)
        await wait("finished") { !self.events(.finished).isEmpty }
        XCTAssertEqual(events(.finished).first?.files.map(\.path), ["x/one.txt", "2.txt"])
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("P/x/one.txt"), encoding: .utf8), "got:/one.txt")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("P/2.txt"), encoding: .utf8), "got:/two.txt")
    }

    func testAFailureIsTheTasksToDealWith() async throws {
        let task = parent(plugin: "m/p")
        coordinator.add(task)
        let id = try coordinator.engine(task.id, create: order("/missing", name: "a"), handle: nil)
        await wait("failed") { !self.events(.failed).isEmpty }
        XCTAssertEqual(events(.failed).first?.error, "HTTP 404")
        XCTAssertEqual(store.task(task.id)?.state, .downloading, "the task goes on")
        try coordinator.engine(task.id, subtask: id, .remove)
        XCTAssertTrue(store.subtasks.isEmpty)
        XCTAssertThrowsError(try coordinator.engine(task.id, subtask: id, .remove)) { XCTAssertEqual($0 as? SubtaskError, .notYours) }
    }

    func testOnlyBuiltInEnginesOneLevelAndInsideTheFolder() throws {
        let task = parent()
        coordinator.add(task)
        var bad = order("/slow", name: "a")
        for (id, error) in [("m/p", SubtaskError.notBuiltIn("m/p")), ("builtin/gopeed", .notBuiltIn("builtin/gopeed"))] {
            bad.engine = id
            XCTAssertThrowsError(try coordinator.engine(task.id, create: bad, handle: nil)) { XCTAssertEqual($0 as? SubtaskError, error) }
        }
        bad.engine = "builtin/webmse"
        XCTAssertThrowsError(try coordinator.engine(task.id, create: bad, handle: nil), "it takes a page, not an address")
        for name in ["../a", "/a", "x/../../a"] {
            XCTAssertThrowsError(try coordinator.engine(task.id, create: order("/a", name: name), handle: nil), name)
        }
        let child = try coordinator.engine(task.id, create: order("/slow", name: "a"), handle: nil)
        XCTAssertThrowsError(try coordinator.engine(child, create: order("/a", name: "a"), handle: nil)) { XCTAssertEqual($0 as? SubtaskError, .nested) }
        XCTAssertThrowsError(try coordinator.engine(task.id, create: SubtaskOrder(files: []), handle: nil))
        XCTAssertEqual(store.subtasks.count, 1)
    }

    func testItStopsGoesOnAndGoesAwayWithTheTask() async throws {
        let task = parent()
        coordinator.add(task)
        let one = try coordinator.engine(task.id, create: order("/slow", name: "1"), handle: nil)
        let two = try coordinator.engine(task.id, create: order("/slow", name: "2"), handle: nil)
        try coordinator.engine(task.id, subtask: two, .pause)
        XCTAssertTrue(coordinator.subtasksGoOn(task.id))
        coordinator.pause(task.id)
        await wait("paused") { self.store.subtasks.allSatisfy { $0.state == .paused } }
        XCTAssertFalse(coordinator.subtasksGoOn(task.id))
        coordinator.resume(task.id)
        await wait("the first is done") { self.store.task(one)?.state == .completed }
        XCTAssertEqual(store.task(two)?.state, .paused, "the task's program paused this one")
        try coordinator.engine(task.id, subtask: two, .resume)
        await wait("the second too") { self.events(.finished).count == 2 }
        try coordinator.engine(task.id, create: order("/slow", name: "3"), handle: nil)
        coordinator.delete(task.id, deleteFiles: true)
        XCTAssertTrue(store.allTasks.isEmpty)
    }

    func testItIsHeldToTheRulesOfThePluginAndOfTheTask() async throws {
        var rules = FirewallRules(hosts: [HostPattern("127.0.0.1")])
        coordinator.pluginRules = { $0.source.pluginID == "m/p" ? [rules] : [] }
        var task = parent(plugin: "m/p")
        let own = FirewallRules(packets: [.init(endpoints: [FirewallEndpoint("*:1")!])])
        task.hold(to: own)
        coordinator.add(task)
        let id = try coordinator.engine(task.id, create: order("/slow", name: "a"), handle: nil)
        XCTAssertEqual(store.task(id)?.descriptor?.firewall, [rules, own])
        var elsewhere = order("/a", name: "b")
        elsewhere.files[0].request = TaskRequest(url: URL(string: server.baseURL.replacingOccurrences(of: "127.0.0.1", with: "[::1]") + "/a")!)
        try coordinator.engine(task.id, create: elsewhere, handle: nil)
        await wait("refused") { !self.events(.failed).isEmpty }
        XCTAssertTrue(events(.failed).first?.error?.contains("firewall") == true, events(.failed).first?.error ?? "")
        // The user changes the plugin's rules.
        rules = FirewallRules(hosts: [HostPattern("*")])
        coordinator.pluginRulesChanged()
        XCTAssertEqual(store.task(id)?.descriptor?.firewall, [rules, own])
        // Its own order can only add to them.
        var stricter = order("/a", name: "c")
        stricter.firewall = FirewallRules(hosts: [])
        try coordinator.engine(task.id, create: stricter, handle: nil)
        await wait("refused") { self.events(.failed).count == 2 }
    }

    func testAnotherLaunchKnowsWhatWasDone() async throws {
        let task = parent()
        coordinator.add(task)
        let id = try coordinator.engine(task.id, create: order("/a", name: "a"), handle: nil)
        await wait("finished") { !self.events(.finished).isEmpty }
        store.saveNow()
        let reread = TaskStore(fileURL: layout.tasksFile)
        XCTAssertEqual(reread.tasks.map(\.id), [task.id])
        XCTAssertEqual(reread.subtasks(of: task.id).map(\.id), [id])
        let next = TaskCoordinator(store: reread, layout: layout)
        XCTAssertEqual(next.startMessage(for: try XCTUnwrap(reread.tasks.first)).subtasks.map(\.state), [.completed])
    }

    func testOrdersReadTheSameFromEveryEnvironment() throws {
        func read(_ text: String) throws -> SubtaskOrder { try SubtaskOrder(json: JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) }
        let order = try read(#"""
        { "engine": "builtin/hls", "options": { "quality": "720" }, "firewall": { "names": [{ "hosts": ["a.test"], "action": "drop" }] },
          "files": [ { "name": "a", "path": "x", "size": 3, "request": { "url": "https://a.test/1", "headers": { "X": "1" }, "cookies": "jar" } },
                     { "url": "https://a.test/2" }, "https://a.test/3" ] }
        """#)
        XCTAssertEqual(order.files.map(\.request.url.path), ["/1", "/2", "/3"])
        XCTAssertEqual(order.files[0].request.headers, ["X": "1"])
        XCTAssertTrue(order.files[0].request.usesCookieJar)
        XCTAssertEqual(order.files[0].size, 3)
        XCTAssertEqual(order.options["quality"], .string("720"))
        XCTAssertEqual(order.firewall?.names.first?.action, .drop)
        XCTAssertThrowsError(try read(#"{ "files": [{ "name": "a" }] }"#)) { XCTAssertEqual($0 as? SubtaskError, .badRequest) }
        // What a page of the task's found goes by its code, however it is written.
        XCTAssertEqual(try read(#"{ "files": [{ "request": { "ref": "p_1:\#u{E9}" } }, { "ref": "p_2" }] }"#).files.map(\.request.ref), ["p_1:\u{E9}", "p_2"])
        XCTAssertThrowsError(try read(#"{ "files": ["https://a.test/"], "firewall": { "names": 3 } }"#)) { XCTAssertEqual($0 as? SubtaskError, .badFirewall) }
    }
}
