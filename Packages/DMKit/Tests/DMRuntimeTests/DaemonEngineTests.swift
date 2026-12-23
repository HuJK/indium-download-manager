#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DMCore
@testable import DMRuntime
import Foundation
import XCTest

/// Daemon plugins (`type: "daemon"`, plan sections 4–5): one runtime for the whole plugin that adds
/// tasks, runs them all and answers its pages; ended when idle and started again with `tasks`.
@MainActor
final class DaemonEngineTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private let logs = LogCollector()

    override func setUp() async throws {
        StubTransport.reset()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("daemon-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: nil), transport: StubTransport(),
                                                    stagingDir: layout.stagingDir)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: StubTransport()))
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A folder task without a name works apart until the engine names it; then its folder moves under
    /// the script, which goes on writing there. A name the user gave is told and stays.
    func testAnEngineNamesItsFolderWhileItRuns() async throws {
        let script = """
        onStart(async (start) => {
          const t = TASK;
          t.fs.writeText('start.json', JSON.stringify([start.kind, start.name]));
          t.setFileName('我的訂閱');
          for (let i = 1; i <= 50; i++) t.fs.writeText('parts/' + i + '.txt', 'part ' + i);
          await new Promise((r) => setTimeout(r, 200));
          t.fs.appendText('parts/1.txt', '!');
          t.files([{ path: 'parts/1.txt', size: 7 }]);
          t.state('completed');
        });
        """
        for (id, type, area, js) in [("names-daemon", "daemon", "runtime", "indium.engine." + script.replacingOccurrences(of: "TASK", with: "indium.task(start.task)")),
                                     ("names-task", "task", "engine", "indium.engine." + script.replacingOccurrences(of: "TASK", with: "indium"))] {
            let dir = root.appendingPathComponent("src/\(id)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{ "id": "\#(id)", "name": "N", "version": "1.0.0", "type": "\#(type)", "accepts": { "urls": ["*://names.example.test/*"] }, "\#(area)": { "env": "js", "entry": "a.js" } }"#.utf8)
                .write(to: dir.appendingPathComponent("plugin.json"))
            try Data(js.utf8).write(to: dir.appendingPathComponent("a.js"))
            let plugin = try registry.install(from: dir, namespace: "local"), ref = try XCTUnwrap(plugin.engineRef)
            let engine: ForegroundOnlyEngine
            if type == "daemon" {
                let daemon = DaemonEngine(plugin: plugin, ref: ref, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
                daemon.coordinator = coordinator
                engine = daemon
            } else {
                let own = ScriptEngine(ref: ref, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
                own.coordinator = coordinator
                engine = own
            }
            coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
            for chosen in [nil, "使用者取的-" + id] as [String?] {
                let file = ResolvedFile(name: "feed", request: TaskRequest(url: URL(string: "https://names.example.test/feed")!))
                var task = DownloadTask.folder(named: "x", files: [file], engine: ref, source: TaskSource())
                task.folderName = nil
                task.place(name: chosen, title: nil)
                coordinator.add(task)
                let done = try await finished(task.id)
                XCTAssertEqual(done.state, .completed, done.entries.compactMap(\.error).joined())
                let folder = layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(done.folderName))
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("parts").path).count, 50)
                XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("parts/1.txt"), encoding: .utf8), "part 1!")
                XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("start.json"), encoding: .utf8),
                               chosen.map { #"["folder","\#($0)"]"# } ?? #"["folder",null]"#)
                XCTAssertTrue(done.folderName!.hasPrefix(chosen ?? "我的訂閱"), done.folderName!)
                XCTAssertFalse(FileManager.default.fileExists(atPath: layout.stagingDir.appendingPathComponent("tasks/\(task.id.uuidString)").path))
            }
        }
    }

    func testADaemonAddsRunsAndServesItsTasksAndIsStartedAgainWithThem() async throws {
        StubTransport.stub("https://files.example.test/data.bin", .init(body: Data("binary".utf8)))
        let dir = root.appendingPathComponent("src/daemon")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "daemon", "name": "守護", "version": "1.0.0", "type": "daemon",
          "accepts": { "urls": ["*://daemon.example.test/*"], "schemes": ["demo"] },
          "runtime": { "env": "js", "entry": "daemon.js",
                       "pages": [ { "id": "main", "title": "狀態", "entry": "ui/index.html" } ],
                       "permissions": { "network": ["daemon.example.test"], "transfers": true } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        let starts = 0;
        const running = new Set();
        indium.daemon.onTasks((tasks) => {
          starts += 1;
          indium.fs.writeText('seen.json', JSON.stringify(tasks.map((t) => [t.title, t.state])));
        });
        indium.daemon.onAdd(async (input, options) => {
          if (input.endsWith('/bad')) throw new MessageError('這個不行');
          indium.fs.writeText('shared.txt', 'from ' + input);
          return { name: 'pack', files: [
            { name: 'a.bin', request: 'https://files.example.test/data.bin' },
            { name: 'b.txt', size: 4 },
          ] };
        });
        indium.engine.onStart(async (start) => {
          const t = indium.task(start.task);
          running.add(start.task);
          if (start.descriptor.name === 'b.txt') {
            t.fs.writeText('b.txt', indium.fs.readText('shared.txt'));
            t.files([{ path: 'b.txt', size: 4, received: 4 }]);
            t.state('completed');
            running.delete(start.task);
            return;
          }
          if (start.transfers.some((x) => x.phase === 'finished')) { t.state('completed'); return; }
          await t.transfer({ request: start.descriptor.requests[0], file: 'a.bin' });
        });
        indium.engine.onTransfer(async (e) => {
          if (e.type === 'finished') { indium.task(e.task).state('completed'); running.delete(e.task); }
        });
        indium.operation.onRequest(async (req) => ({ path: req.path, starts, running: running.size }));
        """.utf8).write(to: dir.appendingPathComponent("daemon.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        XCTAssertEqual(plugin.engineRef?.id, plugin.id)
        XCTAssertTrue(PluginOperations.canResolve(plugin.manifest))

        let engine = DaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store,
                                  dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
        engine.idleTimeout = 0.3
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { self.context($0) })
        operations.daemonAdd = { _, request, options in try await engine.add(request, options: options) }
        XCTAssertEqual(operations.accepting(URL(string: "demo:thing")!).map(\.id), [plugin.id])

        do {
            _ = try await add("https://daemon.example.test/bad", operations)
            XCTFail("expected the plugin's message")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "這個不行")
        }

        let ids = try await add("https://daemon.example.test/page", operations)
        XCTAssertEqual(ids.count, 2)
        for id in ids {
            let task = try await finished(id)
            XCTAssertEqual(task.engine.id, plugin.id)
            XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        }
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("pack/a.bin"), encoding: .utf8), "binary")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("pack/b.txt"), encoding: .utf8),
                       "from https://daemon.example.test/page", "the task read the daemon's own folder")

        // Nothing running, nothing asked: the runtime ends.
        try await waitUntil("idle daemon ends") { !engine.isRunning }

        // A page's request starts it again; it first hears of its tasks.
        let response = await engine.request(PluginHTTPRequest(path: "/api/status"))
        XCTAssertEqual(response.status, 200)
        let status = try JSONDecoder().decode([String: JSONValue].self, from: response.body)
        XCTAssertEqual(status["path"], .string("/api/status"))
        XCTAssertEqual(status["starts"], .number(1), "a fresh runtime")
        XCTAssertEqual(status["running"], .number(0))
        let seen = try String(contentsOf: root.appendingPathComponent("data/seen.json"), encoding: .utf8)
        XCTAssertTrue(seen.contains(#"["a.bin","completed"]"#) && seen.contains(#"["b.txt","completed"]"#), seen)
        try await waitUntil("idle daemon ends again") { !engine.isRunning }
    }

    func testADaemonTaskWaitingForATransferLetsTheRuntimeEndAndContinuesFromStart() async throws {
        let dir = root.appendingPathComponent("src/slow")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "slow", "name": "慢", "version": "1.0.0", "type": "daemon",
          "accepts": { "schemes": ["slow"] },
          "runtime": { "env": "js", "entry": "daemon.js", "permissions": { "network": ["files.example.test"], "transfers": true } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.daemon.onAdd(async (input) => [{ name: 'x.bin', request: 'https://files.example.test/x.bin' }]);
        indium.engine.onStart(async (start) => {
          const t = indium.task(start.task);
          const done = start.transfers.find((x) => x.phase === 'finished');
          if (done) { t.files([{ path: 'x.bin', size: 1, received: 1 }]); t.state('completed'); return; }
          if (start.transfers.length) return;
          await t.transfer({ request: start.descriptor.requests[0], file: 'x.bin' });
        });
        """.utf8).write(to: dir.appendingPathComponent("daemon.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let engine = DaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store,
                                  dataFolder: root.appendingPathComponent("data2")) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { self.context($0) })
        operations.daemonAdd = { _, request, options in try await engine.add(request, options: options) }

        StubTransport.stub("https://files.example.test/x.bin", .init(body: Data("x".utf8), delay: 0.5))
        let ids = try await add("slow:one", operations)
        try await waitUntil("transfer started") { !(self.coordinator.transfers?.statuses(taskID: ids[0]).isEmpty ?? true) }
        engine.enterBackground()
        XCTAssertFalse(engine.isRunning, "only waiting for a transfer: the runtime ends")
        engine.enterForeground()
        let task = try await finished(ids[0])
        XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("x.bin"), encoding: .utf8), "x")
    }

    /// The IPFS demo (Samples/indium-plugin-ipfs) against a stub trustless gateway serving the
    /// fixtures its make-fixtures.py builds: a folder of two files, one chunked over raw leaves.
    func testTheIPFSSampleVerifiesBlocksSharesThemAndRebuildsTheFolder() async throws {
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Samples/indium-plugin-ipfs").standardizedFileURL
        let fixtures = root.appendingPathComponent("fixtures")
        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        python.arguments = ["-I", sample.appendingPathComponent("test/make-fixtures.py").path, fixtures.path]
        python.standardOutput = FileHandle.nullDevice
        do { try python.run() } catch { throw XCTSkip("no python3") }
        python.waitUntilExit()
        try XCTSkipIf(python.terminationStatus != 0, "make-fixtures.py failed")
        struct Info: Decodable {
            struct File: Decodable { var cid: String; var sha256: String; var size: Int }
            var root: String
            var hello: File
            var photo: File
        }
        let info = try JSONDecoder().decode(Info.self, from: Data(contentsOf: fixtures.appendingPathComponent("fixtures.json")))
        let cars = fixtures.appendingPathComponent("car")
        for name in try FileManager.default.contentsOfDirectory(atPath: cars.path) {
            let parts = name.split(separator: ".")
            StubTransport.stub("https://gw.example.test/ipfs/\(parts[0])?format=car&dag-scope=\(parts[1])",
                               .init(headers: ["Content-Type": "application/vnd.ipld.car"],
                                     body: try Data(contentsOf: cars.appendingPathComponent(name))))
        }

        let plugin = try registry.install(from: sample, namespace: "local")
        registry.setSetting("gateway", value: .string("https://gw.example.test/"), for: plugin.id)
        let data = root.appendingPathComponent("ipfs-data")
        let engine = DaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: data) { self.context(plugin) }
        engine.idleTimeout = 0.2
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { self.context($0) })
        operations.daemonAdd = { _, request, options in try await engine.add(request, options: options) }

        let ids = try await add("ipfs://\(info.root)", operations)
        XCTAssertEqual(ids.count, 2)
        for id in ids {
            let task = try await finished(id)
            XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        }
        func sha(_ path: String) throws -> String {
            let bytes = try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(path))
            return SHA256Hex.of(bytes)
        }
        XCTAssertEqual(try sha("\(info.root)/hello.txt"), info.hello.sha256)
        XCTAssertEqual(try sha("\(info.root)/相片/photo.raw"), info.photo.sha256)
        let blocks = try FileManager.default.contentsOfDirectory(atPath: data.appendingPathComponent("blocks").path)
        XCTAssertEqual(blocks.count, 7, "root, hello, the sub-folder, the file node and its three leaves: once each")

        // The same file again (a gateway link, by its own CID): every block is already there.
        let before = StubTransport.requests.count
        let again = try await add("https://ipfs.example.test/ipfs/\(info.photo.cid)?filename=copy.raw", operations)
        let copy = try await finished(again[0])
        XCTAssertEqual(copy.entries[0].state, .completed, copy.entries[0].error ?? "")
        XCTAssertEqual(try sha("copy.raw"), info.photo.sha256)
        XCTAssertEqual(StubTransport.requests.count, before, "nothing fetched")

        // The plugin's page adds a link itself (`indium.tasks.create` with its own engine).
        let host = OperationLogicHost(context: { self.context($0) })
        host.create = { proposal in
            XCTAssertEqual(proposal.engine, plugin.id)
            XCTAssertFalse(proposal.folder)
            let id = try await self.addResolution(proposal.resolution)[0]
            return .object(["id": .string(id.uuidString), "managed": .bool(false)])
        }
        engine.operations = host
        try await waitUntil("the runtime ends, to start again with indium.tasks") { !engine.isRunning }
        let body = try JSONSerialization.data(withJSONObject: ["input": "ipfs://\(info.hello.cid)?filename=again.txt"])
        let response = await engine.request(PluginHTTPRequest(method: "POST", path: "/api/add", body: body))
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        try await waitUntil("proposed task finishes") {
            self.store.tasks.contains { $0.title == "again.txt" && $0.entries.allSatisfy { $0.state == .completed } }
        }
        XCTAssertEqual(try sha("again.txt"), info.hello.sha256)

        // 「加到收藏」 (plan section 7, task handles): the first link makes one folder task through
        // the new-task window and the daemon gets its handle; later links go in without asking.
        var asked = 0
        host.create = { proposal in
            asked += 1
            XCTAssertTrue(proposal.folder)
            XCTAssertEqual(proposal.engine, plugin.id)
            var task = DownloadTask.folder(named: proposal.resolution.resource.name ?? "x", files: proposal.resolution.resource.files,
                                           engine: plugin.engineRef!, source: TaskSource(pluginID: plugin.id))
            task.managedBy = plugin.id
            self.coordinator.add(task)
            return .object(["id": .string(task.id.uuidString), "managed": .bool(true)])
        }
        var active = true
        let handles = PluginTaskHandles(coordinator: coordinator, isActive: { _ in active })
        host.handle = { plugin, action, id, args in try handles.call(plugin, action: action, id: id, args: args) }
        func collect(_ input: String) async throws -> [String: Any] {
            let body = try JSONSerialization.data(withJSONObject: ["input": input])
            let response = await engine.request(PluginHTTPRequest(method: "POST", path: "/api/collect", body: body))
            XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }
        let first = try await collect("ipfs://\(info.hello.cid)?filename=one.txt")
        XCTAssertEqual(first["created"] as? Bool, true)
        let collection = try XCTUnwrap((first["task"] as? String).flatMap(UUID.init(uuidString:)))
        try await waitUntil("the collection's first file") {
            self.store.task(collection)?.entries.allSatisfy { $0.state == .completed } == true
        }
        let second = try await collect("ipfs://\(info.root)")
        XCTAssertEqual(second["added"] as? Int, 2)
        XCTAssertEqual(asked, 1, "the second link went in through the handle")
        try await waitUntil("the collection's added files") {
            guard let task = self.store.task(collection) else { return false }
            return task.entries.count == 3 && task.entries.allSatisfy { $0.state == .completed }
        }
        let folder = try XCTUnwrap(store.task(collection)?.folderName)
        XCTAssertEqual(try sha("\(folder)/one.txt"), info.hello.sha256)
        XCTAssertEqual(try sha("\(folder)/\(info.root)/hello.txt"), info.hello.sha256)
        XCTAssertEqual(try sha("\(folder)/\(info.root)/相片/photo.raw"), info.photo.sha256)
        // The same name again gets a number instead of overwriting.
        _ = try await collect("ipfs://\(info.hello.cid)?filename=one.txt")
        try await waitUntil("the renamed copy") {
            self.store.task(collection)?.entries.contains { $0.name == "one (2).txt" && $0.state == .completed } == true
        }
        // Turned off (or taken back): the handle is gone, and the next link asks again.
        active = false
        let third = try await collect("ipfs://\(info.hello.cid)?filename=two.txt")
        XCTAssertEqual(third["created"] as? Bool, true)
        XCTAssertEqual(asked, 2)
        active = true
        XCTAssertEqual(try handles.call(plugin, action: "info", id: collection, args: .null)["files"]?.arrayValue?.count, 4)
        // Taken back by the user: the task stays, the handle answers nothing and changes nothing.
        coordinator.releaseHandles(of: plugin.id)
        XCTAssertNil(store.task(collection)?.managedBy)
        XCTAssertEqual(try handles.call(plugin, action: "handle", id: collection, args: .null), .null)
        XCTAssertThrowsError(try handles.call(plugin, action: "pause", id: collection, args: .null))

        // A gateway that changes a block is caught.
        var bad = try Data(contentsOf: cars.appendingPathComponent("\(info.hello.cid).block.car"))
        bad[bad.count - 2] ^= 0x01
        try FileManager.default.removeItem(at: data.appendingPathComponent("blocks/\(info.hello.cid)"))
        StubTransport.stub("https://gw.example.test/ipfs/\(info.hello.cid)?format=car&dag-scope=block", .init(body: bad))
        do {
            _ = try await add("ipfs://\(info.hello.cid)", operations)
            XCTFail("expected the check to fail")
        } catch let error as UserFacingError {
            XCTAssertTrue(error.message.contains("區塊驗證失敗"), error.message)
        }
    }

    // MARK: Helpers

    private func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id),
                            storage: registry.storage(for: plugin.id), transport: StubTransport(), logger: logs.logger)
    }

    private func add(_ url: String, _ operations: PluginOperations) async throws -> [UUID] {
        let request = TaskRequest(url: URL(string: url)!)
        let resolved = try await operations.resolve(request)
        let resolution = try XCTUnwrap(resolved)
        let batch = try TaskBatch.from(resolution.resource, source: TaskSource(pluginID: resolution.plugin.id, originURL: request.url),
                                       fallbackTitle: "x") { file in
            let index = resolution.resource.files.firstIndex(of: file) ?? 0
            guard case .chosen(let ref) = try self.coordinator.select(.named(resolution.engine(for: index)!), for: [file.request]) else {
                throw EngineSelectionError.noEngine
            }
            return ref
        }
        coordinator.add(batch)
        return batch.tasks.map(\.id)
    }

    private func addResolution(_ resolution: PluginResolution) async throws -> [UUID] {
        let batch = try TaskBatch.from(resolution.resource, source: TaskSource(pluginID: resolution.plugin.id),
                                       fallbackTitle: "x") { file in
            let index = resolution.resource.files.firstIndex(of: file) ?? 0
            let named = resolution.engine(for: index) ?? resolution.plugin.id
            guard case .chosen(let ref) = try self.coordinator.select(.named(named), for: [file.request]) else {
                throw EngineSelectionError.noEngine
            }
            return ref
        }
        coordinator.add(batch)
        return batch.tasks.map(\.id)
    }

    private func finished(_ id: UUID) async throws -> DownloadTask {
        try await waitUntil("task finishes") {
            guard let task = self.store.task(id) else { return true }
            return task.entries.allSatisfy { [.completed, .failed].contains($0.state) }
        }
        return try XCTUnwrap(store.task(id))
    }

    private func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

enum SHA256Hex {
    static func of(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        return Crypto.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #endif
    }
}
