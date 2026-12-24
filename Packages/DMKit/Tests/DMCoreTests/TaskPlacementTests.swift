import XCTest
import DMTestSupport
@testable import DMCore

/// The new-task window's two fixed fields (plan section 7): the name and where it goes.
@MainActor
final class TaskPlacementTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("placement-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var layout: StorageLayout {
        StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
    }

    private func file(_ name: String, _ url: String, path: String = "") -> ResolvedFile {
        ResolvedFile(name: name, path: path, size: nil, request: TaskRequest(url: URL(string: url)!))
    }

    private func finish(_ store: TaskStore, _ task: DownloadTask, suggested: String? = nil) throws {
        let staged = root.appendingPathComponent("staged-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: staged)
        store.placeFinishedFile(taskID: task.id, entryID: task.entries[0].id, staged: staged, suggestedName: suggested, layout: layout)
    }

    func testOneFileGetsItsNameTitleAndFolder() throws {
        let task = DownloadTask.made(of: [file("a.bin", "https://a.test/a")], placement: TaskPlacement(title: "My file", name: "b.bin", directory: "Work/../../2026"))
        XCTAssertEqual(task.title, "My file")
        XCTAssertEqual(task.entries[0].name, "b.bin")
        XCTAssertEqual(task.descriptor?.name, "b.bin")
        XCTAssertEqual(task.directory, "Work/2026", "never above the downloads root")

        let store = TaskStore(fileURL: layout.tasksFile)
        store.add(task)
        try finish(store, task, suggested: "server.bin")
        let done = try XCTUnwrap(store.task(task.id))
        XCTAssertEqual(done.entries[0].savedPath, "Work/2026/b.bin")
        XCTAssertEqual(done.title, "My file", "the title the user set stays")
    }

    func testTheTitleFollowsTheNameUnlessSet() {
        let task = DownloadTask.made(of: [file("a.bin", "https://a.test/a")], placement: TaskPlacement(title: "  ", name: "c.bin"))
        XCTAssertEqual(task.title, "c.bin")
        XCTAssertNil(task.directory)
    }

    func testANamelessTaskStillTakesTheServersName() throws {
        let store = TaskStore(fileURL: layout.tasksFile)
        let task = DownloadTask(title: "a.test", kind: .file, engine: .http,
                                entries: [TaskEntry(name: "", request: TaskRequest(url: URL(string: "https://a.test/")!))])
        store.add(task)
        try finish(store, task, suggested: "real.zip")
        XCTAssertEqual(store.task(task.id)?.title, "real.zip")
    }

    func testAFolderGoesIntoThePickedOneUnderItsOwnName() throws {
        let album = DownloadTask.made(of: [file("1.mp3", "https://a.test/1"), file("2.mp3", "https://a.test/2")], named: "Album",
                                      placement: TaskPlacement(name: "Live", directory: "Music"))
        XCTAssertEqual([album.folderName, album.title, album.directory], ["Live", "Live", "Music"])
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        // The same name in another folder is not taken; in the same folder it is.
        try FileManager.default.createDirectory(at: layout.directory("Music").appendingPathComponent("Live"),
                                                withIntermediateDirectories: true)
        coordinator.add(album)
        let task = store.tasks[0]
        XCTAssertEqual(task.folderName, "Live (1)")
        try finish(store, task)
        XCTAssertEqual(store.task(task.id)?.entries[0].savedPath, "Music/Live (1)/1.mp3")
    }

    func testAFolderTaskWritesInsideThePickedFolder() {
        var task = DownloadTask(title: "t", kind: .folder, engine: .http, folderName: "Pack",
                                entries: [TaskEntry(name: "a", request: TaskRequest(url: URL(string: "https://a.test/a")!))])
        task.directory = "Downloads"
        let coordinator = TaskCoordinator(store: TaskStore(fileURL: layout.tasksFile), layout: layout)
        XCTAssertEqual(coordinator.folder(for: task).standardizedFileURL.path,
                       layout.downloadsRoot.appendingPathComponent("Downloads/Pack").standardizedFileURL.path)
    }
}

extension TaskPlacementTests {
    func testATaskCanBeRenamedAndMovedUntilItsFileIsPlaced() throws {
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        let task = DownloadTask(title: "a.bin", kind: .file, engine: .http,
                                entries: [TaskEntry(name: "a.bin", request: TaskRequest(url: URL(string: "https://a.test/a")!))])
        store.add(task)
        try coordinator.edit(task.id, TaskPlacement(title: "Report", name: "b.bin", directory: "Docs/2026"))
        var edited = try XCTUnwrap(store.task(task.id))
        XCTAssertEqual(edited.title, "Report")
        XCTAssertEqual(edited.entries[0].name, "b.bin")
        XCTAssertEqual(edited.directory, "Docs/2026")
        try finish(store, edited)
        // Placed: only the title changes now.
        try coordinator.edit(task.id, TaskPlacement(title: "New name", name: "c.bin", directory: nil))
        edited = try XCTUnwrap(store.task(task.id))
        XCTAssertEqual(edited.title, "New name")
        XCTAssertEqual(edited.entries[0].name, "b.bin")
        XCTAssertEqual(edited.entries[0].savedPath, "Docs/2026/b.bin")
        XCTAssertFalse(edited.canMove)
    }

    /// A file added through a handle just as the engine says the task is done (plan section 7): the
    /// engine never saw it, so it is not marked done; the task starts again for it.
    func testAFileAddedWhileTheEngineFinishesIsNotMarkedDone() throws {
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        let engine = FakeEngine(EngineRef(id: "test/daemon", displayName: "d", backgroundCapable: false), store: store)
        coordinator.register(engine)
        var task = DownloadTask.made(of: [file("1.mp3", "https://a.test/1.mp3")], named: "Feed", engine: engine.ref)
        task.entries[0].state = .downloading
        coordinator.add(task)
        XCTAssertEqual(engine.calls, ["start"])
        coordinator.engine(task.id, state: .running)
        // The engine reports the first file, then the task done, before it handles the update.
        coordinator.engine(task.id, files: [EngineFileInfo(path: "1.mp3", size: 3, receivedBytes: 3)])
        let added = try coordinator.addFiles([file("2.mp3", "https://a.test/2.mp3")], to: task.id)
        coordinator.engine(task.id, state: .completed)
        let after = try XCTUnwrap(store.task(task.id))
        XCTAssertEqual(after.entries.first { $0.name == "1.mp3" }?.state, .completed)
        XCTAssertNotEqual(after.entries.first { $0.id == added[0] }?.state, .completed)
        XCTAssertEqual(engine.calls, ["start", "start"], "started again for the new file")
        // Once the engine started again, its own "done" counts for every file.
        coordinator.engine(task.id, state: .completed)
        XCTAssertTrue(store.task(task.id)?.entries.allSatisfy { $0.state == .completed } == true)
    }
}

/// Folders tasks own (plan section 0): deleting a folder task with its files removes the folder.
extension TaskPlacementTests {
    private func folderTask(_ title: String, _ folder: String, in directory: String? = nil) -> DownloadTask {
        var task = DownloadTask.made(of: [file("a.bin", "https://a.test/a")], named: folder)
        task.title = title
        task.directory = directory
        return task
    }

    func testATasksFolderAndWhatIsInItAreTaken() {
        let store = TaskStore(fileURL: layout.tasksFile)
        store.add(folderTask("Task A", "a"))
        store.add(folderTask("Album A", "Album", in: "Music"))
        store.add(DownloadTask.made(of: [file("1", "https://a.test/1"), file("2", "https://a.test/2")], named: "pack",
                                    placement: TaskPlacement(title: "One pack", directory: "Work")))
        let owned = store.ownedFolders
        XCTAssertEqual(owned.owner(of: "a"), "Task A")
        XCTAssertEqual(owned.owner(of: "a/sub/deeper"), "Task A")
        XCTAssertEqual(owned.owner(of: "A"), "Task A", "the disk may ignore case")
        XCTAssertEqual(owned.owner(of: "Music/Album"), "Album A")
        XCTAssertEqual(owned.owner(of: "Work/pack/x"), "One pack")
        for free in [nil, "", "Music", "Work", "ab", "b/a", "Music/Other"] {
            XCTAssertNil(owned.owner(of: free), "\(free ?? "nil") is no task's")
        }
    }

    func testAFolderIsFreeAgainOnceItsTaskIsGone() throws {
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        let task = folderTask("Task A", "a")
        store.add(task)
        XCTAssertThrowsError(try coordinator.checkFolder("a/x")) {
            XCTAssertEqual($0 as? FolderOwnedError, FolderOwnedError(folder: "a/x", owner: "Task A"))
        }
        store.remove(task.id)
        XCTAssertNoThrow(try coordinator.checkFolder("a/x"))
    }

    /// Whatever the caller asked for, nothing lands in another task's folder.
    func testTheCoordinatorKeepsNewAndMovedTasksOutOfATasksFolder() throws {
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(FakeEngine(.http, store: store))
        store.add(folderTask("Task A", "a"))
        var one = DownloadTask(title: "b.bin", kind: .file, engine: .http,
                               entries: [TaskEntry(name: "b.bin", request: TaskRequest(url: URL(string: "https://a.test/b")!))])
        one.directory = "a"
        coordinator.add(one)
        XCTAssertNil(store.task(one.id)?.directory)
        let pack = DownloadTask.made(of: [file("1", "https://a.test/1"), file("2", "https://a.test/2")], named: "pack", placement: TaskPlacement(directory: "a/inner"))
        coordinator.add(pack)
        XCTAssertNil(try XCTUnwrap(store.task(pack.id)).directory)
        XCTAssertThrowsError(try coordinator.edit(one.id, TaskPlacement(title: "Renamed", directory: "a")))
        XCTAssertEqual(store.task(one.id)?.title, "b.bin", "a refused edit changes nothing")
        try coordinator.edit(one.id, TaskPlacement(directory: "Music"))
        XCTAssertEqual(store.task(one.id)?.directory, "Music")
    }

    func testSpeedIsMeasuredForAnyEngine() {
        let store = TaskStore(fileURL: layout.tasksFile)
        var task = DownloadTask(title: "a", kind: .file, engine: .http,
                                entries: [TaskEntry(name: "a", request: TaskRequest(url: URL(string: "https://a.test/a")!), expectedBytes: 10_000)])
        task.entries[0].state = .downloading
        store.add(task)
        let meter = TransferMeter(window: 5)
        let start = Date(timeIntervalSince1970: 1_000)
        func at(_ second: Double, _ bytes: Int64) {
            store.update(task.id) { $0.entries[0].receivedBytes = bytes }
            meter.sample(store, now: start.addingTimeInterval(second))
        }
        at(0, 0)
        XCTAssertNil(meter.rates[task.id], "one sample is no speed")
        for second in 1...4 { at(Double(second), Int64(second) * 1_000) }
        XCTAssertEqual(meter.rates[task.id], 1_000)
        XCTAssertEqual(TransferMeter.secondsLeft(received: 4_000, expected: 10_000, rate: 1_000), 6)
        for second in 5...12 { at(Double(second), 4_000) }
        XCTAssertEqual(meter.rates[task.id], 0, "stalled")
        XCTAssertNil(TransferMeter.secondsLeft(received: 4_000, expected: 10_000, rate: 0))
        // The app was suspended for an hour: what came in meanwhile is no speed.
        at(3_600, 9_000)
        XCTAssertNil(meter.rates[task.id])
        // An engine that knows its speed is believed.
        store.setLiveProgress(task.id, EngineProgress(receivedBytes: 9_000, downloadRate: 77))
        at(3_601, 9_100)
        XCTAssertEqual(meter.rates[task.id], 77)
        store.update(task.id) { $0.entries[0].state = .completed }
        meter.sample(store, now: start.addingTimeInterval(3_602))
        XCTAssertNil(meter.rates[task.id])
    }
}
