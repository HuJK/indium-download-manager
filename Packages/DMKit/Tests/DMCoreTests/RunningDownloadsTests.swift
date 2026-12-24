import XCTest
@testable import DMCore

@MainActor
final class RunningDownloadsTests: XCTestCase {
    private var dir: URL!
    private var store: TaskStore!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("running-\(UUID().uuidString)")
        store = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func task(_ title: String, _ state: TaskState, waiting: Bool = false, received: Int64 = 0) -> DownloadTask {
        var entry = TaskEntry(name: title, request: TaskRequest(url: URL(string: "https://a.test/\(title)")!), expectedBytes: 100)
        entry.state = state
        entry.receivedBytes = received
        var task = DownloadTask(title: title, kind: .file, engine: .http, entries: [entry])
        if waiting { task.queuedAt = Date() }
        return task
    }

    func testNothingRunning() {
        store.add(task("done", .completed))
        store.add(task("paused", .paused))
        store.add(task("seeding", .seeding))
        let running = RunningDownloads(store)
        XCTAssertTrue(running.isEmpty)
        XCTAssertTrue(running.covered.isEmpty)
    }

    func testRowsAreNewestFirstAndWaitingOnesAreCounted() {
        store.add(task("old", .downloading))
        store.add(task("waits", .queued, waiting: true))
        store.add(task("new", .downloading))
        let running = RunningDownloads(store)
        XCTAssertEqual(running.tasks.map(\.title), ["new", "old"])
        XCTAssertEqual(running.waiting, 1)
        XCTAssertEqual(running.covered.count, 3)
        XCTAssertFalse(running.isEmpty)
    }

    func testOnlyWaitingIsNotNothing() {
        store.add(task("waits", .queued, waiting: true))
        let running = RunningDownloads(store)
        XCTAssertTrue(running.tasks.isEmpty)
        XCTAssertFalse(running.isEmpty)
    }

    /// Its finished files count for its progress, and its subtasks are nobody's rows.
    func testAFolderTaskIsOneRow() {
        var album = task("1", .completed, received: 100)
        (album.kind, album.title, album.folderName) = (.folder, "Album", "Album")
        album.entries += task("2", .downloading, received: 50).entries + task("3", .queued).entries
        store.add(album)
        var child = task("2", .downloading)
        child.subtask = Subtask(parent: album.id)
        store.add(child)
        let running = RunningDownloads(store)
        XCTAssertEqual(running.tasks.map(\.title), ["Album"])
        XCTAssertEqual(TaskTotals(running.tasks).fractionCompleted, 0.5)
        XCTAssertEqual(running.waiting, 0)
    }
}
