#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DMCore
import DMTestSupport
@testable import DMRuntime
import Foundation
import XCTest

/// Daemon plugins (`type: "daemon"`, plan sections 4-5): one runtime for the whole plugin that adds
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
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: StubTransport()))
        registry = PluginRegistry(layout: layout, builtinDirectory: nil, languages: ["en"])
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Options changed while a task is paused are there at its next start; nothing is started to hear of them.
    func testOptionsOfAPausedTaskWaitForItsNextStart() async throws {
        let dir = root.appendingPathComponent("src/options")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "id": "options", "name": "O", "version": "1", "engine": { "env": "js", "entry": "e.js" } }"#.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.log('loaded');
        indium.engine.onStart((start) => { indium.log('start ' + start.descriptor.options.size); indium.progress({ phase: 'started' }); });
        indium.engine.onUpdate((update) => indium.log('update ' + update.options.size));
        """.utf8).write(to: dir.appendingPathComponent("e.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let task = DownloadTask(title: "a", kind: .unknown, engine: plugin.engineRef!, entries: [TaskEntry(name: "a", request: TaskRequest(url: URL(string: "https://a.test/")!))])
        coordinator.add(task)
        func said() -> [String] { logs.entries.map(\.1) }
        try await waitUntil("it started") { said().contains { $0.contains("start undefined") } }
        coordinator.update(task.id, .options(["size": .string("small")]))
        try await waitUntil("it heard of it") { said().contains { $0.contains("update small") } }
        coordinator.pause(task.id)
        coordinator.update(task.id, .options(["size": .string("large")]))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(said().filter { $0.contains("loaded") }.count, 1)
        coordinator.resume(task.id)
        try await waitUntil("it started again") { said().contains { $0.contains("start large") } }
        XCTAssertFalse(said().contains { $0.contains("update large") })
    }

    /// "saving tells both sides, if they asked to be told": interface, engine and daemon, while they run.
    func testTheUserSavesTheSettings() async throws {
        let listen = "indium.on('settings', ({ settings, changed }) => { indium.log('WHO heard ' + changed.join() + ' ' + settings.quality + ' ' + indium.settings.speed); DONE });"
        func install(_ id: String, _ manifest: String, _ files: [String: String]) throws -> InstalledPlugin {
            let dir = root.appendingPathComponent("src/\(id)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("""
            { "id": "\(id)", "name": "N", "version": "1.0.0", \(manifest),
              "settings": [ { "name": "quality", "title": "Q", "type": "string", "value": "720" }, { "name": "speed", "title": "S", "type": "number", "value": 1 } ] }
            """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
            for (name, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
            return try registry.install(from: dir, namespace: "local")
        }
        let operations = OperationLogicHost { self.context($0) }
        var engines: [String: DownloadEngine] = [:]
        registry.onSettingChange = { [registry] id, change in
            if let plugin = registry?.plugin(id) { operations.settingsChanged(plugin, change) }
            engines[id]?.settingsChanged(change)
        }
        func save(_ plugin: InstalledPlugin, _ values: [String: JSONValue]) { try! registry.saveSettings(values, for: plugin.id) }
        func said() -> [String] { logs.entries.map(\.1).filter { $0.contains(" heard ") }.sorted() }

        // A task plugin: two pieces of code apart from each other, and each is told.
        let task = try install("both", #""type": "task", "operation": { "env": "js", "entry": "o.js" }, "engine": { "env": "js", "entry": "e.js" }"#, [
            "o.js": listen.replacingOccurrences(of: "WHO", with: "interface").replacingOccurrences(of: "DONE", with: "")
                + "indium.operation.onRequest(async () => indium.settings.quality);",
            "e.js": "indium.engine.onStart(async () => { indium.progress({ phase: 'ready ' + indium.settings.quality }); });"
                + listen.replacingOccurrences(of: "WHO", with: "engine").replacingOccurrences(of: "DONE", with: "indium.state('completed')"),
        ])
        let engine = PluginTaskEngine(ref: task.engineRef!, area: task.manifest.engine!, store: store) { self.context(task) }
        engine.coordinator = coordinator
        engines[task.id] = engine
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(task)))
        // Nobody runs: nobody is started for it.
        save(task, ["speed": .number(2)])
        XCTAssertFalse(operations.isRunning(task.id))
        let page = operations.hold(task)
        defer { page?.end() }
        let first = await operations.request(task, PluginHTTPRequest(path: "/api/x"))
        XCTAssertEqual(String(decoding: first.body, as: UTF8.self), #""720""#)
        let request = TaskRequest(url: URL(string: "https://names.example.test/a")!)
        let made = DownloadTask(title: "a", kind: .unknown, engine: task.engineRef!, entries: [TaskEntry(name: "a", request: request)])
        coordinator.add(made)
        for _ in 0..<200 where store.liveProgress[made.id]?.phase == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(store.liveProgress[made.id]?.phase, "ready 720")
        XCTAssertEqual(said(), [])
        save(task, ["quality": .string("1080"), "speed": .number(3)])
        for _ in 0..<200 where said().count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(said(), ["engine heard quality,speed 1080 3", "interface heard quality,speed 1080 3"])

        // A daemon is one program: told once.
        let daemon = try install("one", #""type": "daemon", "runtime": { "env": "js", "entry": "d.js", "parameters": ["firewall"] }"#, [
            "d.js": listen.replacingOccurrences(of: "WHO", with: "daemon").replacingOccurrences(of: "DONE", with: "")
                + "indium.operation.onRequest(async () => indium.settings.quality);",
        ])
        let own = PluginDaemonEngine(plugin: daemon, ref: daemon.engineRef!, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(daemon) }
        own.coordinator = coordinator
        engines[daemon.id] = own
        _ = await own.request(PluginHTTPRequest(path: "/api/x"))
        save(daemon, ["quality": .string("4K")])
        for _ in 0..<200 where said().count < 3 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(said().first, "daemon heard quality 4K 1")
        let after = await own.request(PluginHTTPRequest(path: "/api/x"))
        XCTAssertEqual(String(decoding: after.body, as: UTF8.self), #""4K""#)
    }

    /// A folder task without a name works apart until the engine names it; then its folder moves under
    /// the script, which goes on writing there. A name the user gave is told and stays.
    func testAnEngineNamesItsFolderWhileItRuns() async throws {
        let script = """
        onStart(async (start) => {
          const t = TASK;
          t.fs.writeText('start.json', JSON.stringify([start.kind, start.name]));
          t.setFileName('My feed');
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
            try Data(#"{ "id": "\#(id)", "name": "N", "version": "1.0.0", "type": "\#(type)", "\#(area)": { "env": "js", "entry": "a.js"\#(type == "daemon" ? #", "parameters": ["firewall"]"# : "") } }"#.utf8)
                .write(to: dir.appendingPathComponent("plugin.json"))
            try Data(js.utf8).write(to: dir.appendingPathComponent("a.js"))
            let plugin = try registry.install(from: dir, namespace: "local"), ref = try XCTUnwrap(plugin.engineRef)
            let engine: ForegroundOnlyEngine
            if type == "daemon" {
                let daemon = PluginDaemonEngine(plugin: plugin, ref: ref, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
                daemon.coordinator = coordinator
                engine = daemon
            } else {
                let own = PluginTaskEngine(ref: ref, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
                own.coordinator = coordinator
                engine = own
            }
            coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
            for chosen in [nil, "chosen-" + id] as [String?] {
                let file = ResolvedFile(name: "feed", request: TaskRequest(url: URL(string: "https://names.example.test/feed")!))
                var task = DownloadTask.made(of: [file], named: "x", engine: ref)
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
                XCTAssertTrue(done.folderName!.hasPrefix(chosen ?? "My feed"), done.folderName!)
                XCTAssertFalse(FileManager.default.fileExists(atPath: layout.stagingDir.appendingPathComponent("tasks/\(task.id.uuidString)").path))
            }
        }
    }

    func testADaemonAddsRunsAndServesItsTasksAndIsStartedAgainWithThem() async throws {
        StubTransport.stub("https://files.example.test/data.bin", .init(body: Data("binary".utf8)))
        let dir = root.appendingPathComponent("src/daemon")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "daemon", "name": "Daemon", "version": "1.0.0", "type": "daemon",
          "runtime": { "env": "js", "entry": "daemon.js",
                       "accepts": { "urls": ["*://daemon.example.test/*"], "schemes": ["demo"] },
                       "pages": [ { "id": "main", "title": "Status", "entry": "ui/index.html" } ],
                       "parameters": ["firewall", "headers"],
                       "permissions": { "network": ["daemon.example.test", "files.example.test"] } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        let starts = 0;
        const running = new Set();
        indium.daemon.onTasks((tasks) => {
          starts += 1;
          indium.fs.writeText('seen.json', JSON.stringify(tasks.map((t) => [t.title, t.state])));
        });
        indium.engine.onAdd(async (request, options) => {
          if (request.url.endsWith('/bad')) throw new MessageError('Not this one');
          indium.fs.writeText('shared.txt', 'from ' + request.url);
          return { name: 'pack', files: [
            { name: 'a.bin', request: 'https://files.example.test/data.bin' },
            { name: 'b.txt', size: 4 },
          ] };
        });
        indium.engine.onStart(async (start) => {
          const t = indium.task(start.task);
          running.add(start.task);
          if (start.children.some((x) => x.state === 'completed')) { t.state('completed'); return; }
          t.fs.writeText('b.txt', indium.fs.readText('shared.txt'));
          t.files([{ path: 'b.txt', size: 4, received: 4 }]);
          await t.create({ files: [{ name: 'a.bin', request: start.descriptor.requests[0] }] });
        });
        indium.engine.onChild(async (e) => {
          if (e.type === 'finished') { indium.task(e.task).state('completed'); running.delete(e.task); }
        });
        indium.operation.onRequest(async (req) => ({ path: req.path, starts, running: running.size }));
        """.utf8).write(to: dir.appendingPathComponent("daemon.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        XCTAssertEqual(plugin.engineRef?.id, plugin.id)

        let engine = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store,
                                  dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
        engine.idleTimeout = 0.3
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        XCTAssertEqual(coordinator.engines(for: TaskRequest(url: URL(string: "demo:thing")!)).map(\.ref.id), [plugin.id])

        do {
            _ = try await coordinator.make("https://daemon.example.test/bad")
            XCTFail("expected the plugin's message")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "Not this one")
        }

        let task = try await finished(try await coordinator.make("https://daemon.example.test/page"))
        XCTAssertEqual(task.engine.id, plugin.id)
        XCTAssertEqual(task.entries.map(\.state), [.completed, .completed], task.entries.compactMap(\.error).joined())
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
        XCTAssertEqual(seen, #"[["pack","completed"]]"#)
        try await waitUntil("idle daemon ends again") { !engine.isRunning }
    }

    func testADaemonTaskWaitingForASubtaskLetsTheRuntimeEndAndContinuesFromStart() async throws {
        let dir = root.appendingPathComponent("src/slow")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "slow", "name": "Slow", "version": "1.0.0", "type": "daemon",
          "runtime": { "env": "js", "entry": "daemon.js", "accepts": { "schemes": ["slow"] }, "parameters": ["firewall"], "permissions": { "network": ["files.example.test"] } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.engine.onAdd(async () => ({ files: [{ name: 'x.bin', request: 'https://files.example.test/x.bin' }] }));
        indium.engine.onStart(async (start) => {
          const t = indium.task(start.task);
          const [child] = start.children;
          if (child && child.state === 'completed') { t.files(child.files); t.state('completed'); return; }
          if (child) return;
          await t.create({ files: [{ name: 'x.bin', request: start.descriptor.requests[0] }] });
        });
        """.utf8).write(to: dir.appendingPathComponent("daemon.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let engine = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store,
                                  dataFolder: root.appendingPathComponent("data2")) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))

        StubTransport.stub("https://files.example.test/x.bin", .init(body: Data("x".utf8), delay: 0.5))
        let id = try await coordinator.make("slow:one")
        try await waitUntil("subtask started") { !self.store.subtasks(of: id).isEmpty }
        engine.enterBackground()
        XCTAssertFalse(engine.isRunning, "only waiting for a subtask: the runtime ends")
        engine.enterForeground()
        let task = try await finished(id)
        XCTAssertEqual(task.entries[0].state, .completed, task.entries[0].error ?? "")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("x.bin"), encoding: .utf8), "x")
    }

    /// What somebody plays, told to an engine at its start and while it runs; what it says is there can be read.
    func testAnEngineHearsWhatIsPlayed() async throws {
        let script = """
        const heard = [];
        onStart(async (start) => {
          const t = TASK;
          heard.push(start.priority);
          t.fs.writeText('b.mp4', '0123456789');
          t.files([{ path: 'a.mp4', size: 10, received: 0, ready: [] }, { path: 'b.mp4', size: 20, received: 10, ready: [[2, 10]] }]);
        });
        indium.engine.onPriority(async (event) => {
          heard.push(event.files);
          if (event.files.length) return;
          const t = EVENTTASK;
          t.fs.writeText('heard.json', JSON.stringify(heard));
          t.state('completed');
        });
        """
        for (id, type, area, start, event) in [("plays-daemon", "daemon", "runtime", "indium.task(start.task)", "indium.task(event.task)"),
                                               ("plays-task", "task", "engine", "indium", "indium")] {
            let dir = root.appendingPathComponent("src/\(id)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{ "id": "\#(id)", "name": "N", "version": "1.0.0", "type": "\#(type)", "\#(area)": { "env": "js", "entry": "a.js"\#(type == "daemon" ? #", "parameters": ["firewall"]"# : "") } }"#.utf8)
                .write(to: dir.appendingPathComponent("plugin.json"))
            let js = script.replacingOccurrences(of: "EVENTTASK", with: event).replacingOccurrences(of: "TASK", with: start)
                .replacingOccurrences(of: "\nonStart", with: "\nindium.engine.onStart")
            try Data(js.utf8).write(to: dir.appendingPathComponent("a.js"))
            let plugin = try registry.install(from: dir, namespace: "local"), ref = try XCTUnwrap(plugin.engineRef)
            let engine: ForegroundOnlyEngine
            if type == "daemon" {
                let daemon = PluginDaemonEngine(plugin: plugin, ref: ref, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
                daemon.coordinator = coordinator
                engine = daemon
            } else {
                let own = PluginTaskEngine(ref: ref, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
                own.coordinator = coordinator
                engine = own
            }
            coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
            let files = ["a.mp4", "b.mp4"].map { ResolvedFile(name: $0, request: TaskRequest(url: URL(string: "https://plays.example.test/" + $0)!)) }
            let task = DownloadTask.made(of: files, named: id, engine: ref), (a, b) = (task.entries[0].id, task.entries[1].id)
            coordinator.add(task)
            try await waitUntil("what is there is told") { self.coordinator.playsUnfinished(b, in: task.id) }
            guard case .here(let file, 6?) = coordinator.bytes(of: b, in: task.id, at: 4) else { return XCTFail("\(coordinator.bytes(of: b, in: task.id, at: 4))") }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "0123456789")
            guard case .notYet = coordinator.bytes(of: b, in: task.id, at: 0) else { return XCTFail("not there yet") }
            coordinator.want([(task.id, b), (task.id, a)])
            coordinator.want([])
            let done = try await finished(task.id)
            XCTAssertEqual(done.state, .completed, done.entries.compactMap(\.error).joined())
            let heard = layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(done.folderName)).appendingPathComponent("heard.json")
            let list = try JSONDecoder().decode([[[String: JSONValue]]].self, from: Data(contentsOf: heard))
            XCTAssertEqual(list, [[], [["path": .string("b.mp4"), "rank": .number(1), "ranges": .array([.array([.number(0), .number(20)])]), "times": .array([])], ["path": .string("a.mp4"), "rank": .number(2), "ranges": .array([.array([.number(0), .number(10)])]), "times": .array([])]], []], id)
        }
    }

    /// One program, several tasks, each with rules of its own: what is fetched for a task is held to that task's.
    func testAFetchForATaskIsHeldToTheTasksRules() async throws {
        let dir = root.appendingPathComponent("src/rules")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "rules", "name": "R", "version": "1.0.0", "type": "daemon",
          "runtime": { "env": "js", "entry": "daemon.js", "accepts": { "schemes": ["rules"] }, "parameters": ["firewall"], "permissions": { "network": ["*.example.test"] } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        const reach = async (get, host) => { try { return await (await get(`https://${host}.example.test/`)).text(); } catch (e) { return 'refused'; } };
        indium.engine.onStart(async (start) => {
          const t = indium.task(start.task);
          t.save([start.descriptor.firewall.length, await reach(t.fetch, 'a'), await reach(t.fetch, 'b'), await reach(fetch, 'b'),
                  await reach(indium.task('00000000-0000-4000-8000-000000000000').fetch, 'a')]);
          t.state({ failed: 'done' });
        });
        """.utf8).write(to: dir.appendingPathComponent("daemon.js"))
        for host in ["a", "b"] { StubTransport.stub("https://\(host).example.test/", .init(body: Data(host.utf8))) }
        let plugin = try registry.install(from: dir, namespace: "local")
        let engine = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: root.appendingPathComponent("data3")) { self.context(plugin) }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        var task = DownloadTask(title: "x", kind: .file, engine: plugin.engineRef!, entries: [TaskEntry(name: "x", request: TaskRequest(url: URL(string: "rules:x")!))])
        task.hold(to: FirewallRules(names: [.init(hosts: [HostPattern("b.example.test")])]))
        coordinator.add(task)
        let done = try await finished(task.id)
        XCTAssertEqual(done.engineState, .array([.number(1), .string("a"), .string("refused"), .string("b"), .string("refused")]))
    }

    /// The IPFS demo (Samples/indium-plugin-ipfs) against a stub trustless gateway serving the
    /// fixtures its make-fixtures.py builds: a folder of two files, one chunked over raw leaves.
    /// `indium.task(id).ffmpeg` works in that task's folder, under the plugin's rules and the task's.
    func testFFmpegForATaskWorksInItsFolderUnderItsRules() async throws {
        let dir = root.appendingPathComponent("src/film")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "id": "film", "name": "F", "version": "1", "type": "daemon", "runtime": { "env": "js", "entry": "d.js", "parameters": ["firewall"], "permissions": { "network": ["a.test", "b.test"] } } }"#.utf8)
            .write(to: dir.appendingPathComponent("plugin.json"))
        try Data("""
        indium.engine.onStart(async (start) => {
          const task = indium.task(start.task), said = [];
          task.fs.writeText('in.txt', 'four');
          await task.ffmpeg(['-i', 'in.txt', 'out.txt'], { onProgress: (p) => said.push(p.frame) });
          await task.ffmpeg(['-i', 'in.txt', 'later', 'late.txt']); // longer than the program's time, which stands still
          try { await task.ffmpeg(['-i', 'in.txt', 'fail', 'x']); } catch (e) { said.push(e.message); }
          const streams = (await task.ffprobe('out.txt')).streams.length;
          try { await indium.ffmpeg(['x']); } catch (e) { said.push(e.name); }
          task.save({ said, streams });
          task.files([{ path: 'out.txt', size: 4, received: 4 }]);
          task.state('completed');
        });
        """.utf8).write(to: dir.appendingPathComponent("d.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        let engine = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
        engine.coordinator = coordinator
        engine.timeout = 1.5
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        var task = DownloadTask(title: "out.txt", kind: .file, engine: plugin.engineRef!, entries: [TaskEntry(name: "out.txt", request: TaskRequest(url: URL(string: "https://a.test/")!))])
        var only = FirewallRules(names: [.init(hosts: [HostPattern("b.test")], action: .allow)])
        only.fallback = .drop
        task.hold(to: only)
        coordinator.add(task)
        let done = try await finished(task.id)
        XCTAssertEqual(done.state, .completed, done.entries[0].error ?? "")
        XCTAssertEqual(done.engineState?["said"], .array([.number(3), .string("Invalid data found"), .string("TypeError")]))
        XCTAssertEqual(done.engineState?["streams"], .number(2))
        let job = try XCTUnwrap(media.jobs.first)
        XCTAssertFalse(job.policy.allows(URL(string: "https://a.test/")!), "the task's rules")
        XCTAssertTrue(job.policy.allows(URL(string: "https://b.test/")!))
    }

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
        try! registry.setSetting("gateway", value: .string("https://gw.example.test/"), for: plugin.id)
        let data = root.appendingPathComponent("ipfs-data")
        let engine = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: data) { self.context(plugin) }
        engine.idleTimeout = 0.2
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))

        let whole = try await finished(try await coordinator.make("ipfs://\(info.root)"))
        XCTAssertEqual(whole.entries.map(\.state), [.completed, .completed], whole.entries.compactMap(\.error).joined())
        func sha(_ path: String) throws -> String {
            let bytes = try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(path))
            return SHA256Hex.of(bytes)
        }
        XCTAssertEqual(try sha("\(info.root)/hello.txt"), info.hello.sha256)
        XCTAssertEqual(try sha("\(info.root)/\u{76F8}\u{7247}/photo.raw"), info.photo.sha256)
        let blocks = try FileManager.default.contentsOfDirectory(atPath: data.appendingPathComponent("blocks").path)
        XCTAssertEqual(blocks.count, 7, "root, hello, the sub-folder, the file node and its three leaves: once each")

        // The same file again (a gateway link, by its own CID): every block is already there.
        let before = StubTransport.requests.count
        let copy = try await finished(try await coordinator.make("https://ipfs.example.test/ipfs/\(info.photo.cid)?filename=copy.raw"))
        XCTAssertEqual(copy.entries[0].state, .completed, copy.entries[0].error ?? "")
        XCTAssertEqual(try sha("copy.raw"), info.photo.sha256)
        XCTAssertEqual(StubTransport.requests.count, before, "nothing fetched")

        // The plugin's page adds a link itself (`indium.tasks.create` with its own engine).
        let host = OperationLogicHost(context: { self.context($0) })
        host.create = { proposal in
            XCTAssertEqual(proposal.engine, plugin.id)
            XCTAssertFalse(proposal.folder)
            let id = try await self.coordinator.make(EngineOffer(proposal.files[0].request, name: proposal.files[0].name), with: OpenOffer(engine: proposal.engine))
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

        // "Add to favorites" (plan section 7, task handles): the first link makes one folder task through
        // the new-task window and the daemon gets its handle; later links go in without asking.
        var asked = 0
        host.create = { proposal in
            asked += 1
            XCTAssertTrue(proposal.folder)
            XCTAssertEqual(proposal.engine, plugin.id)
            var task = DownloadTask.made(of: proposal.files, named: proposal.name, engine: plugin.engineRef!, source: TaskSource(pluginID: plugin.id))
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
        XCTAssertEqual(try sha("\(folder)/\(info.root)/\u{76F8}\u{7247}/photo.raw"), info.photo.sha256)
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
            _ = try await coordinator.make("ipfs://\(info.hello.cid)")
            XCTFail("expected the check to fail")
        } catch let error as UserFacingError {
            XCTAssertTrue(error.message.contains("Block check failed"), error.message)
        }
    }

    // MARK: Helpers

    private func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: registry.settingValues(for: plugin.id),
                            storage: registry.storage(for: plugin.id), transport: StubTransport(), logger: logs.logger, media: media)
    }
    private let media = RecordingMedia()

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
