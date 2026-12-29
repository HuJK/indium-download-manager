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
        let task = DownloadTask.made(of: [ResolvedFile(name: "a.bin", path: "sub", request: f.request("/file")),
                                          ResolvedFile(name: "b.txt", request: f.request("/missing"))], named: "Pack")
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
        let task = DownloadTask.made(of: [ResolvedFile(name: "1.bin", request: f.request("/file"))], named: "Feed")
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
        // (It is written anew then, and where a rename takes more than one step it is not there for a moment.)
        try await f.waitUntil("what the next start needs is there") { _ in FileManager.default.fileExists(atPath: f.layout.resumeDataFile(for: entryID).path) }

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

    /// The app leaves and comes back: the download goes on where it was.
    public func stopsWithTheApp() async throws {
        let f = try Fixture(transport: transport, stopsWithTheApp: true)
        defer { f.close() }
        f.files.stallFirst = true
        let task = try await f.startStalled()
        let coordinator = TaskCoordinator(store: f.store, layout: f.layout)
        f.store.update(task.id) { $0.queuedAt = nil }
        coordinator.register(f.engine)
        coordinator.appDidEnterBackground()
        try expectEqual(try f.task(task.id).entries[0].state, .needsForeground)
        try await f.waitUntil("the stopped download closes its file") { _ in f.partialSize(task.entries[0].id) == Int64(Self.stallAfter) }
        coordinator.appWillEnterForeground()
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state != .downloading }
        try expectEqual(try f.task(task.id).state, .completed)
        try expectEqual(f.server.requests.last?.headers["range"], "bytes=\(Self.stallAfter)-")
    }

    /// Somebody plays a file while it downloads.
    public func readsWhatIsPlayed() async throws {
        // The one that is stuck is to stay so, also where all of this takes long.
        let f = try Fixture(transport: transport, timeout: 60)
        defer { f.close() }
        let coordinator = TaskCoordinator(store: f.store, layout: f.layout)
        coordinator.register(f.engine)
        f.files.stallFirst = true
        let task = try await f.startStalled()
        let file = ArrivingFile(coordinator, task: task.id, entry: task.entries[0].id)
        coordinator.want([(task.id, task.entries[0].id)])
        try await f.waitUntil("the first bytes are written") { _ in f.partialSize(task.entries[0].id) == Int64(Self.stallAfter) }
        let size = try await file.size(), begun = Date()
        try expectEqual(size, Int64(Self.payload.count))
        for start in [0, 350_000] {
            let reader = file.reader(from: Int64(start)), wanted = start == 0 ? Self.stallAfter : Self.payload.count
            var got = Data()
            while got.count < wanted - start, let more = try await reader.next() { got += more }
            try expectEqual(got.prefix(wanted - start) == Self.payload[start..<wanted], true, "from \(start)")
            reader.close()
        }
        try expectEqual(f.server.requests.last?.headers["range"], "bytes=350000-")
        try expectEqual(try f.task(task.id).entries[0].receivedBytes, Int64(Self.stallAfter), "the download itself goes on as it was")
        try expectEqual(try f.task(task.id).state, .downloading, "stuck, not given up")
        try expectEqual(Date().timeIntervalSince(begun) < 20, true, "it does not wait for a download that is stuck")
    }

    /// The connection brings nothing more when somebody wants another place: it is given up for one that does.
    public func leavesAConnectionThatIsStuck() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        f.files.rate = nil
        f.files.stallFirst = true
        let coordinator = TaskCoordinator(store: f.store, layout: f.layout)
        coordinator.register(f.engine)
        let (task, entry) = try await f.startFilm(), begun = Date()
        coordinator.want([(task, entry)])
        let reader = ArrivingFile(coordinator, task: task, entry: entry).reader(from: 5 << 20)
        var got = Data()
        while got.count < 1 << 20, let more = try await reader.next() { got += more }
        reader.close()
        try expectEqual(got == Files.film[(5 << 20)...], true)
        try expectEqual(Date().timeIntervalSince(begun) < 20, true, "it does not wait for it")
        try await f.waitUntil("all is there") { $0.task(task)?.state != .downloading }
        try expectEqual(try f.task(task).state, .completed, try f.task(task).entries[0].error ?? "")
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("film.bin")) == Files.film, true)
        try expectEqual(f.server.requests.count, 3, "there, and back for the rest: nobody asked a second time for the same")
    }

    /// The user drags to a place far ahead, and then to one before that: each comes first, everything comes in the end, and
    /// nothing twice.
    public func fetchesWhatIsWantedFirst() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        let (task, entry) = try await f.startFilm()
        func want(_ from: Int) { f.engine.priority(task, [WantedFile(entry: entry, path: "film.bin", rank: 1, ranges: [Int64(from)..<Int64(from + 1 << 20)])]) }
        func here(_ at: Int) -> Int64 { f.engine.readable(task, entry, from: Int64(at))?.bytes ?? 0 }
        want(4 << 20)
        try await f.waitUntil("the far place is there") { _ in here(4 << 20) > 300_000 }
        try expectEqual(here(3 << 20), 0, "what lies before it is left out")
        let part = f.engine.readable(task, entry, from: 4 << 20)!
        let handle = try FileHandle(forReadingFrom: part.file)
        defer { try? handle.close() }
        try handle.seek(toOffset: 4 << 20)
        try expectEqual(try handle.read(upToCount: 300_000) == Files.film[(4 << 20)..<(4 << 20 + 300_000)], true)
        want(2 << 20)
        try await f.waitUntil("the other place is there") { _ in here(2 << 20) > 300_000 }
        let received = try f.task(task).entries[0].receivedBytes
        try expectEqual(received < 3 << 20, true, "it counts what is here, not how far it is")
        try await f.waitUntil("all is there", seconds: 20) { $0.task(task)?.state != .downloading }
        try expectEqual(try f.task(task).state, .completed, try f.task(task).entries[0].error ?? "")
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("film.bin")) == Files.film, true)
        let ranges = f.server.requests.map { $0.headers["range"] ?? "-" }
        try expectEqual(ranges.prefix(2), ["-", "bytes=\(4 << 20)-"], "\(ranges)")
        try expectEqual(ranges[2], "bytes=\(2 << 20)-\(4 << 20 - 1)")
        try expectEqual(ranges.count, 5, "the rest at the end, and what was left out at the beginning: \(ranges)")
        try expectEqual(f.server.bytesSent < Files.film.count + 2 << 20, true, "\(f.server.bytesSent)")
    }

    /// The app ends with parts left out: the next start fetches those and no others.
    public func resumesWithPartsLeftOut() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        let (task, entry) = try await f.startFilm()
        f.engine.priority(task, [WantedFile(entry: entry, path: "film.bin", rank: 1, ranges: [4 << 20..<5 << 20])])
        try await f.waitUntil("the far place is there") { _ in f.engine.readable(task, entry, from: 4 << 20)?.bytes ?? 0 > 300_000 }
        f.engine.pause(task)
        try await Task.sleep(nanoseconds: 300_000_000)
        // (On a busy computer it takes longer until all is written down.)
        try await f.waitUntil("it plays before it goes on") { _ in
            HTTPDownloadEngine(store: f.store, layout: f.layout, transport: transport).readable(task, entry, from: 4 << 20)?.bytes ?? 0 > 300_000
        }
        let engine = HTTPDownloadEngine(store: f.store, layout: f.layout, transport: transport), before = f.server.bytesSent, count = f.server.requests.count
        try expectNil(engine.readable(task, entry, from: 3 << 20))
        let received = try f.task(task).entries[0].receivedBytes
        f.files.rate = nil
        engine.start(task)
        try await f.waitUntil("all is there", seconds: 20) { $0.task(task)?.state != .downloading }
        try expectEqual(try f.task(task).state, .completed, try f.task(task).entries[0].error ?? "")
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("film.bin")) == Files.film, true)
        try expectEqual(f.server.requests.dropFirst(count).allSatisfy { $0.headers["range"] != nil && $0.headers["if-range"] == "\"film\"" }, true)
        try expectEqual(f.server.bytesSent - before < Files.film.count - Int(received) + 700_000, true, "\(f.server.bytesSent - before)")
    }

    /// A server that does not say it gives parts, and one that says it and then does not: the file comes in its order.
    public func keepsTheOrderWhereTheServerDoes() async throws {
        for says in [false, true] {
            let f = try Fixture(transport: transport)
            defer { f.close() }
            (f.files.saysRanges, f.files.givesRanges) = (says, false)
            // Slow enough for the wanted part to be far away, also where the test itself is late.
            f.files.rate = 1 << 20
            let (task, entry) = try await f.startFilm()
            f.engine.priority(task, [WantedFile(entry: entry, path: "film.bin", rank: 1, ranges: [4 << 20..<5 << 20])])
            try await f.waitUntil("all is there", seconds: 20) { $0.task(task)?.state != .downloading }
            try expectEqual(try f.task(task).state, .completed, try f.task(task).entries[0].error ?? "")
            try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("film.bin")) == Files.film, true)
            try expectEqual(f.server.requests.count, says ? 2 : 1, "the first connection is kept until there is another")
        }
    }

    /// The connection breaks off in the middle, and again; then the server is busy for a moment. The file goes on where it was
    /// each time, and nobody has to do anything.
    public func goesOnAfterALostConnection() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        f.files.mishaps = [.cut(100_000), .cut(80_000), .status(503)]
        let task = DownloadTask(title: "r.bin", kind: .file, engine: .http, entries: [TaskEntry(name: "r.bin", request: f.request("/file"))])
        f.store.add(task)
        var states = Set<TaskState>(), troubles = Set<String>()
        f.engine.start(task.id)
        try await f.waitUntil("the entry ends", seconds: 20) { store in
            guard let entry = store.task(task.id)?.entries.first else { return false }
            states.insert(entry.state)
            if entry.state == .downloading, let error = entry.error { troubles.insert(error) }
            return entry.state != .downloading
        }
        let done = try f.task(task.id)
        try expectEqual(done.state, .completed, done.entries[0].error ?? "")
        try expectNil(done.entries[0].error)
        try expectEqual(states, [.downloading, .completed], "it was at it all the time")
        try expectEqual(troubles.contains("HTTP 503") && troubles.count >= 2, true, "it says why nothing comes: \(troubles)")
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("r.bin")) == Self.payload, true)
        try expectEqual(f.server.requests.map { $0.headers["range"] ?? "-" }, ["-", "bytes=100000-", "bytes=180000-", "bytes=180000-"])
    }

    /// The server cannot go on in the middle: the file begins again, twice at most.
    public func beginsAgainOnlySoOften() async throws {
        for cuts in [2, 3] {
            let f = try Fixture(transport: transport)
            defer { f.close() }
            f.files.validator = false
            f.files.mishaps = Array(repeating: .cut(100_000), count: cuts)
            let task = DownloadTask(title: "r.bin", kind: .file, engine: .http, entries: [TaskEntry(name: "r.bin", request: f.request("/file"))])
            f.store.add(task)
            f.engine.start(task.id)
            try await f.waitUntil("the entry ends", seconds: 20) { $0.task(task.id)?.state != .downloading }
            try expectEqual(try f.task(task.id).state, cuts == 2 ? .completed : .failed, "\(cuts)")
            try expectEqual(f.server.requests.map { $0.headers["range"] ?? "-" }, ["-", "-", "-"])
        }
    }

    /// Nothing ever came from there: that is said at once.
    public func saysAtOnceThatNobodyIsThere() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        let task = DownloadTask(title: "r.bin", kind: .file, engine: .http, entries: [TaskEntry(name: "r.bin", request: f.request("/file"))])
        f.server.stop()
        f.store.add(task)
        let begun = Date()
        f.engine.start(task.id)
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state != .downloading }
        try expectEqual(try f.task(task.id).state, .failed)
        try expectEqual(Date().timeIntervalSince(begun) < 5, true)
    }

    /// The computer slept: the connection is there by its name only, and nothing says so.
    public func asksAgainAfterASleep() async throws {
        let f = try Fixture(transport: transport)
        defer { f.close() }
        f.files.stallFirst = true
        let task = try await f.startStalled()
        f.engine.reconnect()
        try await Task.sleep(nanoseconds: 300_000_000)
        try expectEqual(f.server.requests.count, 1, "something came a moment ago")
        try await Task.sleep(nanoseconds: 5_000_000_000)
        f.engine.reconnect()
        try await f.waitUntil("the entry ends") { $0.task(task.id)?.state != .downloading }
        try expectEqual(try f.task(task.id).state, .completed, try f.task(task.id).entries[0].error ?? "")
        try expectEqual(try Data(contentsOf: f.layout.downloadsRoot.appendingPathComponent("r.bin")) == Self.payload, true)
        try expectEqual(f.server.requests.map { $0.headers["range"] ?? "-" }, ["-", "bytes=\(Self.stallAfter)-"])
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

        // The engine does nothing by itself.
        _ = f.engine
        try await Task.sleep(nanoseconds: 200_000_000)
        try expectEqual(f.server.requests.count, 0)
        let coordinator = TaskCoordinator(store: f.store, layout: f.layout)
        coordinator.register(f.engine)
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
        let task = DownloadTask.made(of: files, named: "Slow")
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

    /// So many files of one task at once: the others follow, the one that plays does not wait, and another task has as many.
    public func limitsTheFilesOfATask() async throws {
        let f = try Fixture(transport: transport, maxConnectionsPerHost: 20)
        defer { f.close() }
        f.engine.limit(files: 2)
        f.files.holds = true
        func task(_ name: String) -> DownloadTask {
            .made(of: (0..<5).map { ResolvedFile(name: "\($0).txt", request: f.request("/slow?n=\(name)\($0)")) }, named: name)
        }
        func asked(_ name: String) -> [String] { f.server.requests.compactMap { $0.path.contains("n=\(name)") ? String($0.path.suffix(1)) : nil } }
        let one = task("a"), two = task("b")
        /// The most of a task that were on their way at once, as far as anybody saw.
        var most = ["a": 0, "b": 0]
        func look(_ store: TaskStore) {
            for (name, id) in [("a", one.id), ("b", two.id)] {
                most[name] = max(most[name]!, asked(name).count - (store.task(id)?.entries.filter { $0.state == .completed }.count ?? 0))
            }
        }
        for task in [one, two] {
            f.store.add(task)
            f.engine.start(task.id)
        }
        try await f.waitUntil("two of each arrive") { store in look(store); return asked("a").count >= 2 && asked("b").count >= 2 }
        // Nothing ends before it is let go, however busy the computer is.
        f.engine.priority(one.id, [WantedFile(entry: one.entries[4].id, path: "4.txt", rank: 1)])
        try await f.waitUntil("the one that plays") { _ in asked("a").count >= 3 }
        try await Task.sleep(nanoseconds: 300_000_000)
        look(f.store)
        try expectEqual(most, ["a": 3, "b": 2])
        f.files.holds = false
        try await f.waitUntil("all of them end", seconds: 15) { store in look(store); return [one, two].allSatisfy { store.task($0.id)?.state == .completed } }
        try expectEqual(most, ["a": 3, "b": 2], f.server.requests.map { "\($0.path) \($0.headers["range"] ?? "")" }.joined(separator: ", "))
        try expectEqual(Set(asked("a").prefix(3)), ["0", "1", "4"])
        try expectEqual(Set(asked("b").prefix(2)), ["0", "1"])
        try expectEqual([asked("a").count, asked("b").count], [5, 5], f.server.requests.map { "\($0.path) \($0.headers["range"] ?? "")" }.joined(separator: ", "))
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
        f.store.update(task.id) { $0.goOn() }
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
    private var _holds = false
    private var _rate: Int? = 2 << 20
    private var _saysRanges = true
    private var _givesRanges = true
    private var _mishaps: [Mishap] = []

    enum Mishap { case cut(Int), status(Int) }
    /// What becomes of the next answers for `/file`.
    var mishaps: [Mishap] {
        get { lock.withLock { _mishaps } }
        set { lock.withLock { _mishaps = newValue } }
    }

    static let film = Data((0..<(6 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 12) })
    /// So many bytes of `/film` come in a second; nil: all at once.
    var rate: Int? {
        get { lock.withLock { _rate } }
        set { lock.withLock { _rate = newValue } }
    }
    /// Of `/film`.
    var saysRanges: Bool {
        get { lock.withLock { _saysRanges } }
        set { lock.withLock { _saysRanges = newValue } }
    }
    var givesRanges: Bool {
        get { lock.withLock { _givesRanges } }
        set { lock.withLock { _givesRanges = newValue } }
    }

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

    /// `/slow` is not answered yet, for 30 s at most.
    var holds: Bool {
        get { lock.withLock { _holds } }
        set { lock.withLock { _holds = newValue } }
    }

    private func takeStall() -> Bool {
        lock.withLock {
            defer { _stallFirst = false }
            return _stallFirst
        }
    }

    private static func part(_ range: String, of size: Int) -> (Int, Int)? {
        let ends = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
        guard let start = ends.first, start < size else { return nil }
        return (start, ends.count > 1 ? min(size, ends[1] + 1) : size)
    }

    func reply(_ request: TestHTTPServer.Request) -> TestHTTPServer.Reply {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        switch path {
        case "/file":
            let payload = EngineCases.payload
            let etag = self.etag
            var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
            if validator { headers.append(("ETag", etag)) }
            var cut: Int?
            switch lock.withLock({ _mishaps.isEmpty ? nil : _mishaps.removeFirst() }) {
            case .cut(let bytes): cut = bytes
            case .status(let status): return .init(status: status)
            case nil: break
            }
            if let range = request.headers["range"], range.hasPrefix("bytes="), request.headers["if-range"].map({ $0 == etag }) ?? true,
               let (start, end) = Self.part(range, of: payload.count) {
                headers.append(("Content-Range", "bytes \(start)-\(end - 1)/\(payload.count)"))
                return .init(status: 206, headers: headers, body: payload.subdata(in: start..<end), cutAfter: cut)
            }
            if request.headers["range"] == nil, takeStall() {
                return .init(headers: headers, body: payload, stallAfter: EngineCases.stallAfter, stallSeconds: 30)
            }
            return .init(headers: headers, body: payload, cutAfter: cut)
        case "/film":
            var headers = [("ETag", "\"film\"")]
            if saysRanges { headers.append(("Accept-Ranges", "bytes")) }
            let rate = rate
            guard givesRanges || request.headers["range"] == nil else { return .init(status: 503) }
            if let range = request.headers["range"], let (start, end) = Self.part(range, of: Self.film.count) {
                headers.append(("Content-Range", "bytes \(start)-\(end - 1)/\(Self.film.count)"))
                return .init(status: 206, headers: headers, body: Self.film.subdata(in: start..<end), rate: rate)
            }
            if takeStall() { return .init(headers: headers, body: Self.film, stallAfter: 300_000, stallSeconds: 30) }
            return .init(headers: headers, body: Self.film, rate: rate)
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
            for _ in 0..<3000 where holds { Thread.sleep(forTimeInterval: 0.01) }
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
    let stopsWithTheApp: Bool
    let timeout: TimeInterval
    lazy var engine = (stopsWithTheApp ? ForegroundHTTPEngine.self : HTTPDownloadEngine.self)
        .init(store: store, layout: layout, transport: transport, maxConnectionsPerHost: maxConnectionsPerHost, timeout: timeout)

    init(transport: any HTTPTransport, maxConnectionsPerHost: Int = 4, startEngine: Bool = true, stopsWithTheApp: Bool = false, timeout: TimeInterval = 10) throws {
        self.stopsWithTheApp = stopsWithTheApp
        self.timeout = timeout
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

    /// Starts a one-file task on `/film` and waits for its first bytes.
    func startFilm() async throws -> (task: UUID, entry: UUID) {
        let task = DownloadTask(title: "film.bin", kind: .file, engine: .http, entries: [TaskEntry(name: "film.bin", request: request("/film"))])
        store.add(task)
        engine.start(task.id)
        try await waitUntil("the first part arrives") { $0.task(task.id)?.entries[0].receivedBytes ?? 0 > 200_000 }
        return (task.id, task.entries[0].id)
    }

    func waitUntil(_ what: String, seconds: Double = 20, file: StaticString = #filePath, line: UInt = #line,
                   _ condition: (TaskStore) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(store) {
            if Date() > deadline { throw CaseFailure("timed out waiting until \(what)", file: file, line: line) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
