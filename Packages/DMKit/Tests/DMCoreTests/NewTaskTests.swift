@testable import DMCore
import DMTestSupport
import XCTest

/// Making a task asks its engine only (user decision 2026-12-24): what engines answer, what becomes of it, and how a task
/// of several files goes when nobody but the app gets them.
@MainActor
final class NewTaskTests: XCTestCase {
    /// An engine that says what the test wants it to say.
    private final class Answering: DownloadEngine {
        nonisolated let ref: EngineRef
        let store: TaskStore
        var answer: (EngineOffer) async throws -> EngineAnswer?
        var offers: [EngineOffer] = []
        var starts: [EngineStart] = []
        init(_ ref: EngineRef, _ store: TaskStore, _ answer: @escaping (EngineOffer) async throws -> EngineAnswer?) { (self.ref, self.store, self.answer) = (ref, store, answer) }
        func add(_ offer: EngineOffer) async throws -> EngineAnswer? {
            offers.append(offer)
            return try await answer(offer)
        }
        func start(_ message: EngineStart) {
            starts.append(message)
            store.update(message.taskID) { task in for i in task.entries.indices { task.entries[i].state = .downloading } }
        }
        func start(_ taskID: UUID) {}
        func pause(_ taskID: UUID) { store.update(taskID) { task in for i in task.entries.indices { task.entries[i].state = .paused } } }
        func cancel(_ taskID: UUID, deleteFiles: Bool) { store.remove(taskID) }
    }

    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var server: TestHTTPServer!
    /// The most requests that were under way at once.
    private let load = Load()

    private final class Load: @unchecked Sendable {
        private let lock = NSLock()
        private var now = 0, most = 0
        private var refused = true
        var peak: Int { lock.withLock { most } }
        var refuses: Bool { get { lock.withLock { refused } } set { lock.withLock { refused = newValue } } }
        func run(_ work: () -> Void) {
            lock.withLock { now += 1; most = max(most, now) }
            work()
            lock.withLock { now -= 1 }
        }
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("new-task-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout, declarations: EngineDeclaration.withMadeUp)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared, maxConnectionsPerHost: 50))
        server = try TestHTTPServer { [load] request in
            if request.path.hasPrefix("/missing") { return .init(status: 404) }
            if request.path.hasPrefix("/member"), load.refuses { return .init(status: 403) }
            if request.path.hasPrefix("/slow") { load.run { Thread.sleep(forTimeInterval: 0.3) } }
            return .init(body: Data("got:\(request.path)".utf8))
        }
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func wait(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), what)
    }

    private func request(_ path: String) -> TaskRequest { TaskRequest(url: URL(string: server.baseURL + path)!) }
    private func file(_ path: String, _ name: String, in folder: String = "") -> ResolvedFile { ResolvedFile(name: name, path: folder, request: request(path)) }
    private func text(_ path: String) -> String? { try? String(contentsOf: layout.downloadsRoot.appendingPathComponent(path), encoding: .utf8) }

    /// A plug-in's engine for one site, of the given parameters.
    @discardableResult
    private func plug(_ id: String, _ parameters: [PluginParameter]? = nil, host: String = "127.0.0.1", _ answer: @escaping (EngineOffer) async throws -> EngineAnswer?) throws -> Answering {
        let area: [String: JSONValue] = [
            "entry": .string("engine.js"), "accepts": .object(["urls": .array([.string("*://\(host)/*")])]),
            "parameters": parameters.map { try! JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0)) } ?? .null,
        ].filter { $0.value != .null }
        let manifest: JSONValue = .object(["id": .string(id), "name": .string("The \(id)"), "version": .string("1.0.0"), "engine": .object(area)])
        let plugin = InstalledPlugin(id: "local/" + id, namespace: "local", manifest: try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(manifest)), directory: root, builtin: false)
        let declaration = try XCTUnwrap(EngineDeclaration.plugin(plugin))
        let engine = Answering(declaration.ref, store, answer)
        coordinator.register(engine, declaration: declaration)
        return engine
    }

    // MARK: Asking

    func testEnginesAreAskedInTurnUntilOneTakesIt() async throws {
        let parameters = try JSONDecoder().decode([PluginParameter].self, from: Data(#"["url", "proxy"]"#.utf8))
        let no = try plug("no", parameters) { _ in nil }
        let album = try plug("album", parameters) { offer in
            EngineAnswer(name: "Album/1", files: [ResolvedFile(name: "1.jpg", size: 3, request: offer.request), ResolvedFile(name: "2.jpg", path: "sub", request: offer.request)])
        }
        var asked: [String] = []
        var offer = EngineOffer(request("/x"), options: ["size": .string("big")])
        offer.request.connection.proxy = "http://p.test:1"
        let plan = try await coordinator.workOut(offer) { asked.append($0.id) }
        XCTAssertEqual(asked.filter { $0.hasPrefix("local/") }, plan.engine == album.ref && no.offers.isEmpty ? ["local/album"] : ["local/no", "local/album"])
        XCTAssertEqual(plan.engine, album.ref)
        XCTAssertEqual(album.offers.first?.options, ["size": .string("big")])
        XCTAssertEqual(plan.answer.files?.map(\.request.connection.proxy), ["http://p.test:1", "http://p.test:1"], "what the user wrote for the link is for its files too")
        XCTAssertTrue(plan.isFolder)
        let task = try NewTask([(plan, [1])], source: TaskSource()).task
        XCTAssertEqual([task.folderName, task.title, task.kind.rawValue], ["Album_1", "Album_1", "folder"], "the name is one path component")
        XCTAssertEqual(task.entries.map(\.innerPath), ["sub/2.jpg"])
        XCTAssertThrowsError(try NewTask([(plan, [])], source: TaskSource()))
        XCTAssertTrue(store.tasks.isEmpty)

        // A page or a plug-in asks: no plug-in hears of it. One that is named is the only one asked.
        offer.request.connection = ConnectionOptions()
        let own = try await coordinator.workOut(offer, with: OpenOffer(builtInOnly: true))
        XCTAssertEqual(own.engine, .http)
        XCTAssertNil(own.answer.files)
        XCTAssertFalse(own.isFolder)
        do { _ = try await coordinator.workOut(offer, with: OpenOffer(engine: no.ref.id)); XCTFail("it said no") } catch { XCTAssertTrue(error.localizedDescription.contains("The no"), error.localizedDescription) }
    }

    /// What an engine has to say to the user is said; another failure is no reason to save the page instead.
    func testAFailureIsSaid() async throws {
        let engine = try plug("site") { _ in throw UserFacingError("Private album") }
        func said() async -> String { do { _ = try await coordinator.workOut(EngineOffer(request("/x"))); return "" } catch { return error.localizedDescription } }
        var text = await said()
        XCTAssertEqual(text, "Private album")
        engine.answer = { _ in throw EngineAddError("Somebody", URLError(.timedOut)) }
        text = await said()
        XCTAssertTrue(text.contains("Somebody"), text)
        // No files is no answer.
        engine.answer = { _ in EngineAnswer(files: []) }
        let plan = try await coordinator.workOut(EngineOffer(request("/x")))
        XCTAssertEqual(plan.engine, .http)
    }

    func testAnswersReadTheSameFromEveryEnvironment() throws {
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(#"{ "id": "p", "name": "P", "version": "1.0.0", "engine": { "entry": "e.js" } }"#.utf8))
        let plugin = InstalledPlugin(id: "local/p", namespace: "local", manifest: manifest, directory: root, builtin: false)
        func read(_ text: String) throws -> EngineAnswer? {
            try EngineAnswer(json: JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)), to: EngineOffer(TaskRequest(url: URL(string: "https://a.test/dir/page")!, headers: ["X": "1"])), plugin: plugin)
        }
        XCTAssertNil(try read(#""no""#))
        XCTAssertNil(try read(#""asIs""#)?.files)
        XCTAssertNotNil(try read(#""asIs""#))
        let list = try XCTUnwrap(try read(#"{ "files": { "name": "Album", "files": [{ "name": "a", "url": "a.bin" }, "https://b.test/b", { "name": "c", "request": { "url": "/c", "labels": { "n": "1" } }, "size": 3 }] } }"#))
        XCTAssertEqual(list.name, "Album")
        XCTAssertEqual(list.files?.map(\.request.url.absoluteString), ["https://a.test/dir/a.bin", "https://b.test/b", "https://a.test/c"])
        XCTAssertEqual(list.files?.last?.request.labels, ["n": "1"])
        XCTAssertThrowsError(try read(#"{ "needsLogin": { "account": "x", "message": "m" } }"#)) { XCTAssertEqual(($0 as? PluginNeedsUser)?.kind, .login("x")) }
        XCTAssertThrowsError(try read(#"{ "needsSettings": null }"#)) { XCTAssertEqual(($0 as? PluginNeedsUser)?.kind, .settings) }
        for bad in ["null", "3", "{}", #"{ "files": [] }"#, #"{ "files": { "files": [{ "url": 3 }] } }"#] { XCTAssertThrowsError(try read(bad), bad) }
    }

    // MARK: One task of several lines

    func testAPileOfAddressesIsOneTask() async throws {
        coordinator.maxConcurrent = 1
        let lines = ["/a.txt", "/sub/a.txt", "/c.txt"].map { (plan: EnginePlan(.http, EngineOffer(request($0))), keep: Set<Int>?.none) }
        let new = try NewTask(lines, folder: "Pile", source: TaskSource())
        try coordinator.add(new)
        let later = DownloadTask(title: "l", kind: .file, engine: .http, entries: [TaskEntry(name: "l", request: request("/l"))])
        coordinator.add(later)
        XCTAssertEqual(store.tasks.count, 2)
        XCTAssertEqual(coordinator.runningCount, 1)
        XCTAssertEqual(store.task(later.id)?.isWaitingInQueue, true, "the pile is one")
        await wait("all done") { self.store.tasks.allSatisfy { $0.state == .completed } }
        XCTAssertEqual(store.task(new.task.id)?.entries.map(\.savedPath), ["Pile/a.txt", "Pile/a (2).txt", "Pile/c.txt"])
        XCTAssertEqual(text("Pile/a (2).txt"), "got:/sub/a.txt")
    }

    func testOnlySomeEnginesTakeSeveral() throws {
        let one = try plug("one") { _ in EngineAnswer() }, several = try plug("several", [try JSONDecoder().decode(PluginParameter.self, from: Data(#""url[]""#.utf8))]) { _ in EngineAnswer() }
        let selector = coordinator.selector
        for (ref, takes) in [(EngineRef.http, true), (.libcurl, true), (.flock, true), (.swarm, false), (.hls, false), (.gopeed, false), (one.ref, false), (several.ref, true)] {
            XCTAssertEqual(selector.declaration(for: ref.id)?.takesSeveral, takes, ref.id)
        }
        let both = [request("/1"), request("/2")]
        XCTAssertThrowsError(try coordinator.select(.named(one.ref.id), for: both))
        XCTAssertEqual(try coordinator.select(.named(several.ref.id), for: both), .chosen(several.ref))
    }

    // MARK: The list comes later

    func testTheUserChoosesWhenTheListIsThere() async throws {
        var goOn: CheckedContinuation<Void, Never>?
        let engine = try plug("slow") { offer in
            await withCheckedContinuation { goOn = $0 }
            return EngineAnswer(name: "Found", files: (0..<3).map { ResolvedFile(name: "\($0).txt", request: offer.request) })
        }
        var asked: [[OfferedFile]] = []
        coordinator.chooseFiles = { _, plugin, files in
            XCTAssertEqual(plugin, engine.ref.id)
            asked.append(files)
            return asked.count == 1 ? nil : [0, 2]
        }
        let offer = EngineOffer(request("/x"), options: ["o": .number(1)])
        let new = try NewTask(unlisted: offer, engine: engine.ref, OpenOffer(), source: TaskSource()), id = new.task.id
        try coordinator.add(new)
        await wait("asked") { goOn != nil }
        XCTAssertEqual(store.task(id)?.state, .downloading)
        XCTAssertNotNil(store.liveProgress[id]?.phase)
        goOn?.resume()
        await wait("the list was closed") { self.store.task(id)?.state == .paused }
        XCTAssertNotNil(store.task(id)?.openOffer)
        XCTAssertTrue(engine.starts.isEmpty)

        goOn = nil
        coordinator.resume(id)
        await wait("asked again") { goOn != nil }
        goOn?.resume()
        await wait("it begins") { !engine.starts.isEmpty }
        let task = try XCTUnwrap(store.task(id))
        XCTAssertEqual(task.entries.map(\.name), ["0.txt", "2.txt"])
        XCTAssertEqual([task.folderName, task.title], ["Found", "Found"])
        XCTAssertNil(task.openOffer)
        XCTAssertNil(task.choose)
        XCTAssertEqual(engine.starts[0].descriptor.options, ["o": .number(1)])
        XCTAssertEqual(engine.offers.count, 2)

        // Paused while it is asked: the question is taken back, and what it says is not heard.
        goOn = nil
        let other = try NewTask(unlisted: offer, engine: engine.ref, OpenOffer(choose: false), source: TaskSource())
        try coordinator.add(other)
        await wait("asked") { goOn != nil }
        coordinator.pause(other.task.id)
        goOn?.resume()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.task(other.task.id)?.state, .paused)
        goOn = nil
        coordinator.resume(other.task.id)
        await wait("asked") { goOn != nil }
        goOn?.resume()
        await wait("all files, unasked") { self.store.task(other.task.id)?.entries.count == 3 }
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(store.task(other.task.id)?.folderName, "Found (1)")
    }

    /// It takes the offer as it is: whether to ask is its own matter then.
    func testAnEngineWithoutAListIsToldThatTheUserWantsToChoose() async throws {
        let engine = try plug("any") { _ in EngineAnswer() }
        for choose in [true, false] {
            try coordinator.add(NewTask(unlisted: EngineOffer(request("/x")), engine: engine.ref, OpenOffer(choose: choose), source: TaskSource()))
        }
        await wait("both begin") { engine.starts.count == 2 }
        XCTAssertEqual(engine.starts.map(\.choose).filter { $0 }.count, 1)
        let failing = try plug("failing", host: "localhost") { _ in throw UserFacingError("Gone") }
        let new = try NewTask(unlisted: EngineOffer(request("/x")), engine: failing.ref, OpenOffer(engine: failing.ref.id), source: TaskSource())
        try coordinator.add(new)
        await wait("it fails") { self.store.task(new.task.id)?.state == .failed }
    }

    // MARK: Files

    func testAPickedFileGoesWithItsTask() async throws {
        let folder = root.appendingPathComponent("in"), copy = folder.appendingPathComponent("list.nzb")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("0123456789".utf8).write(to: copy)
        let parameters = try JSONDecoder().decode([PluginParameter].self, from: Data(#"["url", { "file": ["nzb"] }]"#.utf8))
        let engine = try plug("news", parameters) { offer in
            guard let file = offer.file else { return nil }
            XCTAssertEqual(try file.read(2, 3), Data("234".utf8))
            XCTAssertEqual(try file.read(8, 100), Data("89".utf8))
            XCTAssertEqual(try file.read(50, 1), Data())
            return EngineAnswer(files: [ResolvedFile(name: "a", request: offer.request), ResolvedFile(name: "b", request: offer.request)])
        }
        XCTAssertEqual(coordinator.engines(for: .picked("list.nzb"), file: "list.nzb").map(\.ref), [engine.ref])
        XCTAssertTrue(coordinator.engines(for: .picked("list.zip"), file: "list.zip").isEmpty)
        let picked = try PickedFile(copy, engine: engine.ref)
        let plan = try await coordinator.workOut(EngineOffer(picked))
        let new = try NewTask([(plan, nil)], source: TaskSource()), id = new.task.id
        XCTAssertEqual(new.task.title, "list")
        XCTAssertNil(new.task.folderName, "the engine may still name it")
        try coordinator.add(new)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "it moved")
        let given = try XCTUnwrap(engine.starts.first?.file)
        XCTAssertEqual(try given.read(0, 3), Data("012".utf8))
        plan.release()
        XCTAssertEqual(given.gone, nil, "the task has it")
        // After a restart of the app, and until the task is done.
        let next = TaskCoordinator(store: store, layout: layout)
        XCTAssertEqual(next.startMessage(for: try XCTUnwrap(store.task(id))).file?.name, "list.nzb")
        store.update(id) { task in for i in task.entries.indices { task.entries[i].state = .completed } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.pickedDir.appendingPathComponent(id.uuidString).path))

        // Nobody makes a task of it.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: copy)
        let unwanted = try PickedFile(copy, engine: engine.ref)
        EnginePlan(engine.ref, EngineOffer(unwanted)).release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNotNil(unwanted.gone)
    }

    // MARK: Without a program

    private func album(_ files: [ResolvedFile], plugin: String? = nil) throws -> UUID {
        var answer = EngineAnswer(name: "Album", files: files)
        answer.bySubtasks = true
        let new = try NewTask([(EnginePlan(.http, EngineOffer(request("/album")), answer), nil)], source: TaskSource(pluginID: plugin))
        try coordinator.add(new)
        return new.task.id
    }

    func testTheAppGetsTheFilesSoManyAtOnce() async throws {
        coordinator.filesPerTask = 3
        let id = try album((0..<8).map { file("/slow/\($0)", "\($0).txt", in: $0 == 7 ? "last" : "") })
        XCTAssertEqual(coordinator.runningCount, 1)
        XCTAssertEqual(store.subtasks(of: id).filter { !$0.isWaitingInQueue }.count, 3)
        await wait("all done") { self.store.task(id)?.state == .completed }
        XCTAssertEqual(load.peak, 3)
        let task = try XCTUnwrap(store.task(id))
        XCTAssertEqual(task.entries.map(\.savedPath), (0..<7).map { "Album/\($0).txt" } + ["Album/last/7.txt"])
        XCTAssertEqual(text("Album/last/7.txt"), "got:/slow/7")
        XCTAssertNotNil(task.completedAt)
        XCTAssertTrue(store.subtasks.isEmpty)
    }

    func testTheLimitIsTheUsersToChange() async throws {
        coordinator.filesPerTask = 1
        let id = try album((0..<6).map { file("/slow/\($0)", "\($0)") })
        func running() -> [String] { store.subtasks(of: id).filter { !$0.isWaitingInQueue }.map(\.title) }
        XCTAssertEqual(running(), ["0"])
        // What plays does not wait for the others.
        let last = try XCTUnwrap(store.task(id)?.entries.last?.id)
        coordinator.want([(id, last)])
        XCTAssertEqual(running(), ["0", "5"])
        coordinator.filesPerTask = 0
        XCTAssertEqual(running().count, 6)
        await wait("all done") { self.store.task(id)?.state == .completed }
    }

    func testSomeFilesFailAndOnlyThoseStartAgain() async throws {
        let id = try album([file("/missing/1", "1"), file("/a", "2"), file("/missing/3", "3")])
        await wait("it is through") { self.store.task(id)?.state == .failed }
        let task = try XCTUnwrap(store.task(id))
        XCTAssertEqual(task.entries.map(\.state), [.failed, .completed, .failed])
        XCTAssertEqual(task.trouble, "2 of 3 files couldn't be downloaded")
        XCTAssertEqual(task.entries[0].error, "HTTP 404")
        XCTAssertEqual(text("Album/2"), "got:/a")
        let asked = server.requests.count
        coordinator.resume(id)
        await wait("again") { self.store.task(id)?.state == .failed && self.server.requests.count == asked + 2 }
        XCTAssertEqual(server.requests.filter { $0.path == "/a" }.count, 1)
    }

    func testPausedDeletedAndRestored() async throws {
        coordinator.filesPerTask = 1
        let id = try album([file("/slow/1", "1"), file("/slow/2", "2")])
        coordinator.pause(id)
        await wait("paused") { self.store.task(id)?.state == .paused && self.store.subtasks(of: id).allSatisfy { $0.state == .paused } }
        store.saveNow()
        let reread = TaskStore(fileURL: layout.tasksFile), next = TaskCoordinator(store: reread, layout: layout)
        next.register(HTTPDownloadEngine(store: reread, layout: layout, transport: URLSessionTransport.shared))
        next.resume(id)
        await wait("the next launch goes on") { reread.task(id)?.state == .completed }
        XCTAssertEqual(text("Album/2"), "got:/slow/2")
        next.delete(id, deleteFiles: true)
        XCTAssertNil(text("Album/2"))
        XCTAssertTrue(reread.allTasks.isEmpty)
    }

    func testAnExpiredLoginStopsOnlyWhatNeedsIt() async throws {
        coordinator.cookieJar = { _ in nil }
        coordinator.filesPerTask = 2
        var member = (0..<3).map { file("/member/\($0)", "m\($0)") }
        for i in member.indices { member[i].request.cookies = TaskRequest.jar }
        let id = try album([member[0], file("/slow/1", "1"), member[1], member[2], file("/a", "2")], plugin: "local/site")
        await wait("it waits for the user") { self.store.task(id)?.state == .needsUser }
        XCTAssertEqual(store.task(id)?.entries.filter { $0.state == .completed }.map(\.name), ["1", "2"], "the others go on")
        XCTAssertNotNil(store.task(id)?.needsLogin)
        let asked = server.requests.filter { $0.path.hasPrefix("/member") }.count
        XCTAssertLessThanOrEqual(asked, 2, "what has not begun waits")
        load.refuses = false
        XCTAssertEqual(coordinator.resumeAfterLogin(pluginID: "local/site", account: nil), 1)
        await wait("signed in") { self.store.task(id)?.state == .completed }
        XCTAssertEqual(server.requests.filter { $0.path == "/slow/1" }.count, 1, "what was there stays")

        // Refused again right after signing in: that is an error.
        load.refuses = true
        let again = try album([member[0]], plugin: "local/site")
        await wait("it waits") { self.store.task(again)?.state == .needsUser }
        coordinator.resumeAfterLogin(pluginID: "local/site", account: nil)
        await wait("it fails") { self.store.task(again)?.state == .failed }
    }

    /// A program may fetch some of its files and leave the rest to subtasks; one that turns out to have none leaves all.
    func testAnEngineWithoutAProgramLeavesTheFilesToTheApp() async throws {
        let engine = try plug("list") { [self] _ in EngineAnswer(name: "L", files: [file("/a", "a"), file("/b", "b")]) }
        let plan = try await coordinator.workOut(EngineOffer(request("/x")))
        let new = try NewTask([(plan, nil)], source: TaskSource()), id = new.task.id
        try coordinator.add(new)
        XCTAssertEqual(engine.starts.count, 1)
        coordinator.fetchWithoutProgram(id)
        await wait("done") { self.store.task(id)?.state == .completed }
        XCTAssertEqual([text("L/a"), text("L/b")], ["got:/a", "got:/b"])
    }

    // MARK: Sums

    func testTotalsCombineTheTasks() {
        func task(_ received: Int64, _ size: Int64?, _ state: TaskState, _ engine: EngineRef = .http) -> DownloadTask {
            var entry = TaskEntry(name: "a", request: TaskRequest(url: URL(string: "https://a.test/a")!), expectedBytes: size)
            (entry.receivedBytes, entry.state) = (received, state)
            return DownloadTask(title: "a", kind: .file, engine: engine, entries: [entry])
        }
        let a = task(100, 100, .completed), b = task(50, 300, .downloading, .libcurl)
        let totals = TaskTotals([a, b])
        XCTAssertEqual(totals.state, .downloading)
        XCTAssertEqual(totals.receivedBytes, 150)
        XCTAssertEqual(totals.expectedBytes, 400)
        XCTAssertEqual(totals.fractionCompleted, 150.0 / 400.0)
        XCTAssertNil(TaskTotals([a, task(50, nil, .downloading)]).expectedBytes)
        XCTAssertEqual(TaskTotals([a, task(1, 2, .failed)]).state, .failed)
        XCTAssertEqual(TaskState.combined([.failed, .queued]), .queued, "not failed while something is left to do")
        XCTAssertEqual(TaskState.combined([.failed, .needsUser, .completed]), .needsUser)
    }

    func testTheSystemsBarMovesWithoutASize() {
        var task = DownloadTask(title: "live", kind: .file, engine: .webMSE, entries: [
            TaskEntry(name: "live", request: TaskRequest(url: URL(string: "https://a.test/live")!), expectedBytes: 300)])
        task.entries[0].receivedBytes = 100
        XCTAssertEqual(TaskTotals.systemProgress([task]).completed, 100)
        XCTAssertEqual(TaskTotals.systemProgress([task]).total, 300)
        task.entries[0].expectedBytes = nil
        var last = 0.0
        for bytes: Int64 in [1_000_000, 50_000_000, 5_000_000_000, 90_000_000_000] {
            task.entries[0].receivedBytes = bytes
            let bar = TaskTotals.systemProgress([task]), part = Double(bar.completed) / Double(bar.total)
            XCTAssertEqual(bar.completed, bytes)
            XCTAssertGreaterThan(part, last)
            XCTAssertLessThan(part, 1)
            last = part
        }
        XCTAssertGreaterThan(TaskTotals.systemProgress([]).total, 0)
    }

    // MARK: The store, and folders

    func testAnUnreadableFileIsKeptAside() throws {
        let file = root.appendingPathComponent("tasks.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)
        let store = TaskStore(fileURL: file)
        XCTAssertTrue(store.tasks.isEmpty)
        store.saveNow()
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("tasks.unreadable-") }, "\(names)")
    }

    func testFolderNamesThatPointElsewhereAreRefused() {
        for name in ["", "..", "a/b"] { XCTAssertNil(layout.folder(named: name), name) }
        XCTAssertEqual(layout.folder(named: "Album")?.lastPathComponent, "Album")
    }

    func testTheSameLinkTwiceGetsTwoFolders() throws {
        func add() -> String? {
            let task = DownloadTask.made(of: [file("/a", "a")], named: "Album")
            coordinator.add(task)
            return store.task(task.id)?.folderName
        }
        XCTAssertEqual([add(), add()], ["Album", "Album (1)"])
        // A folder left on disk by something else counts as taken too.
        try FileManager.default.createDirectory(at: layout.downloadsRoot.appendingPathComponent("Album (2)"), withIntermediateDirectories: true)
        XCTAssertEqual(add(), "Album (3)")
    }

    func testFindsTheAddressesInAPastedText() {
        XCTAssertEqual(LinkText.lines(" https://a.test/1\n\nhttps://a.test/2  HTTP://b.test/3\tmagnet:?xt=urn:btih:ab&dn=A film ed2k://|file|a b.bin|1|00|/\r\nhttps://a.test/a b "),
                       ["https://a.test/1", "https://a.test/2", "HTTP://b.test/3", "magnet:?xt=urn:btih:ab&dn=A film", "ed2k://|file|a b.bin|1|00|/", "https://a.test/a b"])
    }

    /// The app knows links and files by what the engines that are there take, and nothing of those it might have.
    func testWhatNobodyTakesIsUnknownWhateverItIs() async throws {
        let web = URL(string: "https://a.test/x.swarm")!, flock = "flock://|a b.bin|7|/"
        func why(_ link: String) async -> String? {
            guard let url = LinkText.url(link) else { return "no address" }
            do { _ = try await coordinator.workOut(EngineOffer(TaskRequest(url: url))); return nil } catch { return error.localizedDescription }
        }
        for (link, beginning) in [("swarm:?a", "swarm:"), (flock, "flock://"), ("magnet:?xt=urn:btih:ab", "magnet:"), ("ed2k://|file|a b.bin|1|0123456789abcdef0123456789abcdef|/", "ed2k://"),
                                  ("idkurlscheme://thing", "idkurlscheme://"), ("IDK://|a b|/", "idk://")] {
            let said = await why(link)
            XCTAssertEqual(said?.lowercased(), "unknown url scheme: " + beginning, link)
            XCTAssertFalse(coordinator.takesLinks(like: try XCTUnwrap(LinkText.url(link))), link)
        }
        for name in ["a.swarm", "a.flocks", "a.torrent", "a.emulecollection", "a.idkfileext"] {
            XCTAssertEqual(coordinator.refusal(of: .picked(name), file: name)?.localizedDescription, "Unknown file type: .\((name as NSString).pathExtension)")
        }
        XCTAssertEqual(coordinator.refusal(of: .picked("README"), file: "README")?.localizedDescription, "Unknown file type: README")
        // A web address is a file like any other.
        XCTAssertNil(coordinator.refusal(of: TaskRequest(url: web)))
        XCTAssertFalse(coordinator.takesLinks(like: web))
        XCTAssertFalse(coordinator.isForOneAlone(TaskRequest(url: web)))

        // The same with somebody for them.
        coordinator.register(Answering(.swarm, store) { _ in EngineAnswer() })
        coordinator.register(Answering(.flock, store) { _ in EngineAnswer() })
        for link in ["swarm:?a", flock] {
            let said = await why(link)
            XCTAssertNil(said)
            XCTAssertTrue(coordinator.takesLinks(like: try XCTUnwrap(LinkText.url(link))), link)
        }
        XCTAssertNil(coordinator.refusal(of: .picked("a.swarm"), file: "a.swarm"))
        XCTAssertEqual(coordinator.engines(for: TaskRequest(url: web)).first?.ref, .swarm)
        XCTAssertTrue(coordinator.isForOneAlone(TaskRequest(url: web)))
    }

    /// Who only has a part in others' tasks stays out of what an engine wants for itself, as long as that engine is there.
    func testWhatAnEngineWantsForItself() throws {
        coordinator.register(Answering(.gopeed, store) { _ in EngineAnswer() })
        var joins = EngineDeclaration.gopeed
        joins.joins = ["*://*/*"]
        coordinator.declare(joins)
        let files = ["x.zip", "x.swarm"].map { TaskRequest(url: URL(string: "https://a.test/" + $0)!) }
        XCTAssertEqual(files.map { coordinator.engines(for: $0).first?.ref }, [.gopeed, .gopeed])
        coordinator.register(Answering(.swarm, store) { _ in EngineAnswer() })
        XCTAssertEqual(files.map { coordinator.engines(for: $0).first?.ref }, [.gopeed, .swarm])
    }

    /// What a link says itself, where nobody else says anything.
    func testNamesAndSizesInLinks() throws {
        let flock = try XCTUnwrap(LinkText.url("flock://|a b.bin|7|/")), swarm = try XCTUnwrap(LinkText.url("swarm:?a&dn=A%20film"))
        XCTAssertEqual(LinkText.file(of: flock), .init(name: "a b.bin", size: 7))
        XCTAssertEqual([flock, swarm, URL(string: "idk:?dn=b")!].map(FileNames.name(from:)), ["a b.bin", "A film", nil])
        let plan = EnginePlan(.flock, EngineOffer(TaskRequest(url: flock)))
        XCTAssertEqual(plan.files.map(\.name), ["a b.bin"])
        XCTAssertEqual(plan.files.map(\.size), [7])
    }

    func testAnEngineThatCouldNotStartSaysWhy() async {
        coordinator.register(.swarm, failed: UserFacingError("no port"))
        for link in ["swarm:?a", "https://a.test/x.swarm"] {
            do { _ = try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: link)!))); XCTFail("it was taken") } catch { XCTAssertEqual(error.localizedDescription, "no port") }
        }
        XCTAssertEqual(coordinator.refusal(of: .picked("a.swarm"), file: "a.swarm")?.localizedDescription, "no port")
        XCTAssertNil(coordinator.refusal(of: TaskRequest(url: URL(string: "https://a.test/x.zip")!)))
        XCTAssertEqual(coordinator.refusal(of: .picked("a.idk"), file: "a.idk")?.localizedDescription, "Unknown file type: .idk")
    }

    func testLinksThatAreNoURLsAreCarriedWhole() throws {
        for link in ["ed2k://|file|a b.bin|1|0123456789abcdef0123456789abcdef|/", "idk://|a b|\u{4e2d}|/", "magnet:?xt=urn:btih:ab&dn=A%20film", "https://a.test/a%20b?c=%7Cd"] {
            let url = try XCTUnwrap(LinkText.url(link), link)
            XCTAssertEqual(LinkText.text(of: url), link)
            XCTAssertEqual(LinkText.plain(url), url)
        }
        // A page writes the bars in its own way.
        let bars = URL(string: "ed2k://%7Cfile%7Ca.bin%7C5%7C31D6CFE0D16AE931B73C59D7E0C089C0%7C/")
        if let bars { XCTAssertEqual(LinkText.text(of: LinkText.plain(bars)), "ed2k://|file|a.bin|5|31D6CFE0D16AE931B73C59D7E0C089C0|/") }
        for (text, scheme) in [("HTTPS://a", "https"), ("magnet:?x", "magnet"), ("a.test:80/x", nil), ("mailto:a", nil), ("no link", nil), ("a b://c", nil)] as [(String, String?)] {
            XCTAssertEqual(LinkText.scheme(of: text), scheme, text)
        }
    }

    func testNamesTheFolderOfSeveralAddresses() throws {
        func name(_ urls: String...) throws -> String {
            EnginePlan.folderName(of: try urls.map { try XCTUnwrap(LinkText.url($0)) }, on: Date(timeIntervalSince1970: 1_798_070_400))
        }
        XCTAssertEqual(try name("https://www.example.com/a", "https://example.com/b"), "example.com")
        XCTAssertEqual(try name("https://a.files.example.com/a", "https://b.files.example.com/b"), "files.example.com")
        XCTAssertEqual(try name("https://a.co.uk/a", "https://b.co.uk/b"), "2026-12-24")
        XCTAssertEqual(try name("https://one.test/a", "https://two.example/b"), "2026-12-24")
        XCTAssertEqual(try name("http://127.0.0.1:80/a", "http://127.0.0.1/b"), "127.0.0.1")
        XCTAssertEqual(try name("http://10.0.0.1/a", "http://10.1.0.1/b"), "2026-12-24")
        XCTAssertEqual(try name("ed2k://|file|a|1|0123456789abcdef0123456789abcdef|/", "ed2k://|file|b|1|0123456789abcdef0123456789abcdef|/"), "2026-12-24")
    }

}
