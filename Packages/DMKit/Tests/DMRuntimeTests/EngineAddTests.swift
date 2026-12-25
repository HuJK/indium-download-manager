import DMCore
@testable import DMRuntime
import DMTestSupport
import Foundation
import XCTest

/// `indium.engine.onAdd`, a picked file, and `indium.prompt.files`: the same for a task's engine and for a daemon.
@MainActor
final class EngineAddTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private var desk: ProgramDesk!
    private let user = FakeUser()
    private let logs = LogCollector()

    override func setUp() async throws {
        StubTransport.reset()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("engine-add-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        begin()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// What a launch of the app makes.
    private func begin() {
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: StubTransport()))
        desk = ProgramDesk(coordinator: coordinator)
        desk.prompter = user
        desk.plugin = { [registry] in registry?.plugin($0) }
        coordinator.onTaskChange = { [desk] in desk?.taskChanged($0) }
    }

    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "\(what); log: \(logs.entries.map(\.1)); tasks: \(store.tasks.map { "\($0.title) \($0.state) \($0.entries.compactMap(\.error))" })", line: line)
    }

    private func text(_ path: String) -> String? { try? String(contentsOf: layout.downloadsRoot.appendingPathComponent(path), encoding: .utf8) }

    /// A plugin whose engine is this script, registered: a task's engine or a daemon.
    @discardableResult
    private func plug(_ id: String, daemon: Bool = false, _ area: String = "", _ script: String) throws -> InstalledPlugin {
        let dir = root.appendingPathComponent("src/\(id)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "\(id)", "name": "The \(id)", "version": "1", "type": "\(daemon ? "daemon" : "task")",
          "\(daemon ? "runtime" : "engine")": { "env": "js", "entry": "e.js", \(area) "permissions": { "network": ["*"] } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: dir.appendingPathComponent("e.js"))
        let plugin = try registry.install(from: dir, namespace: "local")
        try start(plugin)
        return plugin
    }

    private func start(_ plugin: InstalledPlugin) throws {
        let context: @MainActor () -> PluginScriptContext = { [registry, logs] in
            PluginScriptContext(plugin: plugin, settings: [:], storage: registry!.storage(for: plugin.id), transport: StubTransport(), logger: logs.logger)
        }
        let declaration = try XCTUnwrap(EngineDeclaration.plugin(plugin))
        if plugin.manifest.type == .daemon {
            let engine = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: root.appendingPathComponent("data-" + plugin.manifest.id), context: context)
            (engine.coordinator, engine.desk) = (coordinator, desk)
            coordinator.register(engine, declaration: declaration)
        } else {
            let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store, context: context)
            (engine.coordinator, engine.desk) = (coordinator, desk)
            coordinator.register(engine, declaration: declaration)
        }
    }

    private func pick(_ name: String, _ bytes: String, for plugin: InstalledPlugin) throws -> PickedFile {
        let folder = root.appendingPathComponent("picked-\(UUID().uuidString)"), file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: file)
        return try PickedFile(file, engine: plugin.engineRef!)
    }

    // MARK: A file

    /// Read while there is no task, saved once there is one; the next launch of the app has it still.
    func testAFileThatTheUserPicked() async throws {
        for daemon in [false, true] {
            let id = daemon ? "filesd" : "files"
            let plugin = try plug(id, daemon: daemon, #""parameters": ["firewall", { "file": ["\#(id)"] }], "#, """
            const task = (id) => \(daemon ? "indium.task(id)" : "indium");
            const text = (bytes) => String.fromCharCode(...bytes);
            indium.engine.onAdd(async (request, options) => {
              const { file } = request;
              let early = '';
              try { await file.save('x'); } catch (e) { early = e.name; }
              const names = text(await file.read(0, file.size)).trim().split(' ');
              return { name: [file.name, file.size, text(await file.read(2, 3)), early].join(','), files: names.map((name) => ({ name, request: { url: 'https://a.test/' + name, labels: { name } } })) };
            });
            indium.engine.onStart(async (start) => {
              const t = task(start.task);
              if (!start.saved) { t.save('once'); return t.progress({ phase: 'waits' }); }
              await start.file.save('in/copy.lst');
              t.files([{ path: 'in/copy.lst', size: start.file.size, received: start.file.size }, { path: start.descriptor.requests[0].labels.name, size: 0, received: 0 }]);
              t.fs.writeText(start.descriptor.requests[0].labels.name, start.files.map((f) => f.name).join());
              t.state('completed');
            });
            """)
            XCTAssertEqual(coordinator.engines(for: .picked("a.\(id.uppercased())"), file: "a.\(id.uppercased())").map(\.ref), [plugin.engineRef])
            let plan = try await coordinator.workOut(EngineOffer(try pick("a.\(id)", "one two", for: plugin)))
            XCTAssertEqual(plan.answer.name, "a.\(id),7,e t,InvalidStateError")
            let new = try NewTask([(plan, [1])], source: TaskSource(pluginID: plugin.id), placement: TaskPlacement(name: id)), task = new.task.id
            try coordinator.add(new)
            await wait("it waits") { self.store.liveProgress[task]?.phase == "waits" }
            store.saveNow()
            // The app ends and starts again.
            store = TaskStore(fileURL: layout.tasksFile)
            begin()
            try start(plugin)
            coordinator.restartRunning(engine: plugin.engineRef!.id)
            await wait("done") { self.store.task(task)?.state == .completed }
            XCTAssertEqual(text("\(id)/in/copy.lst"), "one two")
            XCTAssertEqual(text("\(id)/two"), "two")
            XCTAssertFalse(FileManager.default.fileExists(atPath: layout.pickedDir.appendingPathComponent(task.uuidString).path), "nobody needs it any more")
        }
    }

    // MARK: Answers

    func testAnswersOfAScript() async throws {
        try plug("answers", #""accepts": { "urls": ["*://a.test/*"] }, "#, """
        let asked = 0;
        indium.engine.onAdd(async ({ url }) => {
          asked += 1;
          switch (new URL(url).pathname) {
            case '/no': return null;
            case '/nothing': return undefined;
            case '/yes': return true;
            case '/broken': throw new TypeError('oops');
            case '/said': throw new MessageError('Gone');
            case '/files': return { files: ['b.bin', { url: 'c.bin', name: 'c' }] };
            case '/fresh': return { files: [{ name: String(asked) }] };
            default: return { files: 3 };
          }
        });
        """)
        func plan(_ path: String) async throws -> EnginePlan { try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: "https://a.test/" + path)!))) }
        var made = try await plan("no")
        XCTAssertEqual(made.engine, .http)
        made = try await plan("nothing")
        XCTAssertEqual(made.engine, .http)
        made = try await plan("yes")
        XCTAssertEqual(made.engine.id, "local/answers")
        XCTAssertNil(made.answer.files)
        made = try await plan("files")
        XCTAssertEqual(made.files.map(\.request.url.absoluteString), ["https://a.test/b.bin", "https://a.test/c.bin"])
        for _ in 0..<2 {
            made = try await plan("fresh")
            XCTAssertEqual(made.files.map(\.name), ["1"], "a runtime of its own each time")
        }
        for (path, said) in [("broken", "oops"), ("said", "Gone"), ("else", "onAdd answers null")] {
            do { _ = try await plan(path); XCTFail(path) } catch { XCTAssertTrue(error.localizedDescription.contains(said), "\(path): \(error.localizedDescription)") }
        }
    }

    /// Neither onAdd nor onStart, only one of them, both: all of them are engines.
    /// The user closes the window while the engine still looks: nobody waits, and a daemon does not run on for it.
    func testNobodyWaitsForTheAnswerAnyMore() async throws {
        for daemon in [false, true] {
            let id = daemon ? "slowd" : "slow"
            let plugin = try plug(id, daemon: daemon, #""parameters": ["url", "firewall"], "accepts": { "schemes": ["\#(id)"] }, "#,
                                  "indium.engine.onStart(() => {}); indium.engine.onAdd(() => { indium.log('\(id) asked'); return new Promise(() => {}); });")
            let engine = coordinator.engine(for: plugin.engineRef!) as? PluginDaemonEngine
            engine?.idleTimeout = 0.1
            let asking = Task { try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: "\(id):x")!))) }
            await wait("asked") { logs.entries.contains { $0.1 == "\(id) asked" } }
            asking.cancel()
            do {
                _ = try await asking.value
                XCTFail("there was no answer")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            await wait("ended") { engine?.ownSeat == nil }
        }
    }

    func testWhatAPluginLeavesOutTheAppDoes() async throws {
        for name in ["1", "2", "x"] { StubTransport.stub("https://a.test/\(name)", .init(body: Data(name.utf8))) }
        try plug("lister", #""accepts": { "urls": ["*://a.test/list*"] }, "#, """
        indium.engine.onAdd(() => ({ name: 'L', files: [{ name: 'one', url: 'https://a.test/1' }, { name: 'two', path: 'sub', url: 'https://a.test/2' }] }));
        """)
        let list = try await coordinator.make("https://a.test/list")
        await wait("the app gets them") { self.store.task(list)?.state == .completed }
        XCTAssertEqual([text("L/one"), text("L/sub/two")], ["1", "2"])
        XCTAssertEqual(store.task(list)?.engine.id, "local/lister")

        try plug("doer", #""accepts": { "urls": ["*://a.test/do*"] }, "#, """
        indium.engine.onStart((start) => { indium.fs.writeText('made.txt', start.descriptor.requests[0].url); indium.files([{ path: 'made.txt', size: 1, received: 1 }]); indium.state('completed'); });
        """)
        let done = try await coordinator.make("https://a.test/do")
        await wait("it does") { self.store.task(done)?.state == .completed }
        XCTAssertEqual(text(store.task(done)?.entries.first?.savedPath ?? ""), "https://a.test/do")
    }

    /// `url[]`: a pile of addresses is one task, and the engine's program has them all.
    func testSeveralAddressesInOneTask() async throws {
        for daemon in [false, true] {
            let id = daemon ? "piled" : "pile"
            let plugin = try plug(id, daemon: daemon, #""parameters": ["url[]", "firewall"], "accepts": { "schemes": ["\#(id)"] }, "#, """
            indium.engine.onStart((start) => {
              const t = \(daemon ? "indium.task(start.task)" : "indium");
              for (const [i, file] of start.files.entries()) t.fs.writeText(file.name, start.descriptor.requests[i].url);
              t.files(start.files.map((file) => ({ path: file.name, size: 1, received: 1 })));
              t.state('completed');
            });
            """)
            XCTAssertEqual(coordinator.selector.declaration(for: plugin.id)?.takesSeveral, true)
            var lines: [(plan: EnginePlan, keep: Set<Int>?)] = []
            for name in ["a.txt", "b.txt"] { lines.append((try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: "\(id)://h/\(name)")!))), nil)) }
            let new = try NewTask(lines, folder: id, source: TaskSource(pluginID: plugin.id))
            try coordinator.add(new)
            await wait("done") { self.store.task(new.task.id)?.state == .completed }
            XCTAssertEqual([text("\(id)/a.txt"), text("\(id)/b.txt")], ["\(id)://h/a.txt", "\(id)://h/b.txt"])
        }
    }

    // MARK: Which files

    /// "The torrent takes minutes to list its files": the task is there first, and its program asks once it knows.
    func testAProgramLetsTheUserChooseLater() async throws {
        for daemon in [false, true] {
            let id = daemon ? "laterd" : "later"
            let plugin = try plug(id, daemon: daemon, #""parameters": ["firewall"], "accepts": { "schemes": ["\#(id)"] }, "#, """
            indium.engine.onStart(async (start) => {
              const t = \(daemon ? "indium.task(start.task)" : "indium");
              const all = [{ name: '1.txt' }, { name: '2.txt', path: 'sub', size: 5 }, { name: '3.txt' }];
              const single = await t.prompt.files([{ name: 'alone' }]);
              const chosen = start.choose ? await t.prompt.files(all) : all;
              if (!chosen) return t.progress({ phase: 'closed' });
              if (start.saved !== 'asked') { t.save('asked'); return t.progress({ phase: chosen.map((f) => f.name).join() + single.length }); }
              const again = await t.prompt.files(all);
              for (const f of again) t.fs.writeText((f.path ? f.path + '/' : '') + f.name, 'x');
              t.files(again.map((f) => ({ path: (f.path ? f.path + '/' : '') + f.name, size: 1, received: 1 })));
              t.setFileName('\(id)');
              t.state('completed');
            });
            """)
            let before = user.shown.count
            let new = try NewTask(unlisted: EngineOffer(TaskRequest(url: URL(string: "\(id)://x")!)), engine: plugin.engineRef!, OpenOffer(), source: TaskSource(pluginID: plugin.id)), task = new.task.id
            try coordinator.add(new)
            await wait("asked") { self.user.shown.count == before + 1 }
            XCTAssertEqual(store.task(task)?.state, .needsUser)
            let question = user.shown[before]
            XCTAssertEqual(question.prompt.kind, .files)
            XCTAssertEqual(question.prompt.files?.map(\.innerPath), ["1.txt", "sub/2.txt", "3.txt"])
            question.answer(.array([.number(1), .number(2)]))
            await wait("it goes on") { self.store.liveProgress[task]?.phase == "2.txt,3.txt1" }
            // Started again: nobody is asked twice.
            coordinator.pause(task)
            await wait("paused") { self.store.task(task)?.state == .paused }
            coordinator.resume(task)
            await wait("done") { self.store.task(task)?.state == .completed }
            XCTAssertEqual(user.shown.count, before + 1)
            XCTAssertEqual([text("\(id)/sub/2.txt"), text("\(id)/3.txt"), text("\(id)/1.txt")], ["x", "x", nil])
        }
    }

    /// The list comes from onAdd, but the user did not wait for it: the app asks with the same list.
    func testTheAppAsksWithTheListOfOnAdd() async throws {
        for name in ["1", "2", "3"] { StubTransport.stub("https://a.test/\(name)", .init(body: Data(name.utf8))) }
        let plugin = try plug("slow", #""accepts": { "urls": ["*://a.test/list"] }, "#, """
        indium.engine.onAdd(async () => {
          await new Promise((r) => setTimeout(r, 200));
          return { name: 'S', files: ['1', '2', '3'].map((name) => ({ name, url: 'https://a.test/' + name })) };
        });
        """)
        let new = try NewTask(unlisted: EngineOffer(TaskRequest(url: URL(string: "https://a.test/list")!)), engine: plugin.engineRef!, OpenOffer(), source: TaskSource()), id = new.task.id
        try coordinator.add(new)
        await wait("asked") { self.user.shown.count == 1 }
        XCTAssertEqual(store.task(id)?.state, .needsUser)
        XCTAssertEqual(user.shown[0].plugin?.id, plugin.id)
        user.shown[0].answer(.array([.number(2)]))
        await wait("done") { self.store.task(id)?.state == .completed }
        XCTAssertEqual(store.task(id)?.entries.map(\.savedPath), ["S/3"])
    }
}
