@testable import DMCore
import DMTestSupport
import XCTest

/// A file that is whole is not thrown away because it cannot get to its place (the disk is full): it is fetched once.
@MainActor
final class KeptFilesTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var server: TestHTTPServer!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("kept-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        server = try TestHTTPServer { .init(body: Data("got:\($0.path)".utf8)) }
        launch()
    }

    override func tearDown() async throws {
        server.stop()
        try? fm.removeItem(at: root)
    }

    private func launch() {
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: 1)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared))
    }

    /// Nothing can be made where the downloads go.
    private func block() throws { try Data().write(to: layout.downloadsRoot) }
    private func unblock() throws { try fm.removeItem(at: layout.downloadsRoot) }
    private var left: [String] { ((try? fm.subpathsOfDirectory(atPath: layout.stagingDir.appendingPathComponent("kept").path)) ?? []).filter { $0.contains("/") } }

    private func add(_ names: String..., called name: String? = nil) -> UUID {
        let task = DownloadTask.made(of: names.map { ResolvedFile(name: name ?? $0, request: TaskRequest(url: URL(string: "\(server.baseURL)/\($0)")!)) }, named: "Some")
        coordinator.add(task)
        return task.id
    }

    private func wait(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), what)
    }

    func testAnotherTryNeedsNoServer() async throws {
        try block()
        let id = add("film.mp4", called: "")
        await wait("it can't get there") { store.task(id)?.state == .failed }
        XCTAssertNotEqual(store.task(id)?.entries[0].error ?? "", "")
        XCTAssertEqual(store.task(id)?.entries[0].receivedBytes, 13)
        XCTAssertEqual(left.count, 1)
        coordinator.resume(id)
        XCTAssertEqual(store.task(id)?.state, .failed, "and still can't")
        XCTAssertEqual(coordinator.runningCount, 0)

        store.saveNow()
        launch()
        XCTAssertEqual(store.task(id)?.state, .failed)
        try unblock()
        coordinator.resume(id)
        let done = try XCTUnwrap(store.task(id)?.entries[0])
        XCTAssertEqual(done.state, .completed)
        XCTAssertEqual(done.savedPath, "Some/film.mp4", "the name it would have had")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("Some/film.mp4"), encoding: .utf8), "got:/film.mp4")
        XCTAssertNil(done.keptName)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(left, [])
    }

    func testThoseWithoutAPlaceHoldNoSlotAndGoWithTheirTask() async throws {
        try block()
        let id = add("a", "b")
        await wait("they can't get there") { store.task(id)?.state == .failed }
        XCTAssertEqual(left.count, 2)
        // One of them never came.
        store.update(id) { ($0.entries[1].state, $0.entries[1].keptName) = (.failed, nil) }
        coordinator.resume(id)
        XCTAssertEqual(store.task(id)?.entries.map(\.state), [.failed, .failed])
        XCTAssertEqual(coordinator.runningCount, 0)
        try unblock()
        coordinator.resume(id)
        await wait("both are there") { store.task(id)?.state == .completed }
        XCTAssertEqual(server.requests.map(\.path).sorted(), ["/a", "/b", "/b"])
        XCTAssertEqual(left, [])

        try fm.removeItem(at: layout.downloadsRoot)
        try block()
        let gone = add("c")
        await wait("it can't get there") { store.task(gone)?.state == .failed }
        XCTAssertEqual(left.count, 1)
        coordinator.delete(gone, deleteFiles: true)
        await wait("nothing is left of it") { left.isEmpty }

        // The app ended before that.
        let old = layout.stagingDir.appendingPathComponent("kept/\(UUID().uuidString)")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: old.appendingPathComponent(UUID().uuidString))
        launch()
        XCTAssertEqual(left, [])
    }
}
