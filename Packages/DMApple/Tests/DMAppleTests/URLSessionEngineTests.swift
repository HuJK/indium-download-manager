import DMCore
@testable import DMApple
import DMTestSupport
import XCTest

/// Serves canned responses for the engine test.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: (Int, Data)] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body) = Self.responses[request.url!.absoluteString] ?? (404, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(body.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class URLSessionEngineTests: XCTestCase {
    @MainActor
    func testDownloadsIntoFolderTask() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"),
                                   supportRoot: root.appendingPathComponent("Support"))
        StubProtocol.responses = [
            "https://stub.test/a.txt": (200, Data("hello".utf8)),
            "https://stub.test/missing": (404, Data("nope".utf8)),
        ]
        let store = TaskStore(fileURL: layout.tasksFile)
        let engine = URLSessionEngine(store: store, layout: layout, identifier: "test", background: false) {
            $0.protocolClasses = [StubProtocol.self]
        }
        let ok = TaskRequest(url: URL(string: "https://stub.test/a.txt")!)
        let bad = TaskRequest(url: URL(string: "https://stub.test/missing")!)
        let task = DownloadTask.made(of: [ResolvedFile(name: "a.txt", path: "sub", request: ok), ResolvedFile(name: "b.txt", request: bad)], named: "Pack")
        store.add(task)
        engine.start(task.id)

        for _ in 0..<100 {
            if let t = store.task(task.id), !t.entries.contains(where: { $0.state == .downloading }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let done = try XCTUnwrap(store.task(task.id))
        XCTAssertEqual(done.entries[0].state, .completed, done.entries[0].error ?? "")
        XCTAssertEqual(done.entries[0].savedPath, "Pack/sub/a.txt")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("Pack/sub/a.txt"), encoding: .utf8), "hello")
        XCTAssertEqual(done.entries[1].state, .failed)
        XCTAssertEqual(done.entries[1].error, "HTTP 404")
        XCTAssertEqual(done.state, .failed)
    }

    /// The files over the limit wait in the app, except the one that plays; when the app goes, the system gets them all.
    @MainActor
    func testLimitsTheFilesOfATask() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try TestHTTPServer { _ in .init(body: Data("0123456789".utf8), stallAfter: 1, stallSeconds: 3) }
        defer { server.stop() }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let store = TaskStore(fileURL: layout.tasksFile)
        let engine = URLSessionEngine(store: store, layout: layout, identifier: "test-limit", background: false) { $0.httpMaximumConnectionsPerHost = 20 }
        engine.limit(files: 2)
        let task = DownloadTask.made(of: (0..<6).map { ResolvedFile(name: "\($0).txt", request: TaskRequest(url: URL(string: "\(server.baseURL)/\($0)")!)) }, named: "Pack")
        store.add(task)
        func asked(_ count: Int) async throws -> Set<String> {
            for _ in 0..<100 where server.requests.count < count { try await Task.sleep(nanoseconds: 10_000_000) }
            try await Task.sleep(nanoseconds: 100_000_000)
            return Set(server.requests.map(\.path))
        }
        engine.start(task.id)
        var paths = try await asked(2)
        XCTAssertEqual(paths, ["/0", "/1"])
        engine.priority(task.id, [WantedFile(entry: task.entries[4].id, path: "4.txt", rank: 1)])
        paths = try await asked(3)
        XCTAssertEqual(paths, ["/0", "/1", "/4"])
        engine.limit(files: 0)
        paths = try await asked(6)
        XCTAssertEqual(paths.count, 6)
        engine.cancel(task.id, deleteFiles: true)
    }
}

/// onStart swaps a placeholder for a link that has expired; onError renews it and continues.
