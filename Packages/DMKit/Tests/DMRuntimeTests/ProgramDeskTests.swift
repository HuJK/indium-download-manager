import DMCore
@testable import DMRuntime
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// Pages, what they find, and questions to the user, for plugins' programs (design section 0, the three gaps).
@MainActor
final class ProgramDeskTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private var desk: ProgramDesk!
    private let user = FakeUser()
    private let logs = LogCollector()
    private var pages: [FakePage] = []
    private var orders: [ProgramPageOrder] = []

    override func setUp() async throws {
        StubTransport.reset()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: StubTransport()))
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        desk = ProgramDesk(coordinator: coordinator)
        desk.prompter = user
        desk.plugin = { [registry] in registry?.plugin($0) }
        desk.openPage = { [unowned self] order in
            orders.append(order)
            let page = FakePage()
            pages.append(page)
            return page
        }
        coordinator.onTaskChange = { [desk] in desk?.taskChanged($0) }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async {
        for _ in 0..<300 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "\(what); log: \(logs.entries.map(\.1))", file: file, line: line)
    }

    private func install(_ id: String, _ areas: String, _ files: [String: String], type: String = "task") throws -> InstalledPlugin {
        let dir = root.appendingPathComponent("src/\(id)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "id": "\#(id)", "name": "Name", "version": "1", "type": "\#(type)", \#(areas) }"#.utf8)
            .write(to: dir.appendingPathComponent("plugin.json"))
        for (name, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
        return try registry.install(from: dir, namespace: "local")
    }

    private func context(_ plugin: InstalledPlugin) -> PluginScriptContext {
        PluginScriptContext(plugin: plugin, settings: [:], storage: registry.storage(for: plugin.id), transport: StubTransport(), logger: logs.logger)
    }

    /// A plugin with an engine area only, running.
    @discardableResult
    private func engine(_ script: String, parameters: String = "", files: [String: String] = [:], timeout: TimeInterval = 60) throws -> (InstalledPlugin, PluginTaskEngine) {
        let plugin = try install("p", #"""
        "engine": { "env": "js", "entry": "e.js"\#(parameters), "permissions": { "web": { "navigate": ["a.test", "*.a.test"], "sniff": ["mse"] } } }
        """#, files.merging(["e.js": script]) { $1 })
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        engine.desk = desk
        engine.timeout = timeout
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        return (plugin, engine)
    }

    private func task(_ plugin: InstalledPlugin) -> DownloadTask {
        let request = TaskRequest(url: URL(string: "https://a.test/x")!)
        return DownloadTask(title: "x", kind: .unknown, engine: plugin.engineRef!, entries: [TaskEntry(name: "x", request: request)],
                            descriptor: TaskDescriptor(engine: plugin.engineRef!.id, requests: [.request(request)]))
    }

    private func phase(_ task: DownloadTask) -> String? { store.liveProgress[task.id]?.phase }

    // MARK: Stopping

    /// Paused, and resumed at once: the one that tidies up still is in the folder, and the next is not until it is through.
    func testAProgramWaitsForTheOneBeforeIt() async throws {
        let (plugin, _) = try engine("""
        indium.engine.onStart(async (e) => {
          const was = await indium.fs.exists('left.txt');
          await indium.fs.writeText('left.txt', 'x');
          indium.progress({ phase: 'found ' + was });
        });
        indium.engine.onStop(async () => {
          await new Promise((done) => setTimeout(done, 400));
          await indium.fs.remove('left.txt');
        });
        """)
        let task = task(plugin)
        coordinator.add(task)
        await wait("it works") { self.phase(task) == "found false" }
        for _ in 0..<2 {
            coordinator.pause(task.id)
            coordinator.resume(task.id)
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let folder = coordinator.folder(for: try XCTUnwrap(store.task(task.id)))
        XCTAssertEqual(phase(task), "found false", "log: \(logs.entries.map(\.1))")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("left.txt").path), "the one before took it away")
    }

    // MARK: Pages

    func testATaskOpensAPageNobodySees() async throws {
        let (plugin, _) = try engine("""
        const said = [];
        indium.engine.onPage(async (e) => {
          said.push(e.type + ':' + (e.state || (e.data && e.data.n) || e.by || ''));
          if (e.type === 'message') {
            const answer = await e.page.evaluate((arg) => arg.a + 1, { a: 1 });
            await e.page.addScript(() => { window.x = 1; }, { runAt: 'end' });
            await e.page.reload();
            await e.page.close();
            indium.progress({ phase: said.join() + ' ' + answer.body + answer.arg.a + ' ' + (await indium.web.pages()).length });
          }
        });
        indium.engine.onStart(async (start) => {
          const page = await indium.web.open({ url: 'https://a.test/list', userAgent: 'UA' });
          indium.log([page.url, page.title, page.given, start.pages.length].join('|'));
        });
        """)
        let task = task(plugin)
        coordinator.add(task)
        await wait("opened") { self.logs.entries.contains { $0.1 == "https://a.test/list|T|false|0" } }
        XCTAssertEqual(orders[0].userAgent, "UA")
        XCTAssertFalse(orders[0].isShown)
        pages[0].onEvent?(.message(["n": 7], url: nil, mainFrame: true))
        await wait("closed by the program") { self.phase(task) != nil }
        XCTAssertEqual(phase(task), "message:7,closed:program true1 0")
        XCTAssertEqual(pages[0].scripts, ["(() => { window.x = 1; })();|end"])
        XCTAssertEqual(pages[0].actions, [.reload])
        XCTAssertTrue(pages[0].isEnded)
    }

    /// Its own pages end with the run; one that was given stays until the task ends.
    func testAPageMovesIntoATask() async throws {
        let (plugin, _) = try engine("""
        indium.engine.onStart(async (start) => {
          await indium.web.open();
          indium.save(1);
          indium.progress({ phase: start.pages.map((p) => p.id + p.given).join() });
          if (start.saved) indium.state('completed');
        });
        """, parameters: #", "parameters": ["webview"]"#)
        let declaration = try XCTUnwrap(EngineDeclaration.plugin(plugin))
        XCTAssertTrue(declaration.madeByHand == false, "nobody can write a page down")
        XCTAssertThrowsError(try coordinator.select(.named(plugin.engineRef!.id), for: [TaskRequest(url: URL(string: "https://a.test/x")!)]))
        let given = FakePage(given: true), handle = FakePageHandle(given, plugin.engineRef!)
        let task = task(plugin)
        coordinator.add(task, handle: handle)
        await wait("the program has it") { self.phase(task) == given.id + "true" }
        XCTAssertTrue(handle.isTaken)
        coordinator.pause(task.id)
        await wait("its own page went") { self.pages.first?.isEnded == true }
        XCTAssertFalse(given.isEnded)
        coordinator.resume(task.id)
        await wait("done") { self.store.task(task.id)?.state == .completed }
        await wait("and so is the page") { given.isEnded }
    }

    /// A task that waits keeps the page where it is. When it is gone by the time the task starts, or after the app was ended, the program gets
    /// one that says why, in every run.
    func testAPageThatIsGoneSaysWhy() async throws {
        let (plugin, engine) = try engine("""
        indium.engine.onStart(async (start) => {
          const [page] = start.pages;
          indium.progress({ phase: [start.pages.length, page.kind, page.url, page.given, page.gone].join() });
          if (start.saved) await page.evaluate('1');
          indium.save(1);
        });
        """, parameters: #", "parameters": ["webview"]"#)
        coordinator.maxConcurrent = 1
        let first = task(plugin), second = task(plugin)
        coordinator.add(first, handle: FakePageHandle(FakePage(given: true), plugin.engineRef!))
        let handle = FakePageHandle(nil, plugin.engineRef!)
        coordinator.add(second, handle: handle)
        XCTAssertTrue(store.task(second.id)!.isWaitingInQueue, "a page can wait")
        XCTAssertFalse(handle.isTaken)
        await wait("the first runs") { self.phase(first)?.hasPrefix("1,page") == true }
        coordinator.pause(first.id)
        await wait("the page was closed meanwhile") { self.phase(second) == "1,page,https://a.test/page,true,The page was closed" }
        coordinator.pause(second.id)
        store.setLiveProgress(second.id, nil)
        coordinator.resume(second.id)
        await wait("the next run hears of it, too, and what it asks of the page fails") { self.store.task(second.id)?.state == .failed }
        XCTAssertTrue(store.task(second.id)?.entries[0].error?.contains("The page was closed") == true, store.task(second.id)?.entries[0].error ?? "")

        // The app ended while the first was at work.
        coordinator.resume(first.id)
        XCTAssertEqual(store.task(first.id)?.given?.kind, "webview")
        store.saveNow()
        let again = TaskStore(fileURL: layout.tasksFile), launched = TaskCoordinator(store: again, layout: layout), desk = ProgramDesk(coordinator: launched)
        let other = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: again) { self.context(plugin) }
        (other.coordinator, other.desk) = (launched, desk)
        launched.register(other, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        await wait("it hears why") { again.task(first.id)?.state == .failed }
        XCTAssertTrue(again.task(first.id)?.entries[0].error?.contains("The app was closed meanwhile") == true, again.task(first.id)?.entries[0].error ?? "")
        withExtendedLifetime((engine, desk)) {}
    }

    /// A task that seeds holds no slot, and its program is there again when the app is back or was started again.
    func testWhatSeedsGoesOnSeeding() async throws {
        let (plugin, first) = try engine("indium.engine.onStart(async (start) => { indium.log('run ' + start.saved); indium.save((start.saved || 0) + 1); indium.state('seeding'); });")
        coordinator.maxConcurrent = 1
        let seeds = task(plugin)
        coordinator.add(seeds)
        func runs() -> [String] { logs.entries.map(\.1).filter { $0.hasPrefix("run") } }
        await wait("it seeds") { self.store.task(seeds.id)?.state == .seeding }
        coordinator.appWillEnterForeground()
        coordinator.appDidEnterBackground()
        XCTAssertEqual(store.task(seeds.id)?.state, .seeding)
        XCTAssertEqual(runs(), ["run null"], "it was at it all the time")
        coordinator.appWillEnterForeground()
        await wait("it runs again") { runs().count == 2 }
        XCTAssertEqual(store.task(seeds.id)?.state, .seeding, "and never said anything else")
        await wait("it has saved") { self.store.task(seeds.id)?.engineState == .number(2) }

        store.saveNow()
        let again = TaskStore(fileURL: layout.tasksFile), launched = TaskCoordinator(store: again, layout: layout, maxConcurrent: 1)
        let other = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: again) { self.context(plugin) }
        other.coordinator = launched
        launched.register(other, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        await wait("after a launch, too") { runs().count == 3 }
        XCTAssertEqual(again.task(seeds.id)?.state, .seeding)
        XCTAssertEqual(launched.runningCount, 0)
        withExtendedLifetime(first) {}
    }

    func testWhatAPageFindsGoesToASubtask() async throws {
        StubTransport.stub("https://a.test/file.bin", .init(body: Data("hello".utf8)))
        let recorder = Recorder()
        coordinator.register(recorder)
        let (plugin, _) = try engine("""
        const kept = [];
        indium.engine.onPage(async (e) => {
          if (e.type === 'closed' || e.type === 'navigation') return;
          if (e.name === 'no') return;
          const child = await indium.create({ files: [{ ref: e.ref, path: 'sub' }] });
          let again = 'worked';
          try { await indium.create({ files: [{ ref: e.ref }] }); } catch (x) { again = 'refused'; }
          kept.push(child.engine + ' ' + again);
          indium.progress({ phase: kept.join() });
        });
        indium.engine.onChild((e) => { if (e.type === 'finished') indium.log('finished ' + e.child.files[0].path + ' ' + (e.child.files[0].received === e.child.files[0].size)); });
        indium.engine.onStart(async () => { await indium.web.open({ url: 'https://a.test/', record: 'mse' }); indium.progress({ phase: 'open' }); });
        """)
        let task = task(plugin)
        coordinator.add(task)
        await wait("open") { self.phase(task) == "open" }
        XCTAssertEqual(pages[0].records, true)
        let url = URL(string: "https://a.test/file.bin")!
        pages[0].onEvent?(.found(kind: "download", PluginRequestRef(request: TaskRequest(url: url), name: "file.bin", size: 5), details: ["name": "file.bin"]))
        await wait("a plain address") { self.phase(task) == "builtin/http refused" }
        await wait("its file is the task's") { self.logs.entries.contains { $0.1 == "finished sub/file.bin true" } }

        // A thing only the app has.
        let mine = FakeHandle(kind: .mediaSource, engine: .webMSE)
        pages[0].onEvent?(.found(kind: "mediaSource", PluginRequestRef(request: TaskRequest(url: url), name: "v.mp4", engine: EngineRef.webMSE.id, handle: mine, reissue: false), details: [:]))
        await wait("moved") { recorder.handles.count == 1 }
        XCTAssertTrue(recorder.handles[0] === mine)
        XCTAssertFalse(mine.isReleased)
        // One nobody wants goes back.
        let other = FakeHandle(kind: .pageDownload, engine: .webObject)
        pages[0].onEvent?(.found(kind: "download", PluginRequestRef(request: TaskRequest(url: url), handle: other, reissue: false), details: ["name": "no"]))
        await wait("released") { other.isReleased }
    }

    func testAPageNeedsItsPermission() async throws {
        let plugin = try install("q", #""engine": { "env": "js", "entry": "e.js" }"#, ["e.js": """
        indium.engine.onStart(async () => {
          const said = [];
          for (const f of [() => indium.web.open(), () => indium.prompt.web({ url: 'https://a.test/' }, () => 1), () => indium.prompt.page({ entry: '../x.html' }),
                           () => indium.prompt.form({ fields: [] })]) {
            try { await f(); said.push('worked'); } catch (e) { said.push('refused'); }
          }
          indium.progress({ phase: said.join() });
        });
        """])
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.coordinator = coordinator
        engine.desk = desk
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let task = task(plugin)
        coordinator.add(task)
        await wait("refused") { self.phase(task) == "refused,refused,refused,refused" }
        XCTAssertNil(store.task(task.id)?.prompts)
    }

    // MARK: Questions

    private let ask = """
    indium.engine.onStart(async (start) => {
      const answer = await indium.prompt.form({ id: 'code', title: 'Archive password', message: 'This file has a password',
        fields: [{ name: 'password', title: 'Password', type: 'string', required: true }, { name: 'keep', title: 'Remember', type: 'boolean', value: true }] });
      indium.progress({ phase: JSON.stringify(answer, answer && typeof answer === 'object' ? Object.keys(answer).sort() : undefined) });
    });
    """

    func testATaskAsksAndTheTimeDoesNotCount() async throws {
        let (plugin, _) = try engine(ask, timeout: 1)
        let task = task(plugin)
        coordinator.add(task)
        await wait("asked") { self.user.shown.count == 1 }
        XCTAssertEqual(store.task(task.id)?.state, .needsUser)
        XCTAssertEqual(store.task(task.id)?.entries[0].error, "Archive password: This file has a password")
        XCTAssertEqual(store.task(task.id)?.prompts?.map(\.id), ["code"])
        XCTAssertEqual(coordinator.runningCount, 0, "it takes no slot meanwhile")
        try await Task.sleep(nanoseconds: 1_600_000_000)
        XCTAssertEqual(store.task(task.id)?.state, .needsUser, "longer than a handler may take")
        let question = user.shown[0]
        XCTAssertEqual(question.prompt.missing(in: [:]).map(\.name), ["password"])
        question.answer(question.prompt.answer(["password": .string("s")]))
        await wait("answered \(phase(task) ?? "")") { self.phase(task) != nil }
        XCTAssertEqual(phase(task), #"{"keep":true,"password":"s"}"#)
        XCTAssertEqual(store.task(task.id)?.state, .downloading)
        XCTAssertNil(store.task(task.id)?.prompts)
        XCTAssertEqual(user.hidden, 1)
        question.answer(nil)
        XCTAssertEqual(store.task(task.id)?.state, .downloading, "the first answer counts")
    }

    func testTheUserClosesAQuestion() async throws {
        let (plugin, _) = try engine(ask)
        let task = task(plugin)
        coordinator.add(task)
        await wait("asked") { self.user.shown.count == 1 }
        user.shown[0].answer(nil)
        await wait("null") { self.phase(task) == "null" }
    }

    /// "a program ended halfway can go on".
    func testAnAnswerAfterTheProgramEnded() async throws {
        let (plugin, _) = try engine(ask)
        let task = task(plugin)
        coordinator.add(task)
        await wait("asked") { self.user.shown.count == 1 }
        // The user looks the password up in another app.
        coordinator.appDidEnterBackground()
        XCTAssertEqual(store.task(task.id)?.state, .needsUser)
        XCTAssertEqual(user.hidden, 0, "still on screen")
        user.shown[0].answer(.object(["password": .string("late")]))
        XCTAssertNil(store.task(task.id)?.prompts)
        coordinator.appWillEnterForeground()
        await wait("it starts again and finds the answer \(store.task(task.id)!.state) \(user.shown.count)") { self.phase(task) == #"{"password":"late"}"# }
        XCTAssertEqual(user.shown.count, 1)
        // The next run asks the same: the answer is still known. Twice in one run: it was no good.
        coordinator.pause(task.id)
        store.setLiveProgress(task.id, nil)
        coordinator.resume(task.id)
        await wait("known") { self.phase(task) == #"{"password":"late"}"# }
        XCTAssertEqual(user.shown.count, 1)
    }

    func testAQuestionOnScreenGetsItsProgramBack() async throws {
        let (plugin, engine) = try engine(ask)
        let task = task(plugin)
        coordinator.add(task)
        await wait("asked") { self.user.shown.count == 1 }
        engine.enterBackground()
        engine.enterForeground()
        desk.enterForeground()
        await wait("asked again") { self.store.task(task.id)?.prompts?.count == 1 && self.store.task(task.id)?.state == .needsUser }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(user.shown.count, 1, "the same one")
        XCTAssertEqual(user.hidden, 0)
        user.shown[0].answer(.string("x"))
        await wait("answered") { self.phase(task) == #""x""# }
    }

    /// From before the app was ended: only the task's record is left.
    func testAQuestionFromBefore() async throws {
        let (plugin, _) = try engine(ask)
        var task = task(plugin)
        task.prompts = [TaskPrompt(id: "code", kind: .form, plugin: plugin.id, title: "Archive password", fields: [PluginField(name: "password", title: "Password", type: "string")])]
        for i in task.entries.indices { task.entries[i].state = .needsUser }
        let data = try JSONEncoder().encode(task)
        store.add(try JSONDecoder().decode(DownloadTask.self, from: data))
        desk.present(task.id)
        XCTAssertEqual(user.shown.map(\.prompt.title), ["Archive password"])
        XCTAssertEqual(store.task(task.id)?.state, .needsUser, "nothing starts before the answer")
        user.shown[0].answer(.object(["password": .string("s")]))
        await wait("answered") { self.phase(task) == #"{"password":"s"}"# }
    }

    func testNobodyLooksAtTheTask() async throws {
        desk.patience = 0
        let (plugin, _) = try engine(ask)
        let task = task(plugin)
        coordinator.add(task)
        await wait("told") { self.user.reminded.count == 1 }
        XCTAssertEqual(user.shown.count, 0)
        XCTAssertEqual(store.task(task.id)?.state, .needsUser)
        desk.present(task.id)
        XCTAssertEqual(user.shown.count, 1)
        coordinator.pause(task.id)
        XCTAssertEqual(store.task(task.id)?.state, .paused)
        XCTAssertNil(store.task(task.id)?.prompts)
        XCTAssertEqual(user.hidden, 1, "paused: it is off")
    }

    /// Going on with a failed task is turning to it: its question comes by itself.
    func testAFailedTaskAsksAgain() async throws {
        let (plugin, _) = try engine("""
        indium.engine.onStart(async () => {
          const answer = await indium.prompt.form({ title: 'Q', fields: [{ name: 'a', title: 'A', type: 'string' }] });
          indium.state(answer ? 'completed' : { failed: 'nothing' });
        });
        """)
        var task = task(plugin)
        task.createdAt = Date(timeIntervalSinceNow: -3600)
        coordinator.add(task)
        await wait("told") { self.user.reminded.count == 1 }
        desk.present(task.id)
        user.shown[0].answer(nil)
        await wait("failed") { self.store.task(task.id)?.state == .failed }
        coordinator.resume(task.id)
        await wait("asked again") { self.user.shown.count == 2 }
        XCTAssertEqual(user.reminded.count, 1)
    }

    func testTheProgramWatchesAWebsite() async throws {
        let (plugin, _) = try engine("""
        let done;
        indium.engine.onPage((e) => { if (e.type === 'message' && done) done(e.data); });
        indium.engine.onStart(async () => {
          const first = await indium.prompt.web({ url: 'https://a.test/check', title: 'Check' }, (page) => new Promise((r) => { done = r; }));
          let close = 'closed it';
          const second = await indium.prompt.web({ url: 'https://a.test/again', title: 'Again' }, async (page) => {
            try { await page.close(); } catch (e) { close = 'may not close it'; }
            indium.progress({ phase: close });
            return new Promise(() => {});
          });
          indium.progress({ phase: first + ' ' + second });
        });
        """)
        let task = task(plugin)
        coordinator.add(task)
        await wait("shown") { self.user.shown.count == 1 }
        XCTAssertTrue(orders[0].isShown)
        XCTAssertTrue(user.shown[0].page === pages[0])
        await wait("loads") { self.pages[0].url?.path == "/check" }
        pages[0].onEvent?(.message("passed", url: nil, mainFrame: true))
        await wait("the next") { self.user.shown.count == 2 && self.phase(task) != nil }
        XCTAssertTrue(pages[0].isEnded)
        XCTAssertEqual(phase(task), "may not close it")
        user.shown[1].answer(nil)
        await wait("the user closed it") { self.phase(task) == "passed null" }
        XCTAssertTrue(pages[1].isEnded)
        XCTAssertEqual(store.task(task.id)?.state, .downloading)
    }

    /// The user left the app with the website open: the program's next run gets it back, by asking again.
    func testAWebsiteOnScreenGetsItsProgramBack() async throws {
        let (plugin, engine) = try engine("""
        let done;
        indium.engine.onPage((e) => { if (e.type === 'message' && done) done(e.data); });
        indium.engine.onStart(async (start) => {
          const value = await indium.prompt.web({ url: 'https://a.test/check', title: 'Check' }, (page) => new Promise((r) => {
            done = r; indium.log('watching ' + start.pages.length + ' ' + page.id);
          }));
          indium.progress({ phase: 'got ' + value });
        });
        """)
        let task = task(plugin)
        coordinator.add(task)
        func watched() -> Int { logs.entries.filter { $0.1 == "watching 0 " + (pages.first?.id ?? "?") }.count }
        await wait("watched") { watched() == 1 }
        engine.enterBackground()
        engine.enterForeground()
        desk.enterForeground()
        await wait("watched again, and it is no page of the task's") { watched() == 2 }
        XCTAssertEqual([user.shown.count, user.hidden, pages.count], [1, 0, 1])
        pages[0].onEvent?(.message("passed", url: nil, mainFrame: true))
        await wait("answered") { self.phase(task) == "got passed" }
        XCTAssertTrue(pages[0].isEnded)
    }

    /// An engine that is working a link out asks, too: there is no task yet.
    func testAnEngineAsksBeforeThereIsATask() async throws {
        let plugin = try install("i", #""engine": { "env": "js", "entry": "o.js", "accepts": { "urls": ["*://a.test/*"] }, "permissions": { "web": { "navigate": ["a.test"] } } }"#, ["o.js": """
        indium.engine.onAdd(async (request) => {
          const page = await indium.web.open({ url: request.url });
          const answer = await indium.prompt.page({ entry: 'pick.html', params: { a: [1] } });
          return { files: [{ name: answer.name + page.title, request: 'https://a.test/f' }] };
        });
        """, "pick.html": "<p>"])
        let engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { self.context(plugin) }
        engine.desk = desk
        let offer = EngineOffer(TaskRequest(url: URL(string: "https://a.test/x")!))
        async let adding = engine.add(offer)
        await wait("asked") { self.user.shown.count == 1 }
        XCTAssertNil(user.shown[0].task)
        XCTAssertEqual(user.shown[0].prompt.params, .object(["a": .array([.number(1)])]))
        user.shown[0].answer(.object(["name": .string("n")]))
        let answer = try await adding
        XCTAssertEqual(answer?.files?.map(\.name), ["nT"])
        await wait("its page went with it") { self.pages[0].isEnded }

        // The user closes the new-task window instead.
        let work = Task { try await engine.add(offer) }
        await wait("asked again") { self.user.shown.count == 2 }
        work.cancel()
        await wait("the question goes") { self.user.hidden == 2 }
    }

    /// A Gopeed extension's window in onStart waits for the user like any question.
    func testAGopeedWindowWaitsForItsTurn() async throws {
        desk.patience = 0
        StubTransport.stub("https://a.test/file.bin", .init(body: Data("hello".utf8)))
        let dir = root.appendingPathComponent("gopeed")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"name":"w","author":"t","scripts":[{"event":"onStart","match":{"urls":["*://a.test/*"]},"entry":"i.js"}]}"#.utf8).write(to: dir.appendingPathComponent("manifest.json"))
        try Data("""
        gopeed.events.onStart(async (ctx) => {
          const page = await gopeed.runtime.webview.open({ title: 'Sign in' });
          await new Promise((r) => page.on('closed', r));
          await new Promise((r) => page.on('closed', r)); // told as well, although it is closed already
        });
        """.utf8).write(to: dir.appendingPathComponent("i.js"))
        let plugin = try install("w", #""engine": { "env": "js", "entry": "e.js" }"#, ["e.js": ""])
        let windows = FakeWindows()
        let host = GopeedExtensionHost(directory: dir, manifest: try GopeedManifest.load(from: dir), storage: MemoryKeyValueStore(), network: .allowAll,
                                       logger: logs.logger, hostVersion: "test", transport: StubTransport(), webViews: windows, plugin: plugin)
        let engine = GopeedEngine(store: store, blobs: nil) { [host] }
        engine.coordinator = coordinator
        engine.desk = desk
        coordinator.register(engine)
        let request = TaskRequest(url: URL(string: "https://a.test/file.bin")!)
        let task = DownloadTask(title: "file.bin", kind: .file, engine: .gopeed, entries: [TaskEntry(name: "file.bin", request: request)])
        coordinator.add(task)
        await wait("told") { self.user.reminded.count == 1 }
        XCTAssertEqual(store.task(task.id)?.entries[0].error, "Sign in")
        XCTAssertEqual(store.task(task.id)?.state, .needsUser)
        XCTAssertTrue(windows.pages.isEmpty)
        desk.present(task.id)
        await wait("opens") { windows.pages.count == 1 }
        XCTAssertEqual(store.task(task.id)?.state, .downloading)
        XCTAssertTrue(user.shown.isEmpty, "it shows its own")
        windows.pages[0].close(byUser: true)
        await wait("goes on") { self.store.task(task.id)?.state == .completed }
    }

    func testADaemonAsksForItselfAndForATask() async throws {
        let plugin = try install("d", #""runtime": { "env": "js", "entry": "d.js", "parameters": ["firewall"], "permissions": { "web": { "navigate": ["a.test"] } } }"#, ["d.js": """
        const field = [{ name: 'n', title: 'N', type: 'number', value: 3 }];
        indium.engine.onAdd(async () => ({ files: [{ name: 'f' + (await indium.prompt.form({ fields: field })).n }] }));
        indium.engine.onPage((e) => indium.task(e.task).progress({ phase: 'page ' + e.data }));
        indium.engine.onStart(async ({ task }) => {
          const answer = await indium.task(task).prompt.form({ title: 'T', fields: field });
          await indium.task(task).web.open({ url: 'https://a.test/' });
          indium.task(task).progress({ phase: 'n' + answer.n });
        });
        """], type: "daemon")
        let daemon = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: root.appendingPathComponent("data")) { self.context(plugin) }
        daemon.coordinator = coordinator
        daemon.desk = desk
        coordinator.register(daemon, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        async let added = daemon.add(EngineOffer(TaskRequest(url: URL(string: "https://a.test/x")!)))
        await wait("its own") { self.user.shown.count == 1 }
        XCTAssertNil(user.shown[0].task)
        user.shown[0].answer(user.shown[0].prompt.answer([:]))
        let files = try await added?.files?.map(\.name)
        XCTAssertEqual(files, ["f3"])
        let task = task(plugin)
        coordinator.add(task)
        await wait("the task's") { self.user.shown.count == 2 }
        XCTAssertEqual(user.shown[1].task, task.id)
        user.shown[1].answer(.object(["n": .number(5)]))
        await wait("goes on") { self.phase(task) == "n5" }
        pages[0].onEvent?(.message("m", url: nil, mainFrame: true))
        await wait("its page") { self.phase(task) == "page m" }
        coordinator.pause(task.id)
        await wait("ends with the task's run") { self.pages[0].isEnded }
    }
}

@MainActor
final class FakeUser: ProgramPrompter {
    var shown: [ProgramQuestion] = [], reminded: [ProgramQuestion] = [], hidden = 0
    nonisolated init() {}
    func show(_ question: ProgramQuestion) { shown.append(question) }
    func hide(_ question: ProgramQuestion) { hidden += 1 }
    func remind(_ question: ProgramQuestion) { reminded.append(question) }
}

@MainActor
final class FakePage: ProgramPage {
    let id = UUID().uuidString
    var url: URL?
    let title = "T", isLoading = false, isGiven: Bool
    var isMoved = false
    var onEvent: ((ProgramPageEvent) -> Void)?
    var actions: [ProgramPageAction] = [], scripts: [String] = [], records: Bool?, isEnded = false

    init(given: Bool = false) { isGiven = given }
    func navigate(_ url: URL, timeout: TimeInterval, until: PluginWebPageWaitUntil) async throws { self.url = url }
    func perform(_ action: ProgramPageAction) { actions.append(action) }
    func evaluate(_ body: String, arg: JSHostValue) async throws -> JSHostValue { ["body": .bool(body.contains("return await")), "arg": arg] }
    func addScript(_ source: String, atEnd: Bool) throws { scripts.append(source + (atEnd ? "|end" : "")) }
    func record(_ on: Bool) throws { records = on }
    func end() {
        guard !isEnded else { return }
        isEnded = true
        onEvent?(.closed(by: "program"))
    }
}

@MainActor
class FakeHandle: TaskHandle {
    nonisolated let kind: TaskHandleKind, engine: EngineRef
    var isReleased = false, isTaken = false
    init(kind: TaskHandleKind, engine: EngineRef) {
        self.kind = kind
        self.engine = engine
    }
    func stringify() -> String { "a thing" }
    var request: TaskRequest { TaskRequest(url: URL(string: "https://a.test/page")!) }
    var gone: String? { nil }
    var canWait: Bool { kind == .webview }
    func release() { if !isTaken { isReleased = true } }
}

@MainActor
final class FakePageHandle: FakeHandle, WebPageHandle {
    private var page: FakePage?
    init(_ page: FakePage?, _ engine: EngineRef) {
        self.page = page
        super.init(kind: .webview, engine: engine)
    }
    func take(_ rules: [FirewallRules]) -> (any ProgramPage)? {
        isTaken = page != nil
        return page
    }
}

/// Stands in for `builtin/webmse`.
@MainActor
private final class Recorder: DownloadEngine {
    nonisolated let ref = EngineRef.webMSE
    var handles: [any TaskHandle] = []
    func start(_ message: EngineStart) { if let handle = message.handle as? FakeHandle { handle.isTaken = true; handles.append(handle) } }
    func start(_ taskID: UUID) {}
    func pause(_ taskID: UUID) {}
    func cancel(_ taskID: UUID, deleteFiles: Bool) {}
}

@MainActor
private final class FakeWindows: PluginWebPageProvider {
    var pages: [FakeWindow] = []
    nonisolated init() {}
    func openPage(profile: UUID, network: NetworkPolicy, options: PluginWebPageOptions) -> any PluginWebPageHandle {
        pages.append(FakeWindow())
        return pages.last!
    }
}

@MainActor
private final class FakeWindow: PluginWebPageHandle {
    let id = UUID().uuidString
    var currentURL: URL?
    private var closers: [@MainActor () -> Void] = [], waiter: CheckedContinuation<PluginWebPageEvent?, Never>?, isClosed = false, untold: PluginWebPageEvent?
    func addInitScript(_ script: String) throws {}
    func goto(_ url: URL, timeout: TimeInterval, waitUntil: PluginWebPageWaitUntil) async throws {}
    func execute(_ expression: String, argumentsJSON: String) async throws -> String { "null" }
    func cookies() async -> [HTTPCookie] { [] }
    func setCookie(_ cookie: HTTPCookie) async {}
    func deleteCookies(name: String, domain: String?, path: String?) async {}
    func clearCookies() async {}
    func startListening() {}
    func nextEvent() async -> PluginWebPageEvent? {
        guard isClosed else { return await withCheckedContinuation { waiter = $0 } }
        defer { untold = nil }
        return untold
    }
    func whenClosed(_ work: @escaping @MainActor () -> Void) { closers.append(work) }
    func close(byUser: Bool) {
        guard !isClosed else { return }
        isClosed = true
        let event = PluginWebPageEvent(name: "closed", data: ["reason": .string(byUser ? "user" : "api")])
        if let waiter { waiter.resume(returning: event) } else { untold = event }
        closers.forEach { $0() }
    }
}
