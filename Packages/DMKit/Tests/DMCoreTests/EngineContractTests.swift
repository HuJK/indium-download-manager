import XCTest
@testable import DMCore
import DMTestSupport

/// An engine that speaks the contract itself and records every message.
@MainActor
final class ContractEngine: DownloadEngine {
    nonisolated let ref: EngineRef
    var starts: [EngineStart] = []
    var stops: [(UUID, EngineStopReason)] = []
    var updates: [EngineUpdate] = []
    var events: [TransferEvent] = []
    weak var store: TaskStore?

    init(_ ref: EngineRef, store: TaskStore) {
        self.ref = ref
        self.store = store
    }

    func start(_ taskID: UUID) { XCTFail("the coordinator should send the start message") }
    func pause(_ taskID: UUID) { XCTFail("the coordinator should send stop(.pause)") }
    func cancel(_ taskID: UUID, deleteFiles: Bool) { XCTFail("the coordinator should send stop(.cancel)") }

    func start(_ message: EngineStart) {
        starts.append(message)
        store?.update(message.taskID) { task in
            for i in task.entries.indices { task.entries[i].state = .downloading }
        }
    }
    func update(_ taskID: UUID, _ message: EngineUpdate) { updates.append(message) }
    func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        stops.append((taskID, reason))
        switch reason {
        case .pause: store?.update(taskID) { t in for i in t.entries.indices { t.entries[i].state = .paused } }
        case .cancel: store?.remove(taskID)
        case .background: break
        }
    }
    func transferEvent(_ taskID: UUID, _ event: TransferEvent) { events.append(event) }
    var children: [SubtaskEvent] = []
    func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) { children.append(event) }
}

private func task(_ name: String, engine: EngineRef = .http) -> DownloadTask {
    let request = TaskRequest(url: URL(string: "https://a.test/\(name)")!)
    return DownloadTask(title: name, kind: .file, engine: engine, entries: [TaskEntry(name: name, request: request)],
                        descriptor: TaskDescriptor(engine: engine.id, name: name, requests: [.request(request)]))
}

/// Lets the coordinator's queue pump (scheduled on the main actor) run.
@MainActor
private func settle() async {
    for _ in 0..<5 { await Task.yield() }
}

@MainActor
final class TaskDescriptorTests: XCTestCase {
    func testANewTaskHasADescriptor() {
        let file = ResolvedFile(name: "a.mp4", request: TaskRequest(url: URL(string: "https://cdn.test/a.mp4")!,
                                                                    rawURL: URL(string: "https://site.test/watch/1")))
        let descriptor = try! XCTUnwrap(DownloadTask.made(of: [file]).descriptor)
        XCTAssertEqual(descriptor.engine, "builtin/http")
        XCTAssertEqual(descriptor.input, "https://site.test/watch/1")
        XCTAssertEqual(descriptor.name, "a.mp4")
        XCTAssertEqual(descriptor.plainRequests.map(\.url.absoluteString), ["https://cdn.test/a.mp4"])
    }

    func testOldTasksGetADescriptorFromTheirFiles() {
        var old = task("b.bin")
        old.descriptor = nil
        old.source = TaskSource(originURL: URL(string: "https://site.test/p"))
        let made = old.effectiveDescriptor
        XCTAssertEqual(made.engine, "builtin/http")
        XCTAssertEqual(made.input, "https://site.test/p")
        XCTAssertEqual(made.requests, [.request(old.entries[0].request)])
    }

    func testThePlanExampleDecodes() throws {
        let json = """
        {
          "engine": "self",
          "input": "https://example.com/watch/123",
          "name": "Episode 1.mp4",
          "requests": [ { "url": "https://cdn.example.com/1.m3u8", "headers": { "Referer": "https://example.com/" } },
                        { "ref": "r42" } ],
          "cookies": "jar",
          "options": { "quality": "1080" },
          "settings": { "subtitle": true },
          "payload": { "list": [1, "two", null], "nested": { "ok": false } }
        }
        """
        let d = try JSONDecoder().decode(TaskDescriptor.self, from: Data(json.utf8))
        XCTAssertEqual(d.engine, TaskDescriptor.selfEngine)
        XCTAssertEqual(d.cookies, .jar)
        XCTAssertEqual(d.requests.count, 2)
        XCTAssertEqual(d.plainRequests.first?.method, "GET", "a request may leave out everything but the URL")
        XCTAssertEqual(d.plainRequests.first?.headers["Referer"], "https://example.com/")
        XCTAssertEqual(d.requests.last, .ref("r42"))
        XCTAssertEqual(d.options["quality"], .string("1080"))
        XCTAssertEqual(d.settings["subtitle"], .bool(true))
        XCTAssertEqual(d.payload?["list"], .array([.number(1), .string("two"), .null]))
        XCTAssertEqual(d.payload?["nested"]?["ok"], .bool(false))
        let again = try JSONDecoder().decode(TaskDescriptor.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(again, d)
    }

    func testJSONValueFromFoundationKeepsBooleansApart() throws {
        let any = try JSONSerialization.jsonObject(with: Data(#"{"t":true,"one":1,"zero":0,"s":"x","a":[false]}"#.utf8))
        let value = try XCTUnwrap(JSONValue(any: any))
        XCTAssertEqual(value["t"], .bool(true))
        XCTAssertEqual(value["one"], .number(1))
        XCTAssertEqual(value["zero"], .number(0))
        XCTAssertEqual(value["a"], .array([.bool(false)]))
        XCTAssertEqual(JSONValue(any: value.any), value)
    }

    func testDescriptorsAndSavedStateSurviveTheTaskFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("desc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tasks.json")
        let store = TaskStore(fileURL: file)
        var t = task("c.bin")
        t.descriptor?.payload = .object(["k": .number(3)])
        t.engineState = .object(["offset": .number(42)])
        store.add(t)
        store.saveNow()
        let loaded = try XCTUnwrap(TaskStore(fileURL: file).task(t.id))
        XCTAssertEqual(loaded.descriptor, t.descriptor)
        XCTAssertEqual(loaded.engineState, t.engineState)
        XCTAssertNil(loaded.queuedAt)
    }
}

@MainActor
final class EngineContractTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var engine: ContractEngine!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("contract-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        engine = ContractEngine(.http, store: store)
        coordinator.register(engine)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testStartCarriesTheDescriptorSavedStateAndFolder() {
        var t = task("a.bin")
        t.engineState = .object(["step": .number(2)])
        coordinator.add(t)
        let start = try! XCTUnwrap(engine.starts.first)
        XCTAssertEqual(start.taskID, t.id)
        XCTAssertEqual(start.descriptor, t.descriptor)
        XCTAssertEqual(start.savedState, .object(["step": .number(2)]))
        XCTAssertEqual(start.folder.path, layout.stagingDir.appendingPathComponent("tasks/\(t.id.uuidString)").path,
                       "a file task works in a folder of its own")
    }

    func testAFolderTaskWorksInItsOwnFolder() {
        var t = task("x")
        (t.kind, t.folderName, t.directory) = (.folder, "Season 1", "G")
        coordinator.add(t)
        XCTAssertEqual(engine.starts.first?.folder.path, layout.downloadsRoot.appendingPathComponent("G/Season 1").path)
    }

    func testPauseResumeAndDeleteAreStopAndStartMessages() {
        let t = task("a.bin")
        coordinator.add(t)
        coordinator.pause(t.id)
        coordinator.resume(t.id)
        coordinator.update(t.id, .options(["quality": .string("720")]))
        coordinator.delete(t.id, deleteFiles: true)
        XCTAssertEqual(engine.starts.count, 2)
        XCTAssertEqual(engine.stops.map(\.1), [.pause, .cancel(deleteFiles: true)])
        XCTAssertEqual(engine.updates, [.options(["quality": .string("720")])])
        XCTAssertNil(store.task(t.id))
    }

    func testOptionsAreKeptForATaskWithoutADescriptor() {
        var t = task("a.bin")
        t.descriptor = nil
        coordinator.add(t)
        coordinator.update(t.id, .options(["sequential": .bool(true)]))
        coordinator.update(t.id, .options(["seeding": .string("off")]))
        XCTAssertEqual(store.task(t.id)?.descriptor?.options, ["sequential": .bool(true), "seeding": .string("off")])
        XCTAssertEqual(store.task(t.id)?.descriptor?.name, "a.bin")
        XCTAssertEqual(engine.updates.count, 2)
    }

    func testANewDescriptorIsKept() {
        let t = task("a.bin")
        coordinator.add(t)
        let newer = TaskDescriptor(engine: "builtin/http", name: "renewed", requests: [])
        coordinator.update(t.id, .descriptor(newer))
        XCTAssertEqual(store.task(t.id)?.descriptor, newer)
        XCTAssertEqual(engine.updates, [.descriptor(newer)])
    }

    func testReportsUpdateTheStoreAndCompletedFilesMoveIntoPlace() throws {
        let t = task("")
        coordinator.add(t)
        let folder = engine.starts[0].folder
        coordinator.engine(t.id, progress: EngineProgress(receivedBytes: 5, expectedBytes: 10, downloadRate: 100, phase: "Downloading"))
        XCTAssertEqual(store.task(t.id)?.receivedBytes, 5)
        XCTAssertEqual(store.liveProgress[t.id]?.phase, "Downloading")
        coordinator.engine(t.id, save: .string("resume-token"))
        XCTAssertEqual(store.task(t.id)?.engineState, .string("resume-token"))

        // The engine names its file and writes it into its folder, then says it is done.
        coordinator.engine(t.id, files: [EngineFileInfo(path: "movie.mp4", size: 4, receivedBytes: 4)])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("data".utf8).write(to: folder.appendingPathComponent("movie.mp4"))
        coordinator.engine(t.id, state: .completed)

        let done = try XCTUnwrap(store.task(t.id))
        XCTAssertEqual(done.state, .completed)
        XCTAssertEqual(done.entries.map(\.savedPath), ["movie.mp4"])
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("movie.mp4"), encoding: .utf8), "data")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "the working folder goes")
    }

    func testTheEntryNamedAfterTheLinkGivesWayToTheFilesTheEngineNames() {
        var t = task("bundle.tar.gz")
        t.kind = .unknown
        coordinator.add(t)
        coordinator.engine(t.id, files: [EngineFileInfo(path: "bundle/a.txt", size: 3), EngineFileInfo(path: "bundle/b.txt", size: 4)])
        XCTAssertEqual(store.task(t.id)?.entries.map { "\($0.path)/\($0.name)" }, ["bundle/a.txt", "bundle/b.txt"])
        XCTAssertEqual(store.task(t.id)?.entries.first?.id, t.entries.first?.id, "the same entry, renamed")
        // Once named, a later report adds to the list.
        coordinator.engine(t.id, files: [EngineFileInfo(path: "bundle/c.txt", size: 1)])
        XCTAssertEqual(store.task(t.id)?.entries.count, 3)
        // A report that names the link's file keeps it.
        var named = task("movie.mp4")
        named.kind = .unknown
        coordinator.add(named)
        coordinator.engine(named.id, files: [EngineFileInfo(path: "subs.srt", size: 1), EngineFileInfo(path: "movie.mp4", size: 4)])
        XCTAssertEqual(store.task(named.id)?.entries.map(\.name), ["movie.mp4", "subs.srt"])
    }

    // MARK: File, folder, unknown, and their names

    /// Writes files into the engine's folder and says so.
    private func make(_ paths: [String], for t: DownloadTask, hidden: [String] = []) throws {
        let folder = coordinator.folder(for: try XCTUnwrap(store.task(t.id)))
        for path in paths + hidden {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: file)
        }
        coordinator.engine(t.id, files: paths.map { EngineFileInfo(path: $0, size: Int64($0.utf8.count)) })
    }

    private var documents: [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: layout.downloadsRoot.path)) ?? [])
            .filter { layout.downloadsRoot.appendingPathComponent($0).hasDirectoryPath == false }
            .filter { var isFolder: ObjCBool = false; FileManager.default.fileExists(atPath: layout.downloadsRoot.appendingPathComponent($0).path, isDirectory: &isFolder); return !isFolder.boolValue }
            .sorted()
    }

    private func add(_ name: String, _ kind: TaskKind, chosen: String? = nil, title: String? = nil) -> DownloadTask {
        var t = task(name, engine: EngineRef(id: "local/maker", displayName: "Maker", backgroundCapable: false))
        t.kind = kind
        if kind == .folder { t.folderName = nil }
        t.place(name: chosen, title: title)
        coordinator.register(ContractEngine(t.engine, store: store))
        coordinator.add(t)
        return t
    }

    func testAFileTaskKeepsOneFile() throws {
        let t = add("a.mp4", .file)
        try make(["part/1.ts", "a.mp4"], for: t)
        XCTAssertEqual(store.task(t.id)?.entries.map(\.name), ["a.mp4"])
        coordinator.engine(t.id, state: .completed)
        XCTAssertEqual(documents, ["a.mp4"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.stagingDir.appendingPathComponent("tasks/\(t.id.uuidString)").path))
    }

    func testAnUnknownTaskWithOneFileBecomesAFileTask() throws {
        let t = add("watch", .unknown)
        try make(["out/clip.mp4"], for: t, hidden: ["cache/1.tmp"])
        coordinator.engine(t.id, state: .completed)
        let done = try XCTUnwrap(store.task(t.id))
        XCTAssertEqual(done.kind, .file)
        XCTAssertNil(done.folderName)
        XCTAssertEqual(documents, ["clip.mp4"], "no folder around it, and only what was reported")
        XCTAssertEqual(done.entries.map(\.savedPath), ["clip.mp4"])
    }

    func testAnUnknownTaskWithSeveralFilesBecomesAFolderTask() throws {
        let t = add("clip.mp4", .unknown)
        try make(["clip.mp4", "subs/zh.srt"], for: t, hidden: ["1.tmp"])
        coordinator.engine(t.id, files: [EngineFileInfo(path: "gone.txt", size: 1)])
        coordinator.engine(t.id, state: .completed)
        let done = try XCTUnwrap(store.task(t.id))
        XCTAssertEqual([done.kind.rawValue, done.folderName, done.title], ["folder", "clip", "clip"])
        XCTAssertEqual(documents, ["clip/clip.mp4", "clip/subs/zh.srt"])
        XCTAssertTrue(done.entries.allSatisfy { $0.state == .completed && $0.savedPath != nil })
        // The next of the same name gets a folder of its own.
        let again = add("clip.mp4", .unknown)
        try make(["1.txt", "2.txt"], for: again)
        coordinator.engine(again.id, state: .completed)
        XCTAssertEqual(store.task(again.id)?.folderName, "clip (1)")
    }

    /// The disk is full, or its folder cannot be made: the task is not done.
    func testWhatCannotGetToItsPlaceHasFailed() throws {
        let fm = FileManager.default, place = layout.downloadsRoot
        for (kind, files) in [(TaskKind.file, ["a.mp4"]), (.folder, ["1.txt", "2.txt"]), (.unknown, ["3.txt", "4.txt"])] {
            let t = add("a.mp4", kind)
            try make(files, for: t)
            try? fm.removeItem(at: place)
            try Data().write(to: place)
            coordinator.engine(t.id, state: .completed)
            var now = try XCTUnwrap(store.task(t.id))
            XCTAssertEqual(now.state, .failed, "\(kind)")
            XCTAssertTrue(now.entries.allSatisfy { $0.state == .failed && $0.savedPath == nil && $0.error?.isEmpty == false }, "\(now.entries)")

            // Another try, once there is a place.
            try fm.removeItem(at: place)
            let starts = engine.starts.count
            coordinator.resume(t.id)
            if kind == .folder {
                try make(files, for: t)
                coordinator.engine(t.id, state: .completed)
            } else {
                XCTAssertEqual(engine.starts.count, starts, "its files are here: the engine has nothing to do")
            }
            now = try XCTUnwrap(store.task(t.id))
            XCTAssertEqual(now.state, .completed, "\(kind)")
            XCTAssertTrue(now.entries.allSatisfy { $0.savedPath != nil && $0.error == nil }, "\(now.entries)")
            XCTAssertEqual(documents.count, files.count)
        }
    }

    func testTheUsersNameStaysWhateverTheEngineSays() throws {
        let one = add("watch", .unknown, chosen: "My film")
        _ = coordinator.engine(one.id, fileName: "engine.mp4")
        try make(["x9f3.mp4"], for: one)
        coordinator.engine(one.id, state: .completed)
        XCTAssertEqual(documents, ["My film.mp4"], "with the ending of the file")
        XCTAssertEqual(store.task(one.id)?.title, "My film")

        let several = add("watch", .unknown, chosen: "Trip.mp4", title: "Summer")
        try make(["1.mp4", "2.mp4"], for: several)
        coordinator.engine(several.id, state: .completed)
        XCTAssertEqual(documents, ["My film.mp4", "Trip/1.mp4", "Trip/2.mp4"])
        XCTAssertEqual(store.task(several.id)?.title, "Summer")
    }

    func testTheEngineNamesWhatTheUserDidNot() throws {
        let t = add("watch", .unknown)
        XCTAssertNil(coordinator.engine(t.id, fileName: "../Episode one.mp4"))
        XCTAssertEqual(store.task(t.id)?.title, "_Episode one.mp4")
        _ = coordinator.engine(t.id, fileName: "Episode one.mp4")
        try make(["x9f3.part"], for: t)
        coordinator.engine(t.id, state: .completed)
        XCTAssertEqual(documents, ["Episode one.mp4"])
        XCTAssertEqual(store.task(t.id)?.entries.map(\.name), ["Episode one.mp4"])
        // Later it is too late, and the title the user gave stays.
        _ = coordinator.engine(t.id, fileName: "Other.mp4")
        XCTAssertEqual(store.task(t.id)?.entries.map(\.savedPath), ["Episode one.mp4"])
        let titled = add("watch", .unknown, title: "My title")
        _ = coordinator.engine(titled.id, fileName: "b.mp4")
        XCTAssertEqual(store.task(titled.id)?.title, "My title")
        // A new name on the task's page, while its engine writes another file: that is still found.
        try make(["x.part"], for: titled)
        try coordinator.edit(titled.id, TaskPlacement(name: "Renamed"))
        coordinator.engine(titled.id, state: .completed)
        XCTAssertEqual(documents, ["Episode one.mp4", "Renamed.part"])
    }

    func testAFolderTaskIsNamedOnceAndMovesWithItsFiles() throws {
        try FileManager.default.createDirectory(at: layout.downloadsRoot.appendingPathComponent("Season 1"), withIntermediateDirectories: true)
        let t = add("feed", .folder)
        XCTAssertTrue(coordinator.folder(for: t).path.contains("Staging/tasks/"))
        try make(["1.mp4"], for: t)
        let place = coordinator.engine(t.id, fileName: "Season 1")
        XCTAssertEqual(place?.lastPathComponent, "Season 1 (1)", "the name was taken")
        try make(["2.mp4"], for: t)
        XCTAssertNil(coordinator.engine(t.id, fileName: "Season 2"), "once")
        XCTAssertEqual(documents, ["Season 1 (1)/1.mp4", "Season 1 (1)/2.mp4"])
        XCTAssertEqual(store.task(t.id)?.title, "Season 1 (1)")
        XCTAssertEqual(store.ownedFolders.owner(of: "Season 1 (1)"), "Season 1 (1)")
        // Never named: at the end, by its title.
        let unnamed = add("other", .folder)
        try make(["a.txt"], for: unnamed)
        coordinator.engine(unnamed.id, state: .completed)
        XCTAssertEqual(documents, ["Season 1 (1)/1.mp4", "Season 1 (1)/2.mp4", "other/a.txt"])
    }

    func testNamesWithoutTheirEnding() {
        for (name, stem) in [("a.mp4", "a"), ("a.tar.gz", "a"), ("Mr. Fox", "Mr. Fox"), ("Film 2.0", "Film 2.0"), (".hidden", ".hidden"), ("Episode 1.mkv", "Episode 1")] {
            XCTAssertEqual(FileNames.stem(name), stem)
        }
    }

    func testFilesReportsAddEntriesAndStatesMapToTaskStates() {
        var t = task("")
        t.kind = .unknown
        coordinator.add(t)
        coordinator.engine(t.id, files: [EngineFileInfo(path: "a/1.ts", size: 3), EngineFileInfo(path: "a/2.ts", size: 3)])
        XCTAssertEqual(store.task(t.id)?.entries.map { "\($0.path)/\($0.name)" }, ["a/1.ts", "a/2.ts"])
        coordinator.engine(t.id, state: .needsUser("Please sign in again"))
        XCTAssertEqual(store.task(t.id)?.state, .needsUser)
        XCTAssertEqual(store.task(t.id)?.entries.first?.error, "Please sign in again")
        coordinator.engine(t.id, state: .running)
        XCTAssertEqual(store.task(t.id)?.state, .downloading)
        coordinator.engine(t.id, state: .failed("It broke"))
        XCTAssertEqual(store.task(t.id)?.state, .failed)
        coordinator.engine(t.id, state: .seeding)
        XCTAssertEqual(store.task(t.id)?.state, .seeding)
    }

    func testAnExpiredLoginWaitsAndSigningInResumes() async {
        var t = task("member.bin", engine: EngineRef(id: "local/site", displayName: "Site", backgroundCapable: false))
        t.source = TaskSource(pluginID: "local/site")
        let other = task("other.bin")
        let site = ContractEngine(EngineRef(id: "local/site", displayName: "Site", backgroundCapable: false), store: store)
        coordinator.register(site)
        coordinator.add(t)
        coordinator.add(other)
        XCTAssertEqual(site.starts.count, 1)

        coordinator.engine(t.id, state: .needsLogin(account: "member", message: "The login has expired"))
        XCTAssertEqual(store.task(t.id)?.state, .needsUser)
        XCTAssertEqual(store.task(t.id)?.needsLogin, "member")
        XCTAssertEqual(store.task(t.id)?.entries.first?.error, "The login has expired")

        XCTAssertEqual(coordinator.resumeAfterLogin(pluginID: "local/site", account: "another"), 0, "a different account")
        XCTAssertEqual(coordinator.resumeAfterLogin(pluginID: "local/other", account: nil), 0, "another plugin")
        XCTAssertEqual(coordinator.resumeAfterLogin(pluginID: "local/site", account: "member"), 1)
        await settle()
        XCTAssertEqual(site.starts.count, 2, "started again")
        XCTAssertNil(store.task(t.id)?.needsLogin)
        XCTAssertEqual(coordinator.resumeAfterLogin(pluginID: "local/site", account: nil), 0, "nothing waits any more")
    }

    func testBuiltInEnginesTakeTheMessagesThroughTheDefaults() {
        let fake = FakeEngine(.webObject, store: store)
        coordinator.register(fake)
        let t = task("w", engine: .webObject)
        coordinator.add(t)
        coordinator.pause(t.id)
        coordinator.delete(t.id, deleteFiles: false)
        XCTAssertEqual(fake.calls, ["start", "pause", "cancel"])
    }
}

/// Stops with the app, and goes on with it: as the engines do that only run in the foreground.
@MainActor
private final class ComingAndGoingEngine: DownloadEngine, ForegroundOnlyEngine {
    nonisolated let ref: EngineRef
    let store: TaskStore
    var running: Set<UUID> = []
    init(_ ref: EngineRef, _ store: TaskStore) { (self.ref, self.store) = (ref, store) }

    private func set(_ id: UUID, _ state: TaskState) { store.update(id) { for i in $0.entries.indices { $0.entries[i].state = state } } }
    func start(_ taskID: UUID) {
        running.insert(taskID)
        set(taskID, .downloading)
    }
    func pause(_ taskID: UUID) {
        running.remove(taskID)
        set(taskID, .paused)
    }
    func cancel(_ taskID: UUID, deleteFiles: Bool) {
        running.remove(taskID)
        store.remove(taskID)
    }
    func enterBackground() {
        running.forEach { set($0, .needsForeground) }
        running = []
    }
    func enterForeground() {}
}

private final class PageHandle: TaskHandle {
    let kind = TaskHandleKind.response, engine = EngineRef.http, canWait: Bool
    var gone: String?
    init(canWait: Bool = false) { self.canWait = canWait }
    let request = TaskRequest(url: URL(string: "https://a.test/begun")!)
    func stringify() -> String { "a page's download" }
    func release() {}
}

@MainActor
final class TaskQueueTests: XCTestCase {
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var engine: ContractEngine!
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
        store = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        coordinator = TaskCoordinator(store: store, maxConcurrent: 2)
        engine = ContractEngine(.http, store: store)
        coordinator.register(engine)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func testTasksOverTheLimitWaitAndStartWhenASlotFrees() async {
        let a = task("a"), b = task("b"), c = task("c"), d = task("d")
        for t in [a, b, c, d] { coordinator.add(t) }
        XCTAssertEqual(engine.starts.map(\.taskID), [a.id, b.id])
        XCTAssertTrue(store.task(c.id)!.isWaitingInQueue)
        XCTAssertEqual(store.task(c.id)?.state, .queued)
        XCTAssertEqual(coordinator.runningCount, 2)

        coordinator.engine(a.id, state: .completed)
        await settle()
        XCTAssertEqual(engine.starts.map(\.taskID), [a.id, b.id, c.id], "the oldest waiting task goes first")
        XCTAssertFalse(store.task(c.id)!.isWaitingInQueue)

        coordinator.pause(b.id)
        await settle()
        XCTAssertEqual(engine.starts.map(\.taskID).last, d.id, "pausing frees a slot too")
    }

    func testPausingAWaitingTaskNeedsNoEngine() async {
        let a = task("a"), b = task("b"), c = task("c")
        for t in [a, b, c] { coordinator.add(t) }
        coordinator.pause(c.id)
        XCTAssertEqual(store.task(c.id)?.state, .paused)
        XCTAssertFalse(store.task(c.id)!.isWaitingInQueue)
        XCTAssertTrue(engine.stops.isEmpty)
        coordinator.engine(a.id, state: .completed)
        await settle()
        XCTAssertFalse(engine.starts.map(\.taskID).contains(c.id), "a paused task does not start by itself")
        coordinator.resume(c.id)
        XCTAssertEqual(engine.starts.map(\.taskID).last, c.id)
    }

    func testSeedingAndFailedTasksDoNotHoldASlot() async {
        let a = task("a"), b = task("b"), c = task("c")
        for t in [a, b, c] { coordinator.add(t) }
        coordinator.engine(a.id, state: .seeding)
        await settle()
        XCTAssertEqual(engine.starts.map(\.taskID), [a.id, b.id, c.id])
    }

    func testRaisingTheLimitStartsWaitingTasks() async {
        let tasks = (0..<4).map { task("t\($0)") }
        for t in tasks { coordinator.add(t) }
        coordinator.maxConcurrent = 0
        await settle()
        XCTAssertEqual(engine.starts.count, 4)
    }

    func testForegroundOnlyTasksKeepWaitingInTheBackground() async {
        let fg = FakeForegroundEngine(.swarm, store: store)
        coordinator.register(fg)
        let a = task("a"), b = task("b")
        for t in [a, b] { coordinator.add(t) }
        let torrent = task("t", engine: .swarm)
        let file = task("f")
        coordinator.add(torrent)
        coordinator.add(file)
        coordinator.appDidEnterBackground()
        coordinator.engine(a.id, state: .completed)
        await settle()
        XCTAssertEqual(engine.starts.map(\.taskID).last, file.id, "a background-capable task may start")
        XCTAssertTrue(store.task(torrent.id)!.isWaitingInQueue)
        XCTAssertFalse(fg.calls.contains("start"))
        coordinator.engine(b.id, state: .completed)
        coordinator.appWillEnterForeground()
        await settle()
        XCTAssertTrue(fg.calls.contains("start"), "back in the foreground it starts")
    }

    /// Every state is what it was before the app ended; only what was at work tries again (user decision 2026-12-30).
    func testALaunchBeginsOnlyWhatWasAtWork() async {
        let states: [TaskState] = [.downloading, .queued, .needsForeground, .paused, .failed, .needsUser, .completed, .seeding]
        var made: [DownloadTask] = []
        for state in states {
            var one = task(state.rawValue)
            one.entries[0].state = state
            made.append(one)
            store.add(one)
        }
        var waits = task("waits")
        (waits.queuedAt, waits.entries[0].state) = (Date(), .queued)
        store.add(waits)
        store.saveNow()
        let again = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        let launched = TaskCoordinator(store: again, maxConcurrent: 3), engine2 = ContractEngine(.http, store: again)
        launched.register(engine2)
        await settle()
        XCTAssertEqual(Set(engine2.starts.map(\.taskID)), Set(made.prefix(3).map(\.id)))
        XCTAssertEqual(made.dropFirst(3).map { again.task($0.id)?.state }, states.dropFirst(3).map { $0 })
        XCTAssertTrue(again.task(waits.id)!.isWaitingInQueue, "three are at work: that is the limit")
    }

    /// What stops while the app is away gives its slot to others. Back again, no more run than the user wants, and what has no room is next.
    func testComingBackKeepsToTheLimit() async {
        let swarm = ComingAndGoingEngine(.swarm, store)
        coordinator.register(swarm)
        let torrents = ["t1", "t2"].map { task($0, engine: .swarm) }, files = ["f1", "f2"].map { task($0) }
        for one in torrents + files { coordinator.add(one) }
        XCTAssertEqual(swarm.running, Set(torrents.map(\.id)))
        coordinator.appDidEnterBackground()
        await settle()
        XCTAssertEqual(engine.starts.map(\.taskID), [files[0].id, files[1].id], "the system downloads these meanwhile")
        coordinator.engine(files[0].id, state: .completed)
        coordinator.appWillEnterForeground()
        await settle()
        XCTAssertEqual(coordinator.runningCount, 2)
        XCTAssertEqual(swarm.running.count, 1)
        let waiting = store.tasks.filter(\.isWaitingInQueue)
        XCTAssertEqual(waiting.count, 1)
        XCTAssertEqual(waiting.first?.engine, .swarm)
        XCTAssertEqual(waiting.first?.state, .queued)
        coordinator.add(task("late"))
        coordinator.engine(files[1].id, state: .completed)
        await settle()
        XCTAssertEqual(swarm.running, Set(torrents.map(\.id)), "it is before those that came later")
    }

    /// The app ended while it was away: the same as when it comes back.
    func testALaunchAfterTheBackgroundKeepsToTheLimit() async {
        for (name, engine, state) in [("f1", EngineRef.http, TaskState.downloading), ("t1", .swarm, .needsForeground), ("t2", .swarm, .needsForeground), ("t3", .swarm, .needsForeground)] {
            var one = task(name, engine: engine)
            one.entries[0].state = state
            store.add(one)
        }
        store.saveNow()
        let again = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        let launched = TaskCoordinator(store: again, maxConcurrent: 2), swarm = ComingAndGoingEngine(.swarm, again)
        launched.register(ContractEngine(.http, store: again))
        launched.register(swarm)
        await settle()
        launched.appWillEnterForeground()
        await settle()
        XCTAssertEqual(launched.runningCount, 2)
        XCTAssertEqual(swarm.running.count, 1)
        XCTAssertEqual(again.tasks.filter(\.isWaitingInQueue).count, 2)
    }

    /// What a page has begun can't wait, and can't always stop: it goes on over the limit, and the app stops others for a film instead.
    func testWhatAPageHasBegunGoesOnOverTheLimit() async {
        let a = task("a"), b = task("b"), begun = task("begun"), film = task("film")
        for one in [a, b] { coordinator.add(one) }
        coordinator.add(begun, handle: PageHandle())
        XCTAssertEqual(store.task(begun.id)?.state, .downloading)
        XCTAssertEqual(coordinator.runningCount, 3)
        coordinator.add(film)
        XCTAssertTrue(store.task(film.id)!.isWaitingInQueue, "the next one waits as always")
        coordinator.engine(a.id, state: .completed)
        await settle()
        XCTAssertTrue(store.task(film.id)!.isWaitingInQueue, "two are at work still")
        coordinator.want([(film.id, film.entries[0].id)])
        await settle()
        XCTAssertEqual(store.task(begun.id)?.state, .downloading)
        XCTAssertTrue(store.task(b.id)!.isWaitingInQueue)
        XCTAssertEqual(store.task(film.id)?.state, .downloading)
        // The user stopped it: it is one like any other then.
        coordinator.pause(begun.id)
        await settle()
        coordinator.resume(begun.id)
        XCTAssertTrue(store.task(begun.id)!.isWaitingInQueue)
    }

    func testWaitingTasksStayWaitingAcrossARelaunch() async {
        let tasks = (0..<3).map { task("t\($0)") }
        for t in tasks { coordinator.add(t) }
        store.saveNow()
        let again = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        XCTAssertTrue(again.task(tasks[2].id)!.isWaitingInQueue)
        let coordinator2 = TaskCoordinator(store: again, maxConcurrent: 3)
        let engine2 = ContractEngine(.http, store: again)
        coordinator2.register(engine2)
        coordinator2.pumpQueue()
        XCTAssertEqual(engine2.starts.map(\.taskID), tasks.map(\.id), "what was at work is before it")
    }

    /// The user wanted fewer at once while these were at work, which let them go on. After a launch the limit is the limit.
    func testALaunchKeepsToALimitThatWasLowered() async {
        for i in 0..<5 {
            var one = task("t\(i)")
            one.entries[0].state = .downloading
            store.add(one)
        }
        store.saveNow()
        let again = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        let launched = TaskCoordinator(store: again, maxConcurrent: 2), engine2 = ContractEngine(.http, store: again)
        XCTAssertEqual(Set(again.tasks.map(\.state)), [.queued], "nothing is at work yet")
        launched.register(engine2)
        await settle()
        XCTAssertEqual(engine2.starts.count, 2)
        XCTAssertEqual(launched.runningCount, 2)
        XCTAssertEqual(again.tasks.filter(\.isWaitingInQueue).count, 3)
    }

    /// What can wait does, with the thing it is made with; and that is not there any more after a launch.
    func testAHandleThatCanWaitWaits() async throws {
        let a = task("a"), b = task("b"), made = task("made")
        for one in [a, b] { coordinator.add(one) }
        let handle = PageHandle(canWait: true)
        coordinator.add(made, handle: handle)
        XCTAssertTrue(store.task(made.id)!.isWaitingInQueue)
        store.saveNow()
        coordinator.engine(a.id, state: .completed)
        await settle()
        let start = try XCTUnwrap(engine.starts.last)
        XCTAssertEqual(start.taskID, made.id)
        XCTAssertTrue(start.handle === handle)

        let again = TaskStore(fileURL: dir.appendingPathComponent("tasks.json")), launched = TaskCoordinator(store: again), engine2 = ContractEngine(.http, store: again)
        launched.register(engine2)
        await settle()
        let lost = try XCTUnwrap(engine2.starts.first { $0.taskID == made.id }?.handle)
        XCTAssertEqual(lost.kind, handle.kind, "the same kind of thing")
        XCTAssertEqual(lost.request.url, handle.request.url)
        XCTAssertNotNil(lost.gone)
        launched.pause(made.id)
        launched.resume(made.id)
        XCTAssertNil(engine2.starts.last?.handle, "it has heard of it")
        XCTAssertNil(engine2.starts.first { $0.taskID == b.id }?.handle)
    }

    /// A file that has failed is tried again when the user says so, not because the app went away and came back, or was ended.
    func testWhatHasFailedStaysSoUntilTheUserGoesOn() async throws {
        let server = try TestHTTPServer { $0.path == "/gone" ? .init(status: 404) : .init(body: Data("0123456789".utf8), stallAfter: 1, stallSeconds: 20) }
        defer { server.stop() }
        let layout = StorageLayout(downloadsRoot: dir.appendingPathComponent("d"), supportRoot: dir.appendingPathComponent("s")), store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout), engine = ForegroundHTTPEngine(store: store, layout: layout, transport: URLSessionTransport.shared, ref: .http)
        coordinator.register(engine)
        let both = DownloadTask.made(of: ["gone", "slow"].map { ResolvedFile(name: $0, request: TaskRequest(url: URL(string: "\(server.baseURL)/\($0)")!)) }, named: "Pack")
        coordinator.add(both)
        func states() -> [TaskState]? { store.task(both.id)?.entries.map(\.state) }
        func asked(_ path: String) -> Int { server.requests.filter { $0.path == path }.count }
        for _ in 0..<300 where states() != [.failed, .downloading] || asked("/slow") < 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        coordinator.appDidEnterBackground()
        XCTAssertEqual(states(), [.failed, .needsForeground])
        coordinator.appWillEnterForeground()
        for _ in 0..<300 where asked("/slow") < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(states(), [.failed, .downloading])
        XCTAssertEqual(asked("/gone"), 1)
        coordinator.pause(both.id)
        coordinator.resume(both.id)
        for _ in 0..<300 where asked("/gone") < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(asked("/gone"), 2)
        coordinator.delete(both.id, deleteFiles: true)
    }

    /// The transfers of a task are part of it: they go on when it starts, and not before.
    func testTransfersWaitForTheirTask() async throws {
        let server = try TestHTTPServer { .init(body: Data($0.path.utf8)) }
        defer { server.stop() }
        let file = dir.appendingPathComponent("transfers.json"), ledger = TransferLedger(fileURL: file)
        var tasks: [DownloadTask] = []
        for i in 0..<2 {
            var one = task("t\(i)")
            one.entries[0].state = .downloading
            store.add(one)
            tasks.append(one)
            ledger.add(TransferJob(taskID: one.id, request: TaskRequest(url: URL(string: "\(server.baseURL)/\(i)")!), file: "part", destination: dir.appendingPathComponent("out/\(i)")))
        }
        store.saveNow()
        let again = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        let launched = TaskCoordinator(store: again, maxConcurrent: 1), engine2 = ContractEngine(.http, store: again)
        launched.transfers = HTTPTransferService(ledger: ledger, transport: URLSessionTransport.shared, stagingDir: dir.appendingPathComponent("staging"))
        launched.transfers?.resolveDestination = nil
        launched.register(engine2)
        for _ in 0..<200 where server.requests.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(server.requests.map(\.path), ["/0"])
        launched.engine(tasks[0].id, state: .completed)
        for _ in 0..<200 where server.requests.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(server.requests.map(\.path), ["/0", "/1"])
    }

    /// Subtasks go on with the task they work for, which has to wait like any other.
    func testSubtasksWaitForTheirTask() async throws {
        let plugin = EngineRef(id: "m/p", displayName: "P", backgroundCapable: false)
        for name in ["one", "two"] {
            var parent = task(name, engine: plugin)
            parent.entries[0].state = .downloading
            store.add(parent)
            var child = task(name + "-child")
            child.entries[0].state = .downloading
            child.subtask = Subtask(parent: parent.id)
            store.add(child)
        }
        store.saveNow()
        let again = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        let launched = TaskCoordinator(store: again, maxConcurrent: 1), http = ContractEngine(.http, store: again), program = ContractEngine(plugin, store: again)
        func names(_ engine: ContractEngine) -> [String?] { engine.starts.map { again.task($0.taskID)?.title } }
        launched.register(http)
        launched.register(program)
        await settle()
        XCTAssertEqual(names(program), ["one"])
        XCTAssertEqual(names(http), ["one-child"])
        launched.engine(try XCTUnwrap(program.starts.first).taskID, state: .failed("why"))
        await settle()
        await settle()
        XCTAssertEqual(names(program), ["one", "two"])
        XCTAssertEqual(names(http), ["one-child", "two-child"])
    }
}

@MainActor
final class TransferTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var engine: ContractEngine!
    private var server: TestHTTPServer!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        engine = ContractEngine(EngineRef(id: "m/p", displayName: "P", backgroundCapable: false), store: store)
        coordinator.register(engine)
        server = try TestHTTPServer { request in
            if request.path == "/missing" { return .init(status: 404) }
            return .init(body: Data("segment:\(request.path)".utf8))
        }
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers.json")),
                                                    transport: URLSessionTransport.shared, stagingDir: layout.stagingDir)
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func waitForEvents(_ count: Int) async {
        for _ in 0..<200 where engine.events.filter({ if case .progress = $0 { return false } else { return true } }).count < count {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testAnEngineCanHaveTheAppFetchAFileIntoItsFolder() async throws {
        let t = task("", engine: engine.ref)
        coordinator.add(t)
        let request = TaskRequest(url: URL(string: server.baseURL + "/seg/1.ts")!)
        let id = try coordinator.engine(t.id, transfer: TransferOrder(request: .request(request), file: "parts/1.ts"))
        await waitForEvents(1)
        XCTAssertTrue(engine.events.contains(.finished(id: id, file: "parts/1.ts")))
        let file = engine.starts[0].folder.appendingPathComponent("parts/1.ts")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "segment:/seg/1.ts")

        // The engine's next start says how its transfers went.
        coordinator.pause(t.id)
        coordinator.resume(t.id)
        let status = try XCTUnwrap(engine.starts.last?.transfers.first)
        XCTAssertEqual(status.id, id)
        XCTAssertEqual(status.phase, .finished)
        XCTAssertEqual(status.receivedBytes, Int64("segment:/seg/1.ts".utf8.count))
    }

    func testAFailedTransferIsReported() async throws {
        let t = task("", engine: engine.ref)
        coordinator.add(t)
        let id = try coordinator.engine(t.id, transfer: TransferOrder(
            request: .request(TaskRequest(url: URL(string: server.baseURL + "/missing")!)), file: "x.bin"))
        await waitForEvents(1)
        guard case .failed(let failedID, "x.bin", let message)? = engine.events.last else { return XCTFail("\(engine.events)") }
        XCTAssertEqual(failedID, id)
        XCTAssertTrue(message.contains("404"), message)
    }

    func testTransfersStayInsideTheTaskFolder() {
        let t = task("", engine: engine.ref)
        coordinator.add(t)
        let request = DescriptorRequest.request(TaskRequest(url: URL(string: server.baseURL + "/a")!))
        for bad in ["../escape", "/etc/passwd", "a/../../b", ""] {
            XCTAssertThrowsError(try coordinator.engine(t.id, transfer: TransferOrder(request: request, file: bad)), bad)
        }
        XCTAssertThrowsError(try coordinator.engine(t.id, transfer: TransferOrder(request: .ref("r1"), file: "a"))) {
            XCTAssertEqual($0 as? EngineContractError, .requestReferenceUnavailable("r1"))
        }
        XCTAssertThrowsError(try coordinator.engine(UUID(), transfer: TransferOrder(request: request, file: "a")))
    }

    func testAPartWrittenQuicklyIsAllThereIsInItsFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), file = folder.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for text in ["longer", "new", ""] {
            try Data(text.utf8).write(quickly: file)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        }
        XCTAssertThrowsError(try Data().write(quickly: folder)) { XCTAssertTrue($0 is CocoaError, "\($0)") }
        XCTAssertThrowsError(try Data().write(quickly: folder.appendingPathComponent("nothing/a"))) { XCTAssertTrue($0 is CocoaError, "\($0)") }
    }

    /// A link in the task's folder, however it came there: the app neither writes nor takes a file through it.
    func testALinkInTheTaskFolderLeadsNowhere() async throws {
        let t = task("", engine: engine.ref)
        coordinator.add(t)
        let folder = coordinator.folder(for: t), others = layout.supportRoot.appendingPathComponent("Others")
        let fm = FileManager.default
        for place in [folder, others] { try fm.createDirectory(at: place, withIntermediateDirectories: true) }
        try Data("not yours".utf8).write(to: others.appendingPathComponent("secret.txt"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("out"), withDestinationURL: others)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("leaf.txt"), withDestinationURL: others.appendingPathComponent("secret.txt"))
        _ = try coordinator.engine(t.id, transfer: TransferOrder(
            request: .request(TaskRequest(url: URL(string: server.baseURL + "/b")!)), file: "out/planted.bin"))
        await waitForEvents(1)
        guard case .failed? = engine.events.last else { return XCTFail("\(engine.events)") }
        XCTAssertThrowsError(try EngineFolder.url("out/secret.txt", in: folder))
        XCTAssertThrowsError(try EngineFolder.url("leaf.txt", in: folder))

        coordinator.engine(t.id, files: [EngineFileInfo(path: "out/secret.txt", size: 9), EngineFileInfo(path: "leaf.txt", size: 9)])
        coordinator.engine(t.id, state: .completed)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: others.path), ["secret.txt"])
        XCTAssertEqual((try? fm.subpathsOfDirectory(atPath: layout.downloadsRoot.path)) ?? [], [])

        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("out"), withDestinationURL: others)
        EngineFolder.removeLinks(in: folder)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: others.path), ["secret.txt"])
    }

    func testTheLedgerOutlivesTheProcess() async throws {
        let t = task("", engine: engine.ref)
        coordinator.add(t)
        let id = try coordinator.engine(t.id, transfer: TransferOrder(
            request: .request(TaskRequest(url: URL(string: server.baseURL + "/b")!)), file: "b.bin"))
        await waitForEvents(1)
        let reread = TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers.json"))
        XCTAssertEqual(reread.statuses(taskID: t.id).map(\.id), [id])
        XCTAssertEqual(reread.statuses(taskID: t.id).first?.phase, .finished)
    }

    func testDeletingATaskCancelsAndForgetsItsTransfers() throws {
        let t = task("", engine: engine.ref)
        coordinator.add(t)
        _ = try coordinator.engine(t.id, transfer: TransferOrder(
            request: .request(TaskRequest(url: URL(string: server.baseURL + "/c")!)), file: "c.bin"))
        coordinator.delete(t.id, deleteFiles: true)
        XCTAssertTrue(coordinator.transfers!.statuses(taskID: t.id).isEmpty)
    }
}

@MainActor
private final class FakePermits: BackgroundPermitProvider {
    var isActive = false
    var requests = 0
    func requestPermit() { requests += 1; isActive = true }
}

@MainActor
final class BackgroundPermitTests: XCTestCase {
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var torrents: FakeForegroundEngine!
    private var http: ContractEngine!
    private var permits: FakePermits!
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("permit-\(UUID().uuidString)")
        store = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        coordinator = TaskCoordinator(store: store)
        torrents = FakeForegroundEngine(.swarm, store: store)
        http = ContractEngine(.http, store: store)
        coordinator.register(torrents)
        coordinator.register(http)
        permits = FakePermits()
        coordinator.backgroundPermits = permits
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func testStartingForegroundOnlyWorkAsksForAPermit() {
        coordinator.add(task("f"))
        XCTAssertEqual(permits.requests, 0, "background-capable work needs none")
        coordinator.add(task("t", engine: .swarm))
        XCTAssertEqual(permits.requests, 1)
        XCTAssertEqual(coordinator.foregroundOnlyWork.map(\.title), ["t"])
        // It goes on without the app.
        coordinator.engine(store.tasks.first { $0.title == "t" }!.id, state: .elsewhere)
        XCTAssertTrue(coordinator.foregroundOnlyWork.isEmpty)
    }

    /// The system's progress is the only one shown while a permit is held: it is about every download, until the last.
    func testThePermitIsHeldForEveryDownloadGoingOn() {
        coordinator.maxConcurrent = 2
        for made in [task("f"), task("t", engine: .swarm), task("waits")] { coordinator.add(made) }
        XCTAssertEqual(Set(coordinator.permitWork.map(\.title)), ["f", "t"])
        coordinator.engine(store.tasks.first { $0.title == "t" }!.id, state: .completed)
        XCTAssertTrue(coordinator.foregroundOnlyWork.isEmpty)
        XCTAssertTrue(coordinator.permitWork.map(\.title).contains("f"))
        for task in store.tasks { coordinator.delete(task.id, deleteFiles: false) }
        XCTAssertTrue(coordinator.permitWork.isEmpty)
    }

    func testWithAPermitEnginesKeepRunningUntilItEnds() {
        coordinator.add(task("t", engine: .swarm))
        coordinator.appDidEnterBackground()
        XCTAssertFalse(torrents.calls.contains("background"), "the permit keeps it going")
        permits.isActive = false
        coordinator.backgroundPermitEnded()
        XCTAssertEqual(torrents.calls.last, "background")
    }

    func testWithoutAPermitEnginesStopAsBefore() {
        coordinator.add(task("t", engine: .swarm))
        permits.isActive = false
        coordinator.appDidEnterBackground()
        XCTAssertEqual(torrents.calls.last, "background")
    }

    func testAPermitEndingInTheForegroundStopsNothing() {
        coordinator.add(task("t", engine: .swarm))
        coordinator.backgroundPermitEnded()
        XCTAssertFalse(torrents.calls.contains("background"))
    }

    /// Two things can keep the app running (iOS 26's permit, the Picture in Picture window): the engines stop when
    /// the last one ends.
    func testAPermitEndingWhileSomethingElseKeepsTheAppRunningStopsNothing() {
        coordinator.add(task("t", engine: .swarm))
        coordinator.appDidEnterBackground()
        coordinator.backgroundPermitEnded()
        XCTAssertFalse(torrents.calls.contains("background"))
        permits.isActive = false
        coordinator.backgroundPermitEnded()
        XCTAssertEqual(torrents.calls.last, "background")
    }

    func testAPermitThatComesAfterTheAppLeftStartsWhatStopped() {
        coordinator.add(task("t", engine: .swarm))
        permits.isActive = false
        coordinator.appDidEnterBackground()
        coordinator.backgroundPermitBegan()
        XCTAssertEqual(torrents.calls.last, "background", "none came")
        permits.isActive = true
        coordinator.backgroundPermitBegan()
        XCTAssertEqual(torrents.calls.last, "foreground")
    }

    func testQueuedForegroundOnlyWorkStartsInTheBackgroundOnlyWithAPermit() async {
        coordinator.maxConcurrent = 1
        coordinator.add(task("f"))
        coordinator.add(task("t", engine: .swarm))
        let queued = store.tasks.first { $0.title == "t" }!.id
        coordinator.appDidEnterBackground()
        coordinator.engine(store.tasks.first { $0.title == "f" }!.id, state: .completed)
        await settle()
        XCTAssertTrue(store.task(queued)!.isWaitingInQueue, "without a permit it waits for the app")
        permits.isActive = true
        coordinator.backgroundPermitBegan()
        await settle()
        XCTAssertFalse(store.task(queued)!.isWaitingInQueue)
    }

    func testNoPermitIsAskedForFromTheBackground() async {
        coordinator.maxConcurrent = 1
        coordinator.add(task("f"))
        coordinator.add(task("t", engine: .swarm))
        coordinator.appDidEnterBackground()
        permits.requests = 0
        coordinator.engine(store.tasks.last!.id, state: .completed)
        await settle()
        XCTAssertEqual(permits.requests, 0)
    }
}
