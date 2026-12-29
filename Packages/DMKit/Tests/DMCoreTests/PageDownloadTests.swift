@testable import DMCore
import DMTestSupport
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

// The portable engine takes over what a page began, as Apple's does (DMAppleTests has the same cases for that one).
/// Downloads the proxy took from a web view (plan section 10, takeover by the proxy): the body arrives through
/// `AdoptedTransfer`; when it breaks off, a GET goes on with `Range` and a POST asks for the page.
@MainActor
final class PageTakenTests: XCTestCase {
    var root: URL!
    var layout: StorageLayout!
    var store: TaskStore!
    var engine: HTTPDownloadEngine!
    var server: TestHTTPServer!
    let body = Data((0..<200_000).map { UInt8($0 % 251) })

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("adopt-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        engine = HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport())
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
        let paused = await settled(task.id)
        XCTAssertEqual(paused?.state, .paused)
        XCTAssertEqual(paused?.receivedBytes, 50_000)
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
        nonisolated(unsafe) var cancelled = false
        let (task, transfer) = try take(resumable: true)
        transfer.begin(cancel: { [transfer] in cancelled = true; transfer.finish(URLError(.cancelled)) })
        transfer.receive(body.prefix(1000))
        engine.cancel(task.id, deleteFiles: true)
        XCTAssertNil(store.task(task.id))
        XCTAssertTrue(cancelled)
        try await Task.sleep(nanoseconds: 300_000_000)
        let staged = (FileManager.default.enumerator(atPath: layout.stagingDir.path)?.allObjects as? [String]) ?? []
        XCTAssertFalse(staged.contains { $0.hasSuffix(".part") }, "\(staged)")
    }
}

/// The proxy's background route (plan section 10, the proxy's two routes): a download the background session
/// makes before there is a task. Its head comes first; yes makes it a task's entry without a second
/// request, no gives the whole file back.
@MainActor
final class PageRequestTests: XCTestCase {
    var root: URL!
    var layout: StorageLayout!
    var store: TaskStore!
    var engine: HTTPDownloadEngine!
    var server: TestHTTPServer!
    let body = Data((0..<300_000).map { UInt8($0 % 251) })

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("provisional-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        engine = HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport())
        let body = self.body
        server = try TestHTTPServer { request in
            switch request.path {
            case "/slow.bin":
                return .init(headers: [("Content-Disposition", "attachment; filename=\"slow.bin\"")], body: body,
                             stallAfter: 50_000, stallSeconds: 0.8)
            case "/moved":
                return .init(status: 302, headers: [("Location", "/file.bin")])
            case "/missing":
                return .init(status: 404, headers: [("Content-Type", "text/html")], body: Data("<p>no</p>".utf8))
            case "/form":
                return .init(headers: [("Content-Type", "text/plain")], body: Data("got \(request.method) \(String(decoding: request.body, as: UTF8.self))".utf8))
            default:
                return .init(headers: [("Content-Type", "application/zip")], body: body)
            }
        }
    }

    override func tearDown() async throws {
        server?.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func request(_ path: String) -> URLRequest { URLRequest(url: URL(string: server.baseURL + path)!) }

    private func addTask(_ path: String) -> (UUID, UUID) {
        var entry = TaskEntry(name: "", request: TaskRequest(url: URL(string: server.baseURL + path)!))
        entry.state = .downloading
        let task = DownloadTask(title: "x", kind: .file, engine: .http, entries: [entry])
        store.add(task)
        return (task.id, entry.id)
    }

    private func settled(_ id: UUID) async -> TaskEntry? {
        for _ in 0..<200 {
            if let entry = store.task(id)?.entries.first, [.completed, .failed].contains(entry.state) { return entry }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return store.task(id)?.entries.first
    }

    func testNoGivesTheWholeFileBackAfterRedirects() async throws {
        let download = engine.provisional(request("/moved"))
        let head = await download.head()
        XCTAssertEqual(head?.statusCode, 200)
        XCTAssertEqual(head?.url?.path, "/file.bin", "the last URL after the redirect")
        await download.end()
        XCTAssertNil(download.failure)
        let file = try XCTUnwrap(download.takeFile())
        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertNil(download.takeFile(), "taken once")
        try FileManager.default.removeItem(at: file)
    }

    func testAnErrorPageIsTheResponseToGiveBack() async throws {
        let download = engine.provisional(request("/missing"))
        await download.end()
        XCTAssertEqual(download.response?.statusCode, 404)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(download.takeFile())), Data("<p>no</p>".utf8))
    }

    func testAFormIsSentOnce() async throws {
        var form = request("/form")
        form.httpMethod = "POST"
        form.httpBody = Data("a=1&b=2".utf8)
        form.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let download = engine.provisional(form)
        await download.end()
        XCTAssertEqual(String(decoding: try Data(contentsOf: try XCTUnwrap(download.takeFile())), as: UTF8.self), "got POST a=1&b=2")
        XCTAssertEqual(server.requests.count, 1)
    }

    func testYesWhileItRunsMakesItTheEntryWithoutASecondRequest() async throws {
        let download = engine.provisional(request("/slow.bin"))
        let head = await download.head()
        XCTAssertEqual(head?.value(forHTTPHeaderField: "Content-Disposition"), "attachment; filename=\"slow.bin\"")
        XCTAssertFalse(download.ended, "the server stalls after the first bytes")
        let (taskID, entryID) = addTask("/slow.bin")
        engine.attach(download, taskID: taskID, entryID: entryID)
        // The coordinator may start the entry: the running download is its own already.
        engine.start(taskID)
        // Moved, not copied: whoever had it before cannot stop it or take its file any more.
        download.cancel()
        XCTAssertNil(download.takeFile())
        let entry = await settled(taskID)
        XCTAssertEqual(entry?.state, .completed, entry?.error ?? "")
        XCTAssertEqual(entry?.name, "slow.bin")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(entry?.savedPath))), body)
        XCTAssertEqual(server.requests.count, 1)
    }

    func testPausedAfterTheYesItGoesOnWithRange() async throws {
        server.stop()
        let body = self.body
        server = try TestHTTPServer { request in
            if let range = request.headers["range"], let start = Int(range.dropFirst("bytes=".count).split(separator: "-").first ?? "") {
                return .init(status: 206, headers: [("Content-Range", "bytes \(start)-\(body.count - 1)/\(body.count)"), ("ETag", "\"v1\"")], body: body.subdata(in: start..<body.count))
            }
            return .init(headers: [("ETag", "\"v1\"")], body: body, stallAfter: 50_000, stallSeconds: 3)
        }
        let download = engine.provisional(request("/slow.bin"))
        _ = await download.head()
        try await Task.sleep(nanoseconds: 300_000_000)
        let (taskID, entryID) = addTask("/slow.bin")
        engine.attach(download, taskID: taskID, entryID: entryID)
        engine.pause(taskID)
        XCTAssertEqual(store.task(taskID)?.entries.first?.state, .paused)
        engine.start(taskID)
        let entry = await settled(taskID)
        XCTAssertEqual(entry?.state, .completed, entry?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(entry?.savedPath))), body)
        XCTAssertEqual(server.requests.map { $0.headers["range"] }, [nil, "bytes=50000-"])
    }

    func testYesAfterTheEndPlacesTheFile() async throws {
        let download = engine.provisional(request("/file.bin"))
        await download.end()
        let (taskID, entryID) = addTask("/file.bin")
        engine.attach(download, taskID: taskID, entryID: entryID)
        let entry = await settled(taskID)
        XCTAssertEqual(entry?.state, .completed, entry?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(try XCTUnwrap(entry?.savedPath))), body)
        XCTAssertEqual(server.requests.count, 1)
    }

    func testCancelStopsAndDeletes() async throws {
        let download = engine.provisional(request("/slow.bin"))
        _ = await download.head()
        download.cancel()
        await download.end()
        XCTAssertNotNil(download.failure)
        XCTAssertNil(download.takeFile())
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let staged = (try? FileManager.default.contentsOfDirectory(atPath: layout.stagingDir.path)) ?? []
        XCTAssertTrue(staged.isEmpty, "\(staged)")
    }
}
