import DMCore
@testable import DMApple
import DMTestSupport
import XCTest

/// The proxy's background route (plan section 10, the proxy's two routes): a download the background session
/// makes before there is a task. Its head comes first; yes makes it a task's entry without a second
/// request, no gives the whole file back.
@MainActor
final class ProvisionalDownloadTests: XCTestCase {
    var root: URL!
    var layout: StorageLayout!
    var store: TaskStore!
    var engine: URLSessionEngine!
    var server: TestHTTPServer!
    let body = Data((0..<300_000).map { UInt8($0 % 251) })

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("provisional-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        engine = URLSessionEngine(store: store, layout: layout, identifier: "provisional-test", background: false)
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
        XCTAssertFalse(engine.attachments.holds(entry: entryID), "done with the attachment")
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
