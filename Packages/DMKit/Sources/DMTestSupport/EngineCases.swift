import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Shared cases for `HTTPDownloadEngine`: DMCore's tests run them over URLSessionTransport, DMCurl's
/// over CurlTransport.
@MainActor
public struct EngineCases {
    let transport: any HTTPTransport

    public init(transport: any HTTPTransport) {
        self.transport = transport
    }

    public nonisolated static let payload = Data((0..<400_000).map { UInt8(($0 * 7) % 251) })
    /// Bytes a stalled first response sends before it stops.
    nonisolated static let stallAfter = 100_000

    public func downloadsFilesAndReportsHTTPErrors() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        let task = DownloadTask.from(
            ResolvedResource(name: "Pack", files: [ResolvedFile(name: "a.bin", path: "sub", request: f.request("/file")),
                                                   ResolvedFile(name: "b.txt", request: f.request("/missing"))]),
            engine: .http, source: TaskSource(), fallbackTitle: "x")
        f.store.add(task)
        f.engine.start(task.id)
        try await f.waitUntil("both entries end") { $0.task(task.id)?.entries.allSatisfy { $0.state != .downloading } == true }
        let done = try f.task(task.id)
        try expectEqual(done.entries[0].state, .completed, done.entries[0].error ?? "")
        try expectEqual(done.entries[0].savedPath, "Pack/sub/a.bin")
        try expectEqual(done.entries[0].receivedBytes, Int64(Self.payload.count))
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("Pack/sub/a.bin")), Self.payload)
        try expectEqual(done.entries[1].state, .failed)
        try expectEqual(done.entries[1].error, "HTTP 404")
    }

    /// A folder task takes more files after it finished and goes on with them (plan section 7); a
    /// one-file task does not take any.
    public func addsFilesToAFolderTask() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        let coordinator = TaskCoordinator(store: f.store, layout: f.layout)
        coordinator.register(f.engine)
        let task = DownloadTask.from(ResolvedResource(name: "Feed", files: [ResolvedFile(name: "1.bin", request: f.request("/file"))]),
                                     engine: .http, source: TaskSource(), fallbackTitle: "x")
        coordinator.add(task)
        try await f.waitUntil("the first file ends") { $0.task(task.id)?.state == .completed }
        let added = try coordinator.addFiles([ResolvedFile(name: "2.bin", path: "../../new", request: f.request("/file"))], to: task.id)
        try expectEqual(added.count, 1)
        try expectEqual(try f.task(task.id).state != .completed, true, "the task goes on")
        try await f.waitUntil("the added file ends") { $0.task(task.id)?.state == .completed }
        let done = try f.task(task.id)
        try expectEqual(done.entries.map(\.savedPath), ["Feed/1.bin", "Feed/new/2.bin"])
        try expectEqual(done.descriptor?.requests.count, 2)

        let single = DownloadTask(title: "one", kind: .file, engine: .http, entries: [TaskEntry(name: "a", request: f.request("/file"))])
        f.store.add(single)
        do {
            try coordinator.addFiles([ResolvedFile(name: "b", request: f.request("/file"))], to: single.id)
            throw CaseFailure("a one-file task took a file")
        } catch let error as TaskUpdateError {
            try expectEqual(error, .notFolder)
        }
    }

    public func followsRedirectsAndUsesTheSuggestedName() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        let task = DownloadTask(title: "link", kind: .file, engine: .http,
                                entries: [TaskEntry(name: "", request: f.request("/redirect"))])
        f.store.add(task)
        f.engine.start(task.id)
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state != .downloading }
        let done = try f.task(task.id)
        try expectEqual(done.state, .completed, done.entries[0].error ?? "")
        try expectEqual(done.entries[0].savedPath, "named.bin")
        try expectEqual(f.server.requests.map(\.path), ["/redirect", "/named"])
    }

    public func pausesAndResumesWithRange() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        f.files.stallFirst = true
        let task = try await f.startStalled()
        let entryID = task.entries[0].id

        f.engine.pause(task.id)
        try expectEqual(try f.task(task.id).entries[0].state, .paused)
        try await f.waitUntil("the stopped download closes its file") { _ in f.partialSize(entryID) == Int64(Self.stallAfter) }
        try expectEqual(FileManager.default.fileExists(atPath: f.layout.resumeDataFile(for: entryID).path), true)

        f.engine.start(task.id)
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state != .downloading }
        let done = try f.task(task.id)
        try expectEqual(done.state, .completed, done.entries[0].error ?? "")
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("r.bin")), Self.payload)
        guard let last = f.server.requests.last else { throw CaseFailure("no request") }
        try expectEqual(last.headers["range"], "bytes=\(Self.stallAfter)-")
        try expectEqual(last.headers["if-range"], "\"v1\"")
        try expectEqual(FileManager.default.fileExists(atPath: f.layout.resumeDataFile(for: entryID).path), false)
    }

    public func changedFileStartsOver() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        f.files.stallFirst = true
        let task = try await f.startStalled()
        f.engine.pause(task.id)
        try await f.waitUntil("the stopped download closes its file") { _ in f.partialSize(task.entries[0].id) == Int64(Self.stallAfter) }

        f.files.etag = "\"v2\"" // If-Range no longer matches: the server sends the whole file
        f.engine.start(task.id)
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state != .downloading }
        let done = try f.task(task.id)
        try expectEqual(done.state, .completed, done.entries[0].error ?? "")
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("r.bin")), Self.payload)
        try expectEqual(f.server.requests.last?.headers["if-range"], "\"v1\"")
    }

    public func serverWithoutValidatorStartsOver() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        f.files.stallFirst = true
        f.files.validator = false
        let task = try await f.startStalled()
        let entryID = task.entries[0].id
        f.engine.pause(task.id)
        try await f.waitUntil("the stopped download closes its file") { _ in f.partialSize(entryID) == Int64(Self.stallAfter) }
        try expectEqual(FileManager.default.fileExists(atPath: f.layout.resumeDataFile(for: entryID).path), false)

        f.engine.start(task.id)
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state != .downloading }
        try expectEqual(try f.task(task.id).state, .completed)
        try expectNil(f.server.requests.last?.headers["range"])
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("r.bin")), Self.payload)
    }

    /// The process ended mid-download: the entry is still "downloading", with a partial file and a
    /// resume record. A new engine continues it.
    public func resumesAfterARestart() async throws {
        let f = try Fixture(transport: transport, startEngine: false)
        defer { f.close() }
        var entry = TaskEntry(name: "r.bin", request: f.request("/file"))
        entry.state = .downloading
        let task = DownloadTask(title: "r.bin", kind: .file, engine: .http, entries: [entry])
        f.store.add(task)
        try FileManager.default.createDirectory(at: f.layout.stagingDir, withIntermediateDirectories: true)
        try Self.payload.prefix(150_000).write(to: f.layout.stagingDir.appendingPathComponent("\(entry.id.uuidString).part"))
        try FileManager.default.createDirectory(at: f.layout.resumeDataDir, withIntermediateDirectories: true)
        let record: [String: String] = ["url": entry.request.url.absoluteString, "method": "GET", "validator": "\"v1\""]
        try JSONSerialization.data(withJSONObject: record).write(to: f.layout.resumeDataFile(for: entry.id))

        _ = f.engine
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state == .completed || $0.task(task.id)?.state == .failed }
        try expectEqual(try f.task(task.id).state, .completed, try f.task(task.id).entries[0].error ?? "")
        try expectEqual(f.server.requests.map { $0.headers["range"] ?? "-" }, ["bytes=150000-"])
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("r.bin")), Self.payload)
    }

    public func cancelRemovesPartialFiles() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        f.files.stallFirst = true
        let task = try await f.startStalled()
        let entryID = task.entries[0].id
        f.engine.cancel(task.id, deleteFiles: true)
        try expectNil(f.store.task(task.id))
        try await f.waitUntil("the partial file is removed") { _ in
            f.partialSize(entryID) == nil
                && !FileManager.default.fileExists(atPath: f.layout.resumeDataFile(for: entryID).path)
        }
    }

    public func limitsConnectionsPerHost() async throws {
        let f = try Fixture(transport: transport, maxConnectionsPerHost: 2)
        defer { f.close() }
        let files = (0..<5).map { ResolvedFile(name: "s\($0).txt", request: f.request("/slow?n=\($0)")) }
        let task = DownloadTask.from(ResolvedResource(name: "Slow", files: files), engine: .http,
                                     source: TaskSource(), fallbackTitle: "x")
        f.store.add(task)
        f.engine.start(task.id)
        try expectEqual(try f.task(task.id).entries.map(\.state), Array(repeating: .downloading, count: 5))
        try await f.waitUntil("two requests arrive") { _ in f.server.requests.count >= 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        try expectEqual(f.server.requests.count, 2, "the other three wait for a free slot")
        try await f.waitUntil("all entries end", seconds: 15) { $0.task(task.id)?.state != .downloading }
        try expectEqual(try f.task(task.id).state, .completed)
        try expectEqual(f.server.requests.count, 5)
    }

    /// A `blob:` URL is made by a plugin runtime (its own engine produces the file); the HTTP engine
    /// fails it without a request.
    /// A plugin's download that sends its login cookies and is refused waits for a new login
    /// instead of failing, and starts again from nothing once resumed.
    public func refusedLoginWaitsForTheUser() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        var member = f.request("/member")
        member.cookies = TaskRequest.jar
        var plain = f.request("/member")
        plain.headers["X-Entry"] = "plain"
        let task = DownloadTask(title: "member", kind: .folder, engine: .http, source: TaskSource(pluginID: "local/member"),
                                folderName: "member",
                                entries: [TaskEntry(name: "m.bin", request: member), TaskEntry(name: "p.bin", request: plain)])
        f.store.add(task)
        f.engine.start(task.id)
        try await f.waitUntil("both entries end") { $0.task(task.id)?.entries.allSatisfy { $0.state != .downloading } == true }
        var done = try f.task(task.id)
        try expectEqual(done.needsLogin, "")
        try expectEqual(done.entries[0].state, .needsUser)
        try expectEqual(done.entries[0].receivedBytes, 0)
        try expectEqual(done.entries[0].error?.contains("403") == true, true, done.entries[0].error ?? "")
        // Without the login cookies the same refusal is a plain failure.
        try expectEqual(done.entries[1].state, .failed)
        try expectEqual(done.entries[1].error, "HTTP 403")

        // Signed in again: the coordinator clears the flag and starts the task; the engine sends the
        // new cookies (here written into the request).
        f.store.update(task.id) { $0.needsLogin = nil }
        f.store.updateEntry(task: task.id, entry: task.entries[0].id) { $0.request.headers["Cookie"] = "sid=ok" }
        f.engine.start(task.id)
        try await f.waitUntil("the member entry ends") { $0.task(task.id)?.entries[0].state != .downloading && $0.task(task.id)?.entries[0].state != .needsUser }
        done = try f.task(task.id)
        try expectEqual(done.entries[0].state, .completed, done.entries[0].error ?? "")
    }

    public func blobEntriesFail() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        let blob = TaskRequest(url: URL(string: "blob:gopeed/a.mp4")!)
        let task = DownloadTask(title: "a.mp4", kind: .file, engine: .http, entries: [TaskEntry(name: "a.mp4", request: blob)])
        f.store.add(task)
        f.engine.start(task.id)
        try expectEqual(try f.task(task.id).entries[0].state, .failed)
        try expectEqual(f.server.requests.count, 0)
    }
}

/// The server side: files with ETags and Range support.
final class Files: @unchecked Sendable {
    private let lock = NSLock()
    private var _etag = "\"v1\""
    private var _validator = true
    private var _stallFirst = false

    var etag: String {
        get { lock.withLock { _etag } }
        set { lock.withLock { _etag = newValue } }
    }
    /// Send an ETag at all.
    var validator: Bool {
        get { lock.withLock { _validator } }
        set { lock.withLock { _validator = newValue } }
    }
    /// The next full response (no Range) stops after `EngineCases.stallAfter` bytes (for 30 s).
    var stallFirst: Bool {
        get { lock.withLock { _stallFirst } }
        set { lock.withLock { _stallFirst = newValue } }
    }

    private func takeStall() -> Bool {
        lock.withLock {
            defer { _stallFirst = false }
            return _stallFirst
        }
    }

    func reply(_ request: TestHTTPServer.Request) -> TestHTTPServer.Reply {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        switch path {
        case "/file":
            let payload = EngineCases.payload
            let etag = self.etag
            var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
            if validator { headers.append(("ETag", etag)) }
            if let range = request.headers["range"], range.hasPrefix("bytes="), request.headers["if-range"] == etag,
               let start = Int(range.dropFirst(6).split(separator: "-").first ?? ""), start < payload.count {
                headers.append(("Content-Range", "bytes \(start)-\(payload.count - 1)/\(payload.count)"))
                return .init(status: 206, headers: headers, body: payload.subdata(in: start..<payload.count))
            }
            if request.headers["range"] == nil, takeStall() {
                return .init(headers: headers, body: payload, stallAfter: EngineCases.stallAfter, stallSeconds: 30)
            }
            return .init(headers: headers, body: payload)
        case "/member":
            if request.headers["cookie"] == "sid=ok" { return .init(body: Data("member file".utf8)) }
            return .init(status: 403, body: Data("forbidden".utf8))
        case "/missing":
            return .init(status: 404, body: Data("nope".utf8))
        case "/redirect":
            return .init(status: 302, headers: [("Location", "/named")])
        case "/named":
            return .init(headers: [("Content-Disposition", #"attachment; filename="named.bin""#)], body: Data("named".utf8))
        case "/slow":
            return .init(body: Data("slow body".utf8), stallAfter: 1, stallSeconds: 0.6)
        default:
            return .init(status: 500)
        }
    }
}

@MainActor
final class Fixture {
    let root: URL
    let layout: StorageLayout
    let store: TaskStore
    let files = Files()
    let server: TestHTTPServer
    let transport: any HTTPTransport
    let maxConnectionsPerHost: Int
    lazy var engine = HTTPDownloadEngine(store: store, layout: layout, transport: transport,
                                         maxConnectionsPerHost: maxConnectionsPerHost, timeout: 10)

    init(transport: any HTTPTransport, maxConnectionsPerHost: Int = 4, startEngine: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        let files = self.files
        server = try TestHTTPServer { files.reply($0) }
        self.transport = transport
        self.maxConnectionsPerHost = maxConnectionsPerHost
        if startEngine { _ = engine }
    }

    func close() {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    func request(_ path: String) -> TaskRequest {
        TaskRequest(url: URL(string: server.baseURL + path)!)
    }

    func task(_ id: UUID) throws -> DownloadTask {
        guard let task = store.task(id) else { throw CaseFailure("task \(id) is gone") }
        return task
    }

    func partialSize(_ entryID: UUID) -> Int64? {
        let file = layout.stagingDir.appendingPathComponent("\(entryID.uuidString).part")
        return (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
    }

    /// Starts a one-file task on `/file` and waits until the stalled response has delivered its first part.
    func startStalled() async throws -> DownloadTask {
        let task = DownloadTask(title: "r.bin", kind: .file, engine: .http,
                                entries: [TaskEntry(name: "r.bin", request: request("/file"))])
        store.add(task)
        engine.start(task.id)
        try await waitUntil("the first part arrives") {
            $0.task(task.id)?.entries[0].receivedBytes == Int64(EngineCases.stallAfter)
        }
        return task
    }

    func waitUntil(_ what: String, seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line,
                   _ condition: (TaskStore) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(store) {
            if Date() > deadline { throw CaseFailure("timed out waiting until \(what)", file: file, line: line) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
