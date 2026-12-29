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
            if let t = store.task(task.id), !t.entries.contains(where: { [.queued, .downloading].contains($0.state) }) { break }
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

    // MARK: Paused is paused, whenever the app ends

    private static let body = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

    /// A server that has all day, and gives parts.
    @MainActor
    private func slowly(_ work: (TestHTTPServer, TaskStore, StorageLayout, DownloadTask) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try TestHTTPServer { request in
            var from = 0
            if let range = request.headers["range"] ?? request.headers["Range"], let first = range.split(separator: "=").last?.split(separator: "-").first { from = Int(first) ?? 0 }
            var headers = [("ETag", "\"one\""), ("Accept-Ranges", "bytes"), ("Last-Modified", "Tue, 29 Dec 2026 10:00:00 GMT")]
            if from > 0 { headers.append(("Content-Range", "bytes \(from)-\(Self.body.count - 1)/\(Self.body.count)")) }
            var response = TestHTTPServer.Reply(status: from > 0 ? 206 : 200, headers: headers, body: Self.body.dropFirst(from))
            response.rate = 300_000
            return response
        }
        defer { server.stop() }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let task = DownloadTask.made(of: [ResolvedFile(name: "a.bin", request: TaskRequest(url: URL(string: "\(server.baseURL)/a.bin")!))], named: "a.bin")
        try await work(server, TaskStore(fileURL: layout.tasksFile), layout, task)
    }

    @MainActor
    private func until(_ what: String, _ seconds: Double = 10, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("not in time: \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    func testPausedIsPausedAtOnceAndGoesOnWhenAsked() async throws {
        try await slowly { server, store, layout, task in
            let engine = URLSessionEngine(store: store, layout: layout, identifier: "test-pause", background: false) { _ in }
            store.add(task)
            engine.start(task.id)
            try await until("some of it") { store.task(task.id)!.receivedBytes > 50_000 }
            engine.pause(task.id)
            XCTAssertEqual(store.task(task.id)?.state, .paused, "the app may end right now")
            // Before its download has ended.
            engine.start(task.id)
            XCTAssertEqual(store.task(task.id)?.state, .queued)
            // Its last word comes late, and is not the one that was asked for now.
            let late = URLSession.shared.downloadTask(with: task.entries[0].request.url)
            late.taskDescription = "\(task.id.uuidString)|\(task.entries[0].id.uuidString)"
            engine.urlSession(engine.session, downloadTask: late, didWriteData: 1, totalBytesWritten: 60_000, totalBytesExpectedToWrite: 600_000)
            try await Task.sleep(nanoseconds: 1_000_000)
            engine.pause(task.id)
            engine.start(task.id)
            engine.urlSession(engine.session, downloadTask: late, didWriteData: 1, totalBytesWritten: 60_000, totalBytesExpectedToWrite: 600_000)
            try await until("all of it") { store.task(task.id)?.state == .completed || store.task(task.id)?.state == .failed }
            let done = try XCTUnwrap(store.task(task.id)?.entries[0])
            XCTAssertEqual(done.state, .completed, done.error ?? "")
            XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(done.savedPath!)), Self.body)
            XCTAssertEqual(server.requests.count, 2, "once from the start, once for the rest")
            engine.pause(task.id)
            XCTAssertEqual(store.task(task.id)?.state, .completed)
        }
    }

    /// The states of tasks before the app ended, and what is asked for after the next launch.
    @MainActor
    func testALaunchAsksOnlyForWhatWasAtWork() async throws {
        try await slowly { server, store, layout, _ in
            @MainActor func make(_ state: TaskState, waits: Bool = false) {
                let name = waits ? "waits" : state.rawValue
                var one = DownloadTask.made(of: [ResolvedFile(name: name, request: TaskRequest(url: URL(string: "\(server.baseURL)/\(name)")!))], named: name)
                one.entries[0].state = state
                if waits { one.queuedAt = Date() }
                store.add(one)
            }
            [TaskState.downloading, .paused, .failed, .needsUser, .completed].forEach { make($0) }
            make(.queued, waits: true)
            let engine = URLSessionEngine(store: store, layout: layout, identifier: "test-launch", background: false) { _ in }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(server.requests.count, 0, "nothing by itself")
            let coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: 1)
            coordinator.register(engine)
            try await until("the one") { !server.requests.isEmpty }
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertEqual(server.requests.map(\.path), ["/downloading"])
            XCTAssertEqual(store.tasks.reversed().map(\.state), [.downloading, .paused, .failed, .needsUser, .completed, .queued])
            store.tasks.forEach { engine.cancel($0.id, deleteFiles: true) }
        }
    }

    /// The system went on with downloads while there was no app. The one that is started again is the same one; the others stop, and go on from
    /// there when it is their turn.
    @MainActor
    func testWhatTheSystemWentOnWithWaitsItsTurn() async throws {
        try await slowly { server, store, layout, task in
            let engine = URLSessionEngine(store: store, layout: layout, identifier: "test-join", background: false) { _ in }
            var tasks = [task, DownloadTask.made(of: [ResolvedFile(name: "b.bin", request: TaskRequest(url: URL(string: "\(server.baseURL)/b.bin")!))], named: "b.bin")]
            for i in tasks.indices {
                tasks[i].entries[0].state = .downloading
                store.add(tasks[i])
                let download = engine.session.downloadTask(with: tasks[i].entries[0].request.url)
                download.taskDescription = "\(tasks[i].id.uuidString)|\(tasks[i].entries[0].id.uuidString)"
                download.resume()
            }
            try await until("both are under way") { tasks.allSatisfy { store.task($0.id)!.receivedBytes > 100_000 } }
            // As after a launch, when they are there before the engine is.
            engine.join()
            try await Task.sleep(nanoseconds: 100_000_000)
            let coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: 1)
            coordinator.register(engine)
            coordinator.pumpQueue()
            engine.join()
            try await until("one waits") { store.tasks.filter { $0.isWaitingInQueue }.count == 1 }
            try await until("both are here", 20) { store.tasks.allSatisfy { $0.state == .completed } }
            XCTAssertEqual(server.requests.count, 3, "the second was asked for once more, for the rest: \(server.requests.map { "\($0.path) \($0.headers["range"] ?? "-")" })")
            for one in store.tasks { XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(one.entries[0].savedPath!)), Self.body) }
        }
    }

    /// The user closed the app from the switcher: the system ends its downloads, and says so after the next launch.
    @MainActor
    func testWhatWentWithTheAppTriesAgain() async throws {
        try await slowly { server, store, layout, task in
            let engine = URLSessionEngine(store: store, layout: layout, identifier: "test-quit", background: false) { _ in }
            try await Task.sleep(nanoseconds: 100_000_000)
            var tasks = [task, DownloadTask.made(of: [ResolvedFile(name: "b.bin", request: TaskRequest(url: URL(string: "\(server.baseURL)/b.bin")!))], named: "b.bin")]
            (tasks[0].entries[0].state, tasks[1].entries[0].state) = (.downloading, .paused)
            tasks.forEach { store.add($0) }
            for one in tasks {
                let ended = engine.session.downloadTask(with: one.entries[0].request.url)
                ended.taskDescription = "\(one.id.uuidString)|\(one.entries[0].id.uuidString)"
                let why = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: [NSURLErrorBackgroundTaskCancelledReasonKey: NSURLErrorCancelledReasonUserForceQuitApplication])
                engine.urlSession(engine.session, task: ended, didCompleteWithError: why)
            }
            try await until("it tries again") { store.task(tasks[0].id)?.state == .completed }
            XCTAssertEqual(server.requests.map(\.path), ["/a.bin"])
            XCTAssertEqual(store.task(tasks[1].id)?.state, .paused, "and what was paused stays so")
        }
    }
}

/// onStart swaps a placeholder for a link that has expired; onError renews it and continues.
