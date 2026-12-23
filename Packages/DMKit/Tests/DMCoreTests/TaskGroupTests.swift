import XCTest
@testable import DMCore

private func resolved(_ name: String, _ url: String, path: String = "", size: Int64? = nil) -> ResolvedFile {
    ResolvedFile(name: name, path: path, size: size, request: TaskRequest(url: URL(string: url)!))
}

private func makeRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("groups-\(UUID().uuidString)", isDirectory: true)
}

final class TaskBatchTests: XCTestCase {
    func testOneUnnamedFileIsOneTaskWithoutAGroup() {
        let batch = TaskBatch.from(ResolvedResource(files: [resolved("a.mp4", "https://a.test/a.mp4")]),
                                   source: TaskSource(), fallbackTitle: "x") { _ in .http }
        XCTAssertNil(batch.group)
        XCTAssertEqual(batch.tasks.count, 1)
        XCTAssertEqual(batch.tasks[0].title, "a.mp4")
        XCTAssertEqual(batch.tasks[0].kind, .file)
        XCTAssertNil(batch.tasks[0].groupID)
        XCTAssertEqual(batch.title, "a.mp4")
    }

    func testSeveralFilesBecomeAGroupWithATaskPerFileOnItsOwnEngine() {
        let resource = ResolvedResource(name: "Album/1", files: [
            resolved("p0.jpg", "https://a.test/p0.jpg", size: 10),
            resolved("", "https://a.test/sub/p1.jpg", path: "sub"),
            resolved("v.mp4", "blob:https://a.test/1"),
        ])
        let batch = TaskBatch.from(resource, source: TaskSource(pluginID: "m/p"), fallbackTitle: "x") { f in
            f.request.isBlob ? .pluginStream : .http
        }
        let group = try! XCTUnwrap(batch.group)
        XCTAssertEqual(group.folderName, "Album_1", "the name is one path component")
        XCTAssertEqual(group.title, "Album_1")
        XCTAssertEqual(batch.tasks.map(\.title), ["p0.jpg", "p1.jpg", "v.mp4"])
        XCTAssertEqual(batch.tasks.map(\.engine.id), [EngineRef.http.id, EngineRef.http.id, EngineRef.pluginStream.id])
        XCTAssertTrue(batch.tasks.allSatisfy { $0.groupID == group.id && $0.entries.count == 1 })
        XCTAssertEqual(batch.tasks.map(\.kind), [.file, .file, .unknown], "a plugin's own engine may make more than one")
        XCTAssertEqual(batch.tasks[1].entries[0].path, "sub")
        XCTAssertEqual(batch.tasks[0].entries[0].expectedBytes, 10)
        XCTAssertEqual(batch.tasks[0].source.pluginID, "m/p")
    }

    func testANamedSingleFileIsStillAGroup() {
        let batch = TaskBatch.from(ResolvedResource(name: "Post 1", files: [resolved("a.jpg", "https://a.test/a.jpg")]),
                                   source: TaskSource(), fallbackTitle: "x") { _ in .http }
        XCTAssertEqual(batch.group?.folderName, "Post 1")
        XCTAssertEqual(batch.tasks.count, 1)
    }

    func testTotalsCombineTheTasks() {
        var a = DownloadTask(title: "a", kind: .file, engine: .http, entries: [
            TaskEntry(name: "a", request: TaskRequest(url: URL(string: "https://a.test/a")!), expectedBytes: 100)])
        a.entries[0].receivedBytes = 100
        a.entries[0].state = .completed
        var b = DownloadTask(title: "b", kind: .file, engine: .pluginStream, entries: [
            TaskEntry(name: "b", request: TaskRequest(url: URL(string: "https://a.test/b")!), expectedBytes: 300)])
        b.entries[0].receivedBytes = 50
        b.entries[0].state = .downloading
        let totals = TaskTotals([a, b])
        XCTAssertEqual(totals.state, .downloading)
        XCTAssertEqual(totals.receivedBytes, 150)
        XCTAssertEqual(totals.expectedBytes, 400)
        XCTAssertEqual(totals.fractionCompleted, 150.0 / 400.0)
        XCTAssertNil(totals.commonEngine)
        XCTAssertEqual(TaskTotals([a]).commonEngine, .http)
        b.entries[0].expectedBytes = nil
        XCTAssertNil(TaskTotals([a, b]).expectedBytes)
        XCTAssertNil(TaskTotals([a, b]).fractionCompleted)
        b.entries[0].state = .failed
        XCTAssertEqual(TaskTotals([a, b]).state, .failed)
    }

    func testTheSystemsBarMovesWithoutASize() {
        var task = DownloadTask(title: "live", kind: .file, engine: .recorder, entries: [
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
}

@MainActor
final class TaskStoreGroupTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws { root = makeRoot() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var file: URL { root.appendingPathComponent("tasks.json") }

    private func batch(_ name: String, _ count: Int) -> TaskBatch {
        TaskBatch.from(ResolvedResource(name: name, files: (0..<count).map { resolved("f\($0)", "https://a.test/\(name)/\($0)") }),
                       source: TaskSource(), fallbackTitle: "x") { _ in .http }
    }

    func testListShowsEachGroupOnceWhereItsNewestTaskIs() {
        let store = TaskStore(fileURL: file)
        let single = DownloadTask(title: "one", kind: .file, engine: .http,
                                  entries: [TaskEntry(name: "one", request: TaskRequest(url: URL(string: "https://a.test/1")!))])
        store.add(single)
        let album = batch("Album", 3)
        store.add(album)
        let later = DownloadTask(title: "two", kind: .file, engine: .http,
                                 entries: [TaskEntry(name: "two", request: TaskRequest(url: URL(string: "https://a.test/2")!))])
        store.add(later)
        XCTAssertEqual(store.listItems.map(\.id), [later.id, album.group!.id, single.id])
        guard case .group(_, let tasks) = store.listItems[1] else { return XCTFail("expected the group") }
        XCTAssertEqual(tasks.map(\.id), album.tasks.map(\.id))
    }

    func testTheLastTaskTakesItsGroupAlong() {
        let store = TaskStore(fileURL: file)
        let album = batch("Album", 2)
        store.add(album)
        store.remove(album.tasks[0].id)
        XCTAssertNotNil(store.group(album.group!.id))
        store.remove(album.tasks[1].id)
        XCTAssertNil(store.group(album.group!.id))
        XCTAssertTrue(store.listItems.isEmpty)
    }

    func testGroupsAndTasksSurviveARestart() throws {
        let store = TaskStore(fileURL: file)
        let album = batch("Album", 2)
        store.add(album)
        store.saveNow()
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        XCTAssertEqual(json?["version"] as? Int, 2)
        // Dates are saved to the second, so compare everything else.
        let reloaded = TaskStore(fileURL: file)
        XCTAssertEqual(reloaded.groups.map(\.id), store.groups.map(\.id))
        XCTAssertEqual(reloaded.groups.map(\.folderName), ["Album"])
        XCTAssertEqual(reloaded.tasks.map(\.id), store.tasks.map(\.id))
        XCTAssertEqual(reloaded.tasks.map(\.groupID), store.tasks.map(\.groupID))
        XCTAssertEqual(reloaded.tasks.map(\.entries), store.tasks.map(\.entries))
    }

    func testFilesOfAGroupGoIntoItsFolder() throws {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"),
                                   supportRoot: root.appendingPathComponent("Support"))
        let store = TaskStore(fileURL: layout.tasksFile)
        let album = TaskBatch.from(ResolvedResource(name: "Album", files: [resolved("a.bin", "https://a.test/a", path: "x")]),
                                   source: TaskSource(), fallbackTitle: "x") { _ in .http }
        store.add(album)
        let task = album.tasks[0]
        let staged = root.appendingPathComponent("staged")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: staged)
        store.placeFinishedFile(taskID: task.id, entryID: task.entries[0].id, staged: staged,
                                suggestedName: nil, layout: layout)
        XCTAssertEqual(store.task(task.id)?.entries[0].savedPath, "Album/x/a.bin")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("Album/x/a.bin"), encoding: .utf8), "hi")
    }

    func testAnUnreadableFileIsKeptAside() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)
        let store = TaskStore(fileURL: file)
        XCTAssertTrue(store.tasks.isEmpty)
        store.saveNow()
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("tasks.unreadable-") }, "\(names)")
    }

    func testFolderNamesThatPointElsewhereAreRefused() {
        let layout = StorageLayout(downloadsRoot: root, supportRoot: root)
        XCTAssertNil(layout.folder(named: ""))
        XCTAssertNil(layout.folder(named: ".."))
        XCTAssertNil(layout.folder(named: "a/b"))
        XCTAssertEqual(layout.folder(named: "Album")?.lastPathComponent, "Album")
    }
}

@MainActor
final class TaskCoordinatorGroupTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws { root = makeRoot() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func setUp(_ layout: StorageLayout) -> (TaskCoordinator, FakeEngine, FakeEngine) {
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        let http = FakeEngine(.http, store: store)
        let stream = FakeEngine(.pluginStream, store: store)
        coordinator.register(http)
        coordinator.register(stream)
        return (coordinator, http, stream)
    }

    private func album(_ coordinator: TaskCoordinator) -> TaskBatch {
        let batch = TaskBatch.from(ResolvedResource(name: "Album", files: [
            resolved("a.jpg", "https://a.test/a.jpg"), resolved("v.mp4", "blob:https://a.test/1")]),
            source: TaskSource(), fallbackTitle: "x") { f in f.request.isBlob ? .pluginStream : .http }
        coordinator.add(batch)
        return batch
    }

    func testABatchStartsEachTaskOnItsEngine() {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root)
        let (coordinator, http, stream) = setUp(layout)
        let batch = album(coordinator)
        XCTAssertEqual(http.calls, ["start"])
        XCTAssertEqual(stream.calls, ["start"])
        XCTAssertEqual(coordinator.store.tasks(inGroup: batch.group!.id).count, 2)
    }

    func testDeletingAGroupWithItsFilesRemovesTheFolder() throws {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root)
        let (coordinator, http, stream) = setUp(layout)
        let batch = album(coordinator)
        let folder = layout.downloadsRoot.appendingPathComponent("Album")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.jpg"))

        coordinator.deleteGroup(batch.group!.id, deleteFiles: true)
        XCTAssertEqual(http.calls.last, "cancel+files")
        XCTAssertEqual(stream.calls.last, "cancel+files")
        XCTAssertNil(coordinator.store.group(batch.group!.id))
        XCTAssertTrue(coordinator.store.tasks.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.downloadsRoot.path), "only the group's folder")
    }

    func testDeletingAGroupAloneKeepsTheFolder() throws {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root)
        let (coordinator, _, _) = setUp(layout)
        let batch = album(coordinator)
        let folder = layout.downloadsRoot.appendingPathComponent("Album")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        coordinator.deleteGroup(batch.group!.id, deleteFiles: false)
        XCTAssertNil(coordinator.store.group(batch.group!.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testTheLastTaskOfAGroupTakesTheFolderWhenDeletingFiles() throws {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root)
        let (coordinator, _, _) = setUp(layout)
        let batch = album(coordinator)
        let folder = layout.downloadsRoot.appendingPathComponent("Album")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        coordinator.delete(batch.tasks[0].id, deleteFiles: true)
        XCTAssertNotNil(coordinator.store.group(batch.group!.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        coordinator.delete(batch.tasks[1].id, deleteFiles: true)
        XCTAssertNil(coordinator.store.group(batch.group!.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testTheSameLinkTwiceGetsTwoFolders() throws {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root)
        let (coordinator, _, _) = setUp(layout)
        let first = album(coordinator)
        let second = album(coordinator)
        XCTAssertEqual(coordinator.store.group(first.group!.id)?.folderName, "Album")
        XCTAssertEqual(coordinator.store.group(second.group!.id)?.folderName, "Album (1)")
        // A folder left on disk by something else counts as taken too.
        try FileManager.default.createDirectory(at: layout.downloadsRoot.appendingPathComponent("Album (2)"),
                                                withIntermediateDirectories: true)
        let third = album(coordinator)
        XCTAssertEqual(coordinator.store.group(third.group!.id)?.folderName, "Album (3)")
    }

    /// Old data may have two groups in one folder: deleting one leaves the other's files.
    func testASharedFolderStaysWhileAnotherGroupUsesIt() throws {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root)
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(FakeEngine(.http, store: store))
        func shared() -> TaskBatch {
            let batch = TaskBatch.from(ResolvedResource(name: "Album", files: [resolved("a.jpg", "https://a.test/a.jpg")]),
                                       source: TaskSource(), fallbackTitle: "x") { _ in .http }
            store.add(batch) // straight into the store, as converted data is
            return batch
        }
        let older = shared()
        let newer = shared()
        let folder = layout.downloadsRoot.appendingPathComponent("Album")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.jpg"))
        coordinator.deleteGroup(newer.group!.id, deleteFiles: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.jpg").path))
        coordinator.deleteGroup(older.group!.id, deleteFiles: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testPauseAndResumeReachEveryTaskThatNeedsIt() {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root)
        let (coordinator, http, stream) = setUp(layout)
        let batch = album(coordinator)
        // Queued tasks are paused; a finished one is left alone.
        coordinator.store.updateEntry(task: batch.tasks[1].id, entry: batch.tasks[1].entries[0].id) { $0.state = .completed }
        coordinator.pauseGroup(batch.group!.id)
        XCTAssertEqual(http.calls, ["start", "pause"])
        XCTAssertEqual(stream.calls, ["start"])
        coordinator.store.updateEntry(task: batch.tasks[0].id, entry: batch.tasks[0].entries[0].id) { $0.state = .paused }
        coordinator.resumeGroup(batch.group!.id)
        XCTAssertEqual(http.calls, ["start", "pause", "start"])
        XCTAssertEqual(stream.calls, ["start"])
    }
}
