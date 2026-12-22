import DMCore
@testable import DMApple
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
        let task = DownloadTask.from(
            ResolvedResource(name: "Pack", files: [ResolvedFile(name: "a.txt", path: "sub", request: ok),
                                                   ResolvedFile(name: "b.txt", request: bad)]),
            engine: .http, source: TaskSource(), fallbackTitle: "x")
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

    /// Downloads started before an update name the task they had then. When the saved tasks are
    /// converted (a folder task split into a group), they must still land in the new tasks.
}

/// onStart swaps a placeholder for a link that has expired; onError renews it and continues.
