@testable import DMCore
@testable import DMApple
import DMTestSupport
import XCTest

/// Downloads the proxy took from a web view (plan section 10, takeover by the proxy): the body arrives through
/// `AdoptedTransfer`; when it breaks off, a GET goes on with `Range` and a POST asks for the page.
@MainActor
final class AdoptedTransferTests: XCTestCase {
    var root: URL!
    var layout: StorageLayout!
    var store: TaskStore!
    var engine: URLSessionEngine!
    var server: TestHTTPServer!
    let body = Data((0..<200_000).map { UInt8($0 % 251) })

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("adopt-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        engine = URLSessionEngine(store: store, layout: layout, identifier: "adopt-test", background: false)
        let body = self.body
        server = try TestHTTPServer { request in
            if let range = request.headers["range"], let start = Int(range.dropFirst("bytes=".count).split(separator: "-").first ?? "") {
                guard request.headers["if-range"] == "\"v1\"" else { return .init(body: body) }
                return .init(status: 206, headers: [("Content-Range", "bytes \(start)-\(body.count - 1)/\(body.count)")],
                             body: body.subdata(in: start..<body.count))
            }
            return .init(headers: [("ETag", "\"v1\"")], body: body)
        }
    }

    override func tearDown() async throws {
        server?.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func take(method: String = "GET", resumable: Bool) throws -> (DownloadTask, AdoptedTransfer) {
        var request = TaskRequest(url: URL(string: server.baseURL + "/file.bin")!)
        request.method = method
        var entry = TaskEntry(name: "file.bin", request: request)
        entry.state = .downloading
        let task = DownloadTask(title: "file.bin", kind: .file, engine: .http, entries: [entry])
        store.add(task)
        let transfer = try engine.adopt(taskID: task.id, entryID: entry.id, resumable: resumable, validator: resumable ? "\"v1\"" : nil)
        transfer.begin(cancel: {})
        return (task, transfer)
    }

    private func settled(_ id: UUID) async -> TaskEntry? {
        for _ in 0..<200 {
            if let entry = store.task(id)?.entries.first, [.completed, .failed, .paused].contains(entry.state) { return entry }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return store.task(id)?.entries.first
    }

    func testATakenBodyIsPlaced() async throws {
        let (task, transfer) = try take(resumable: true)
        transfer.receive(body.prefix(70_000))
        transfer.receive(body.suffix(from: 70_000))
        transfer.finish(nil)
        let entry = await settled(task.id)
        XCTAssertEqual(entry?.state, .completed, entry?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(entry?.savedPath))), body)
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testABrokenOffGetGoesOnWithRange() async throws {
        let (task, transfer) = try take(resumable: true)
        transfer.receive(body.prefix(70_000))
        transfer.finish(URLError(.networkConnectionLost))
        let entry = await settled(task.id)
        XCTAssertEqual(entry?.state, .completed, entry?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(entry?.savedPath))), body)
        XCTAssertEqual(server.requests.map { $0.headers["range"] }, ["bytes=70000-"])
        XCTAssertEqual(server.requests.first?.headers["if-range"], "\"v1\"")
    }

    func testAPausedTakeResumesWithRange() async throws {
        let (task, transfer) = try take(resumable: true)
        // Like the proxy: stopping its connection ends the transfer with an error.
        transfer.begin(cancel: { [transfer] in transfer.finish(URLError(.cancelled)) })
        transfer.receive(body.prefix(50_000))
        engine.pause(task.id)
        XCTAssertEqual(store.task(task.id)?.state, .paused, "at once")
        // How much there is of it is known when the transfer has ended.
        for _ in 0..<200 where store.task(task.id)?.receivedBytes != 50_000 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(store.task(task.id)?.receivedBytes, 50_000)
        engine.start(task.id)
        let entry = await settled(task.id)
        XCTAssertEqual(entry?.state, .completed, entry?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(entry?.savedPath))), body)
        XCTAssertEqual(server.requests.map { $0.headers["range"] }, ["bytes=50000-"])
    }

    private struct Full: LocalizedError { var errorDescription: String? { "The disk is full" } }

    /// What is missing in the middle must not pass for a whole file.
    func testATakeThatFindsTheDiskFullFails() async throws {
        let (task, transfer) = try take(resumable: true)
        let stopped = expectation(description: "the transfer is stopped")
        transfer.begin(cancel: { stopped.fulfill() })
        transfer.receive(body.prefix(70_000))
        transfer.write = { _, _ in throw Full() }
        transfer.receive(body.subdata(in: 70_000..<100_000))
        transfer.write = { try $0.write(contentsOf: $1) }
        transfer.receive(body.suffix(from: 100_000))
        await fulfillment(of: [stopped], timeout: 5)
        transfer.finish(nil)
        let failed = await settled(task.id)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertEqual(failed?.error, "The disk is full")
        XCTAssertTrue(server.requests.isEmpty)
        // There is room again: it goes on where the file ends.
        store.update(task.id) { $0.goOn() }
        engine.start(task.id)
        let entry = await settled(task.id)
        XCTAssertEqual(entry?.state, .completed, entry?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(entry?.savedPath))), body)
        XCTAssertEqual(server.requests.map { $0.headers["range"] }, ["bytes=70000-"])
    }

    func testABrokenOffPostAsksForThePage() async throws {
        let (task, transfer) = try take(method: "POST", resumable: false)
        transfer.receive(body.prefix(1000))
        transfer.finish(URLError(.networkConnectionLost))
        let entry = await settled(task.id)
        XCTAssertEqual(entry?.state, .failed)
        XCTAssertTrue(entry?.error?.contains("Go back to the page and download again") == true, entry?.error ?? "")
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testDeletingATakeEndsItAndDropsThePartial() async throws {
        var cancelled = false
        let (task, transfer) = try take(resumable: true)
        transfer.begin(cancel: { cancelled = true })
        transfer.receive(body.prefix(1000))
        engine.cancel(task.id, deleteFiles: true)
        XCTAssertNil(store.task(task.id))
        XCTAssertTrue(cancelled)
        let staged = try FileManager.default.contentsOfDirectory(atPath: layout.stagingDir.path)
        XCTAssertFalse(staged.contains { $0.hasSuffix(".partial") }, "\(staged)")
    }
}
