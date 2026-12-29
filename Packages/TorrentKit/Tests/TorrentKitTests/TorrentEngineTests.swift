import CFirewall
@testable import DMCore
#if canImport(Android)
import Android
#endif
import XCTest
#if os(Windows)
import func WinSDK.CloseHandle
import func WinSDK.CreateFileW
import func WinSDK.Sleep
#endif
@testable import TorrentKit
#if os(Windows)
// (All of it has names that the app has, too.)
import var WinSDK.AF_INET
import func WinSDK.inet_pton
import struct WinSDK.sockaddr
import struct WinSDK.sockaddr_in
#endif

/// End-to-end tests on 127.0.0.1: a TorrentSession seeds files from a temp folder and a
/// TorrentEngine (own StorageLayout and TaskStore) downloads them. No internet, DHT or trackers.
@MainActor
final class TorrentEngineTests: XCTestCase {
    private var tempRoot: URL!
    private var engines: [TorrentEngine] = []
    private var seeders: [TorrentSession] = []

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorrentKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        engines.forEach { $0.shutdown() }
        seeders.forEach { $0.shutdown() }
        engines = []
        seeders = []
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: Tests

    func testTorrentFileMultiFileDownloadSeedAndStopSeeding() async throws {
        let files = ["a.bin": 300_000, "sub/b.bin": 1_048_699, "sub/deep/c.txt": 1_000, "z.dat": 70_000]
        let content = try makeContent(name: "Album", files: files)
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        // Something called "Album" is already in the downloads root: the task must not touch it.
        let existing = client.layout.downloadsRoot.appendingPathComponent("Album", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: existing.appendingPathComponent("a.bin"))

        let taskID = try await client.add(torrent: seeder.torrentData)
        var task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.engine, .libtorrent)
        XCTAssertEqual(task.kind, .folder)
        XCTAssertEqual(task.folderName, "Album (1)")
        XCTAssertEqual(task.title, "Album")
        // Pad files of the hybrid torrent are not entries.
        XCTAssertEqual(Set(task.entries.map { "\($0.path)|\($0.name)" }),
                       ["|a.bin", "sub|b.bin", "sub/deep|c.txt", "|z.dat"])
        XCTAssertEqual(task.entries.first { $0.name == "b.bin" }?.expectedBytes, 1_048_699)
        XCTAssertEqual(task.expectedBytes, Int64(files.values.reduce(0, +)))

        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes and seeds") { client.store.task(taskID)?.state == .seeding }

        task = try XCTUnwrap(client.store.task(taskID))
        let folder = client.layout.downloadsRoot.appendingPathComponent("Album (1)", isDirectory: true)
        try assertSameFiles(files, source: content, copy: folder)
        for entry in task.entries {
            XCTAssertEqual(entry.state, .seeding)
            XCTAssertEqual(entry.receivedBytes, entry.expectedBytes)
            let rel = entry.path.isEmpty ? entry.name : entry.path + "/" + entry.name
            XCTAssertEqual(entry.savedPath, "Album (1)/" + rel)
        }
        XCTAssertEqual(try Data(contentsOf: existing.appendingPathComponent("a.bin")), Data("mine".utf8))
        XCTAssertNotNil(client.engine.stats[taskID])
        // Nothing is left behind by the question which files there are.
        XCTAssertEqual(client.incoming, [])
        try await waitUntil("resume data saved") {
            FileManager.default.fileExists(atPath: client.resumeFile(taskID).path)
        }

        client.engine.stopSeeding(taskID)
        XCTAssertEqual(client.store.task(taskID)?.state, .completed)
        XCTAssertNotNil(client.store.task(taskID)?.completedAt)
        XCTAssertFalse(client.engine.isInSession(taskID))
        XCTAssertNil(client.engine.stats[taskID])
        try await sleep(0.5)
        try assertSameFiles(files, source: content, copy: folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: client.resumeFile(taskID).path))
    }

    /// Settings > Firewall, L3: libtorrent's own sockets ask it.
    func testTheFirewallDecidesWhichPeersAreReached() async throws {
        defer { Firewall.shared.apply(FirewallRules()) }
        let content = try makeContent(name: "one.bin", files: ["": 200_000])
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        Firewall.shared.apply(FirewallRules(packets: [.init(endpoints: [try XCTUnwrap(FirewallEndpoint("127.0.0.0/8:\(seeder.port)"))])]))
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await sleep(3)
        XCTAssertEqual(client.store.task(taskID)?.receivedBytes, 0)
        XCTAssertNotEqual(client.store.task(taskID)?.state, .seeding)

        Firewall.shared.apply(FirewallRules())
        let deadline = Date().addingTimeInterval(40)
        while client.store.task(taskID)?.state != .seeding, Date() < deadline {
            client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
            try await sleep(1)
        }
        XCTAssertEqual(client.store.task(taskID)?.state, .seeding)
    }

    /// One session, several torrents, each with rules of its own (the task's `firewall`): the peer one may not have, the
    /// other gets, by its port too.
    func testEachTorrentKeepsToItsOwnRules() async throws {
        let client = try makeClient()
        var seeders: [(torrentData: Data, port: Int)] = [], tasks: [UUID] = []
        for name in ["held.bin", "free.bin"] {
            let seeder = try await startSeeder(content: try makeContent(name: name, files: ["": 200_000]))
            seeders.append((seeder.torrentData, seeder.port))
            let rules = name == "held.bin" ? FirewallRules(packets: [.init(endpoints: [FirewallEndpoint("127.0.0.1:\(seeder.port)")!])]) : nil
            tasks.append(try await client.add(torrent: seeder.torrentData, placement: TaskPlacement(firewall: rules)))
        }
        XCTAssertEqual(client.store.task(tasks[0])?.descriptor?.firewall?.count, 1)
        for _ in 0..<40 where client.store.task(tasks[1])?.state != .seeding {
            for (i, task) in tasks.enumerated() { client.engine.connectPeer(task, host: "127.0.0.1", port: seeders[i].port) }
            try await sleep(0.5)
        }
        XCTAssertEqual(client.store.task(tasks[1])?.state, .seeding, "nobody else is held")
        XCTAssertEqual(client.store.task(tasks[0])?.receivedBytes, 0)
        // The rules change while it runs (its plugin's firewall did).
        var descriptor = try XCTUnwrap(client.store.task(tasks[0])?.descriptor)
        descriptor.firewall = [FirewallRules(packets: [.init(endpoints: [FirewallEndpoint("127.0.0.1:1")!])])]
        client.engine.update(tasks[0], .descriptor(descriptor))
        for _ in 0..<80 where client.store.task(tasks[0])?.state != .seeding {
            client.engine.connectPeer(tasks[0], host: "127.0.0.1", port: seeders[0].port)
            try await sleep(0.5)
        }
        XCTAssertEqual(client.store.task(tasks[0])?.state, .seeding)
    }

    func testTrackersAndNamesFollowTheRules() throws {
        let policy = NetworkPolicy(layers: [FirewallRules(packets: [.init(endpoints: [FirewallEndpoint("*:6881-6999")!], action: .allow)],
                                                                 names: [.init(hosts: [HostPattern("*.good.test")], action: .allow)], fallback: .drop)])
        for (url, ok) in [("https://t.good.test/announce", true), ("udp://any.test:6969/announce", true), ("udp://any.test:80/announce", false), ("http://bad.test/announce", false), ("wss://", false)] {
            XCTAssertEqual(policy.allows(link: url), ok, url)
        }
        let scopes = try XCTUnwrap(TorrentSession.libraryRules.take([FirewallRules(hosts: [HostPattern("*.good.test")])]))
        defer { TorrentSession.libraryRules.give(back: scopes) }
        let address: [UInt8] = [9, 8, 7, 6]
        func allowed() -> Bool { indium_fw_allows(scopes[0], Int32(INDIUM_FW_OUTBOUND), Int32(INDIUM_FW_TCP), 4, address, 80) != 0 }
        XCTAssertFalse(allowed())
        var found = sockaddr_in()
        found.sin_family = .init(AF_INET)
        inet_pton(AF_INET, "9.8.7.6", &found.sin_addr)
        withUnsafePointer(to: &found) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { TorrentSession.libraryRules.found("bad.test", $0) } }
        XCTAssertFalse(allowed())
        withUnsafePointer(to: &found) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { TorrentSession.libraryRules.found("t.good.test", $0) } }
        XCTAssertTrue(allowed())
        TorrentSession.apply(FirewallRules(names: [.init(hosts: [HostPattern("bad.test")])]))
        XCTAssertFalse(TorrentSession.libraryRules.mayLookUp("bad.test"))
        XCTAssertTrue(TorrentSession.libraryRules.mayLookUp("good.test"))
        TorrentSession.apply(FirewallRules())
    }

    /// Somebody else's folder, reached through a link inside the torrent's: nothing is written there, and the task fails
    /// instead.
    func testNoLinkLeadsATorrentOutOfItsFolder() async throws {
        let content = try makeContent(name: "Album", files: ["a.bin": 70_000, "sub/b.bin": 70_000])
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        let task = try await client.add(torrent: seeder.torrentData)
        let folder = client.layout.downloadsRoot.appendingPathComponent("Album"), outside = client.layout.downloadsRoot.appendingPathComponent("Other")
        for dir in [folder, outside] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("sub"), withDestinationURL: outside)
        for _ in 0..<30 where client.store.task(task)?.state != .failed {
            client.engine.connectPeer(task, host: "127.0.0.1", port: seeder.port)
            try await sleep(0.5)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertEqual(client.store.task(task)?.state, .failed, "\(client.store.task(task)?.entries.map(\.state) ?? [])")
    }

    /// A task's program gives libtorrent a link: no seeding, and the files go to the task's folder.
    private final class Asker: DownloadEngine {
        nonisolated let ref = EngineRef(id: "m/p", displayName: "P", backgroundCapable: false)
        var children: [SubtaskEvent] = []
        func start(_ taskID: UUID) {}
        func pause(_ taskID: UUID) {}
        func cancel(_ taskID: UUID, deleteFiles: Bool) {}
        func start(_ message: EngineStart) {}
        func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) { children.append(event) }
    }

    func testATorrentAsASubtask() async throws {
        let files = ["a.bin": 300_000, "sub/b.bin": 70_000]
        let content = try makeContent(name: "Album", files: files)
        let seeder = try await startSeeder(content: content)
        let client = try makeClient(), asker = Asker(), coordinator = client.coordinator
        coordinator.register(asker)
        var fetched: [String] = []
        client.engine.fetchTorrent = { request, _ in fetched.append(request.url.absoluteString); return seeder.torrentData }
        let task = DownloadTask(title: "p", kind: .file, engine: asker.ref, entries: [TaskEntry(name: "p", request: TaskRequest(url: URL(string: "https://a.test/")!))])
        coordinator.add(task)
        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent)) + "&x.pe=127.0.0.1:\(seeder.port)"
        for (link, name) in [(magnet, ""), ("https://a.test/album.torrent", "Renamed")] {
            let before = asker.children.filter { $0.kind == .finished }.count
            let id = try coordinator.engine(task.id, create: SubtaskOrder(files: [ResolvedFile(name: name, path: "in", request: TaskRequest(url: try XCTUnwrap(URL(string: link))))],
                                                                          engine: "builtin/libtorrent"), handle: nil)
            try await waitUntil("in the session") { client.engine.isInSession(id) }
            let deadline = Date().addingTimeInterval(40)
            while asker.children.filter({ $0.kind == .finished }).count == before, Date() < deadline {
                client.engine.connectPeer(id, host: "127.0.0.1", port: seeder.port)
                try await sleep(0.5)
            }
            let done = try XCTUnwrap(asker.children.last { $0.kind == .finished }?.subtask)
            XCTAssertEqual(done.id, id)
            let folder = name.isEmpty ? "Album" : name
            XCTAssertEqual(Set(done.files.map(\.path)), ["in/\(folder)/a.bin", "in/\(folder)/sub/b.bin"])
            try assertSameFiles(files, source: content, copy: coordinator.folder(for: task).appendingPathComponent("in/\(folder)"))
            XCTAssertFalse(client.engine.isInSession(id), "nobody seeds it")
            try coordinator.engine(task.id, subtask: id, .remove)
            try await sleep(0.5)
        }
        XCTAssertEqual(fetched, ["https://a.test/album.torrent"])
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: client.layout.downloadsRoot.path)) ?? []).isEmpty, "nothing beside the task")
    }

    func testMagnetFetchesMetadataFromSeeder() async throws {
        let content = try makeContent(name: "movie.mkv", files: ["": 500_000])
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        // A file with the torrent's name already exists: it must survive untouched.
        let existing = client.layout.downloadsRoot.appendingPathComponent("movie.mkv")
        try Data("not a movie".utf8).write(to: existing)

        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent)) + "&x.pe=127.0.0.1:\(seeder.port)"
        let plan = try await client.coordinator.workOut(EngineOffer(TaskRequest(url: try XCTUnwrap(URL(string: magnet)))))
        XCTAssertEqual(plan.engine, .libtorrent)
        XCTAssertEqual(plan.answer.files?.map(\.name), ["movie.mkv"])
        XCTAssertEqual(plan.answer.files?.map(\.size), [500_000])
        XCTAssertTrue(client.store.tasks.isEmpty, "there is no task yet")
        XCTAssertEqual(client.incoming, [], "and nothing of it here")
        let taskID = try client.start(plan)
        var task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.kind, .file)
        XCTAssertNil(task.folderName)
        XCTAssertEqual(task.entries.map(\.name), ["movie (1).mkv"])
        XCTAssertEqual(task.entries[0].expectedBytes, 500_000)
        XCTAssertEqual(task.title, "movie (1).mkv")

        do {
            _ = try await client.add(magnet: magnet)
            XCTFail("it is in the list already")
        } catch { XCTAssertTrue(error.localizedDescription.contains("movie (1).mkv"), error.localizedDescription) }

        try await waitUntil("download finishes and seeds") { client.store.task(taskID)?.state == .seeding }
        task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.entries[0].savedPath, "movie (1).mkv")
        XCTAssertEqual(try Data(contentsOf: client.layout.downloadsRoot.appendingPathComponent("movie (1).mkv")),
                       try Data(contentsOf: content))
        XCTAssertEqual(try Data(contentsOf: existing), Data("not a movie".utf8))
    }

    func testChoosingFilesOfATorrentFile() async throws {
        let files = ["a.bin": 300_000, "sub/b.bin": 600_000, "c.txt": 1_000]
        let content = try makeContent(name: "Pick", files: files)
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()

        let plan = try await client.offer(seeder.torrentData)
        let listed = try XCTUnwrap(plan.answer.files)
        XCTAssertEqual(Set(listed.map { $0.path + "|" + $0.name }), ["|a.bin", "sub|b.bin", "|c.txt"])
        XCTAssertEqual(plan.answer.name, "Pick")
        let taskID = try client.start(plan, keep: Set(listed.indices.filter { listed[$0].name != "b.bin" }))
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("the chosen files finish") { client.store.task(taskID)?.state == .seeding }
        let task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(Set(task.entries.map(\.name)), ["a.bin", "c.txt"])
        XCTAssertEqual(task.expectedBytes, 301_000)
        let folder = client.layout.downloadsRoot.appendingPathComponent("Pick", isDirectory: true)
        try assertSameFiles(["a.bin": 300_000, "c.txt": 1_000], source: content, copy: folder)
        let skipped = folder.appendingPathComponent("sub/b.bin")
        let skippedSize = (try? FileManager.default.attributesOfItem(atPath: skipped.path)[.size] as? Int) ?? 0
        XCTAssertLessThan(skippedSize, 600_000, "the skipped file is not downloaded")
    }

    /// What is played comes first, from where it is played, and can be read while the rest is on its way; then the next one.
    func testAFileIsPlayedWhileItDownloads() async throws {
        let sizes = ["a.bin": 6_000_000, "b.bin": 6_000_000, "c.bin": 6_000_000]
        let content = try makeContent(name: "Play", files: sizes)
        let seeder = try await startSeeder(content: content, uploadLimit: 1_500_000)
        let client = try makeClient(), coordinator = client.coordinator
        let taskID = try await client.add(torrent: seeder.torrentData)
        let entries = try XCTUnwrap(client.store.task(taskID)?.entries).sorted { $0.name < $1.name }
        coordinator.want([(taskID, entries[2].id), (taskID, entries[1].id)])
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        func received(_ index: Int) -> Int64 { client.store.task(taskID)?.entries.first { $0.id == entries[index].id }?.receivedBytes ?? 0 }

        let reader = ArrivingFile(coordinator, task: taskID, entry: entries[2].id).reader(from: 3_000_000)
        var got = Data()
        while got.count < 1_000_000, let more = try await reader.next() { got += more }
        let original = try Data(contentsOf: content.appendingPathComponent("c.bin"))
        XCTAssertTrue(got == original[3_000_000..<(3_000_000 + got.count)], "what was read is what is in the file")
        XCTAssertLessThan(received(2), 6_000_000, "it was still on its way")
        try await waitUntil("the played file is there") { received(2) == 6_000_000 }
        XCTAssertLessThan(received(0), 2_000_000, "the others come later")
        try await waitUntil("the next one is there") { received(1) == 6_000_000 }
        XCTAssertLessThan(received(0), 5_000_000)
        coordinator.want([])
        try await waitUntil("everything is there") { client.store.task(taskID)?.state == .seeding }
        try assertSameFiles(sizes, source: content, copy: client.layout.downloadsRoot.appendingPathComponent("Play"))
    }

    /// A file of these megabytes that no two parts of are the same.
    private func film(megabytes: Int) throws -> (URL, Data) {
        var bytes = Data(count: megabytes << 20)
        bytes.withUnsafeMutableBytes { raw in
            var next = UInt64.random(in: 1...(.max))
            for at in stride(from: 0, to: raw.count, by: 8) {
                next = next &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                raw.storeBytes(of: next, toByteOffset: at, as: UInt64.self)
            }
        }
        let place = tempRoot.appendingPathComponent("film.bin")
        try bytes.write(to: place)
        return (place, bytes)
    }

    /// The user jumps while a film comes, and all of it comes all the same.
    func testAFilmComesWhollyAfterJumps() async throws {
        let (content, bytes) = try film(megabytes: 48)
        let seeder = try await startSeeder(content: content, uploadLimit: 8 << 20)
        let client = try makeClient(), coordinator = client.coordinator
        let taskID = try await client.add(torrent: seeder.torrentData)
        let entry = try XCTUnwrap(client.store.task(taskID)?.entries.first?.id), file = ArrivingFile(coordinator, task: taskID, entry: entry)
        coordinator.want([(taskID, entry)])
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        for place in [0, 44, 20] {
            let from = place << 20, reader = file.reader(from: Int64(from))
            var got = Data()
            while got.count < 1 << 20, let more = try await reader.next() { got += more }
            reader.close()
            XCTAssertTrue(got == bytes[from..<(from + got.count)])
        }
        try await waitUntil("all of it came", timeout: 60) { client.store.task(taskID)?.entries.first?.savedPath != nil }
        XCTAssertTrue(try Data(contentsOf: client.layout.downloadsRoot.appendingPathComponent("film.bin")) == bytes)
    }

    /// Somewhere else in the file: nobody waits for what was wanted before.
    func testAJumpDoesNotWaitForWhatWasWantedBefore() async throws {
        let (content, bytes) = try film(megabytes: 160)
        let seeder = try await startSeeder(content: content, uploadLimit: 4 << 20)
        let client = try makeClient(), coordinator = client.coordinator
        let taskID = try await client.add(torrent: seeder.torrentData)
        let entry = try XCTUnwrap(client.store.task(taskID)?.entries.first?.id), file = ArrivingFile(coordinator, task: taskID, entry: entry)
        coordinator.want([(taskID, entry)])
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        var late: [Int64] = []
        for (index, place) in [0, 48, 100, 140].enumerated() {
            let before = client.engine.torrentStatus(for: taskID)?.totalWantedDone ?? 0
            let from = place << 20, reader = file.reader(from: Int64(from))
            var got = Data()
            while got.count < 1 << 20, let more = try await reader.next() { got += more }
            XCTAssertTrue(got == bytes[from..<(from + got.count)])
            let came = (client.engine.torrentStatus(for: taskID)?.totalWantedDone ?? 0) - before
            if index > 0 { late.append(came) }
            // It plays on for a moment.
            while got.count < 4 << 20, let more = try await reader.next() { got += more }
            reader.close()
        }
        XCTAssertLessThan(late.max() ?? 0, 10 << 20, "megabytes of the old place came first: \(late.map { $0 >> 20 })")
    }

    /// What is said to be there is in the file at that moment: a part a player may read, and a whole file that is called finished.
    func testNothingIsReadBeforeItIsWritten() async throws {
        let sizes = ["a.bin": 4_000_000, "b.bin": 4_000_000, "c.bin": 4_000_000]
        let content = try makeContent(name: "Written", files: sizes)
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        let taskID = try await client.add(torrent: seeder.torrentData)
        let entries = try XCTUnwrap(client.store.task(taskID)?.entries), folder = client.layout.downloadsRoot.appendingPathComponent("Written")
        let right = try Dictionary(uniqueKeysWithValues: entries.map { ($0.id, try Data(contentsOf: content.appendingPathComponent($0.name))) })
        var read: [UUID: Int] = [:], finished: Set<UUID> = [], early: [String] = []
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        let deadline = Date().addingTimeInterval(60)
        while finished.count < entries.count, Date() < deadline {
            for entry in entries where !finished.contains(entry.id) {
                let from = read[entry.id] ?? 0, original = try XCTUnwrap(right[entry.id])
                if let part = client.engine.readable(taskID, entry.id, from: Int64(from)) {
                    let handle = try FileHandle(forReadingFrom: part.file)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(from))
                    let to = from + Int(part.bytes)
                    if try handle.read(upToCount: Int(part.bytes)) != original[from..<to] { early.append("\(entry.name) \(from)..<\(to)") }
                    read[entry.id] = to
                }
                if client.store.task(taskID)?.entries.first(where: { $0.id == entry.id })?.savedPath != nil {
                    finished.insert(entry.id)
                    if try Data(contentsOf: folder.appendingPathComponent(entry.name)) != original { early.append("\(entry.name), finished") }
                }
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(finished.count, entries.count, "all are finished")
        XCTAssertEqual(early, [], "read before it was written")
        try await waitUntil("it is shared") { client.store.task(taskID)?.state == .seeding }
    }

    /// Renamed and deleted by the user while it is shared: libtorrent goes along, also after a relaunch.
    func testFilesAreRenamedAndTakenOutWhileItSeeds() async throws {
        let content = try makeContent(name: "Change", files: ["a.bin": 300_000, "sub/b.bin": 300_000, "c.bin": 300_000])
        let seeder = try await startSeeder(content: content)
        let client = try makeClient(), coordinator = client.coordinator
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("finished") { client.store.task(taskID)?.state == .seeding }
        let entries = try XCTUnwrap(client.store.task(taskID)?.entries), folder = client.layout.downloadsRoot.appendingPathComponent("Change")
        try coordinator.renameFile(XCTUnwrap(entries.first { $0.name == "a.bin" }).id, of: taskID, to: "new.bin")
        try await waitUntil("libtorrent moved it") { FileManager.default.fileExists(atPath: folder.appendingPathComponent("new.bin").path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.bin").path))
        coordinator.deleteFiles([try XCTUnwrap(entries.first { $0.name == "b.bin" }).id], of: taskID)
        XCTAssertEqual(Set(client.store.task(taskID)?.entries.map(\.name) ?? []), ["new.bin", "c.bin"])
        try await sleep(3)
        try await waitUntil("it shares the others") { client.store.task(taskID)?.state == .seeding && client.engine.torrentStatus(for: taskID)?.isChecking == false }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("sub/b.bin").path), "it does not come back")
        XCTAssertTrue(try Data(contentsOf: folder.appendingPathComponent("new.bin")) == Data(contentsOf: content.appendingPathComponent("a.bin")))
    }

    /// The new-task window's name and folder (plan section 7), given with the torrent.
    func testAMagnetGoesWhereTheUserPutsIt() async throws {
        let files = ["a.bin": 300_000, "sub/b.bin": 60_000]
        let content = try makeContent(name: "Album", files: files)
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        // The name is taken in the downloads root, not in the folder the user picked.
        try FileManager.default.createDirectory(at: client.layout.downloadsRoot.appendingPathComponent("\u{6211}\u{7684}\u{5C08}\u{8F2F}"), withIntermediateDirectories: true)
        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent)) + "&x.pe=127.0.0.1:\(seeder.port)"
        let taskID = try await client.add(magnet: magnet, placement: TaskPlacement(title: "\u{7D66}\u{6211}\u{807D}", name: "\u{6211}\u{7684}\u{5C08}\u{8F2F}", directory: "Music/../2026"))
        XCTAssertEqual(client.store.task(taskID)?.title, "\u{7D66}\u{6211}\u{807D}")
        try await waitUntil("download finishes and seeds") { client.store.task(taskID)?.state == .seeding }
        let task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.title, "\u{7D66}\u{6211}\u{807D}", "the file list does not take the title back")
        XCTAssertEqual(task.folderName, "\u{6211}\u{7684}\u{5C08}\u{8F2F}")
        XCTAssertEqual(task.directory, "Music/2026")
        XCTAssertEqual(Set(task.entries.compactMap(\.savedPath)), ["Music/2026/\u{6211}\u{7684}\u{5C08}\u{8F2F}/a.bin", "Music/2026/\u{6211}\u{7684}\u{5C08}\u{8F2F}/sub/b.bin"])
        let folder = client.layout.downloadsRoot.appendingPathComponent("Music/2026/\u{6211}\u{7684}\u{5C08}\u{8F2F}", isDirectory: true)
        try assertSameFiles(files, source: content, copy: folder)
        client.engine.cancel(taskID, deleteFiles: true)
        try await waitUntil("its files are deleted there") { !FileManager.default.fileExists(atPath: folder.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: client.layout.downloadsRoot.appendingPathComponent("\u{6211}\u{7684}\u{5C08}\u{8F2F}").path), "not ours")
    }

    /// The user does not wait for the list: they are asked when it is there, also after the app was closed meanwhile.
    func testFilesOfAMagnetAreChosenLater() async throws {
        let files = ["one.bin": 200_000, "two.bin": 200_000]
        let content = try makeContent(name: "Twins", files: files)
        let seeder = try await startSeeder(content: content)
        let layout = StorageLayout(downloadsRoot: tempRoot.appendingPathComponent("Docs-relaunch"),
                                   supportRoot: tempRoot.appendingPathComponent("Support-relaunch"))
        var client = try makeClient(layout: layout)
        // Nobody to ask yet.
        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent))
        let offer = EngineOffer(TaskRequest(url: try XCTUnwrap(URL(string: magnet))))
        let new = try NewTask(unlisted: offer, engine: .libtorrent, OpenOffer(), source: TaskSource())
        let taskID = new.task.id
        try client.coordinator.add(new)
        try await sleep(0.5)
        XCTAssertEqual(client.store.task(taskID)?.state, .downloading)
        XCTAssertFalse(client.engine.isInSession(taskID))

        client.engine.shutdown()
        client.store.saveNow()
        client = try makeClient(layout: layout)
        client.engine.restore()
        XCTAssertFalse(client.engine.isInSession(taskID), "its files are not known")
        var asked: [String] = []
        client.coordinator.chooseFiles = { id, plugin, files in
            XCTAssertEqual([id.uuidString, plugin], [taskID.uuidString, EngineRef.libtorrent.id])
            asked = files.map(\.name)
            return files.indices.filter { files[$0].name == "one.bin" }
        }
        for _ in 0..<60 where asked.isEmpty {
            client.engine.connectLookups(host: "127.0.0.1", port: seeder.port)
            try await sleep(0.5)
        }
        XCTAssertEqual(Set(asked), ["one.bin", "two.bin"])
        try await waitUntil("it begins") { client.engine.isInSession(taskID) }
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("the chosen file finishes") { client.store.task(taskID)?.state == .seeding }
        XCTAssertEqual(client.store.task(taskID)?.entries.map(\.name), ["one.bin"])
        XCTAssertEqual(client.store.task(taskID)?.folderName, "Twins")
        // libtorrent's disk thread is a moment behind the state.
        let copy = layout.downloadsRoot.appendingPathComponent("Twins/one.bin")
        let whole = try Data(contentsOf: content.appendingPathComponent("one.bin"))
        try await waitUntil("on disk") { (try? Data(contentsOf: copy)) == whole }
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.downloadsRoot.appendingPathComponent("Twins/two.bin").path))
    }

    /// Nobody waits for the list any more: the torrent goes, and the same link can be asked about again.
    func testAQuestionThatIsTakenBackLeavesNothing() async throws {
        let seeder = try await startSeeder(content: try makeContent(name: "Gone", files: ["a": 1000, "b": 1000]))
        let client = try makeClient(), magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent))
        let request = TaskRequest(url: try XCTUnwrap(URL(string: magnet)))
        let first = Task { try await client.coordinator.workOut(EngineOffer(request)) }
        try await sleep(0.3)
        XCTAssertEqual(client.incoming.count, 1)
        first.cancel()
        // At once, while the first one is leaving; and two at a time.
        let one = Task { try await client.coordinator.workOut(EngineOffer(request)) }, two = Task { try await client.coordinator.workOut(EngineOffer(request)) }
        // It stood still once, for minutes, and nobody knows why: the next time it says what it waits for.
        let late = Task { @MainActor in
            try await Task.sleep(nanoseconds: 30_000_000_000)
            XCTFail("no answer: \(client.engine.openQuestions), the seeder: \(String(describing: seeder.session.status(seeder.torrent)))")
            one.cancel()
            two.cancel()
        }
        defer { late.cancel() }
        do { _ = try await first.value; XCTFail("it was taken back") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let asking = Task { @MainActor in
            while !Task.isCancelled {
                client.engine.connectLookups(host: "127.0.0.1", port: seeder.port)
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        defer { asking.cancel() }
        let answers = try await [one.value, two.value]
        for plan in answers { XCTAssertEqual(plan.answer.files?.count, 2) }
        XCTAssertEqual(client.incoming, [])
    }

    func testPauseAndResume() async throws {
        let files = ["big.bin": 2 * 1_048_576, "small.txt": 5_000]
        let content = try makeContent(name: "Slow", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 256 * 1024)
        let client = try makeClient()
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)

        try await waitUntil("some progress") { (client.store.task(taskID)?.receivedBytes ?? 0) > 300_000 }
        client.engine.pause(taskID)
        XCTAssertEqual(client.store.task(taskID)?.state, .paused)
        try await sleep(1.5) // blocks already in flight may still land
        let received = try XCTUnwrap(client.store.task(taskID)?.receivedBytes)
        try await sleep(2)
        XCTAssertEqual(client.store.task(taskID)?.receivedBytes, received)
        XCTAssertEqual(client.store.task(taskID)?.state, .paused)
        XCTAssertLessThan(received, Int64(files.values.reduce(0, +)))

        client.engine.start(taskID)
        XCTAssertNotEqual(client.store.task(taskID)?.state, .paused)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("progress after resume") { (client.store.task(taskID)?.receivedBytes ?? 0) > received }
        seeder.session.setLimits(seeder.torrent, download: 0, upload: 0)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        try assertSameFiles(files, source: content,
                            copy: client.layout.downloadsRoot.appendingPathComponent("Slow", isDirectory: true))
    }

    /// The only one who has it does not answer for longer than libtorrent asks, and is there again later.
    func testAPeerThatComesBackIsAskedAgain() async throws { try await comesBack() }
    /// The same when somebody else is there, who has nothing yet.
    func testAPeerThatComesBackIsAskedAgainWhileAnotherWaits() async throws { try await comesBack(whileAnotherWaits: true) }
    /// The same before anybody has said what is in it.
    func testAPeerThatComesBackIsAskedAgainForItsFiles() async throws { try await comesBack(forItsFiles: true) }

    private func comesBack(whileAnotherWaits: Bool = false, forItsFiles: Bool = false) async throws {
        let content = try makeContent(name: "Away", files: ["film.bin": 300_000])
        let before = try await startSeeder(content: content)
        let magnet = try XCTUnwrap(before.session.magnetLink(before.torrent)) + "&x.pe=127.0.0.1:\(before.port)"
        before.session.shutdown()
        // (To libtorrent two with one address are the same.)
        var options = TorrentEngine.Options.localOnly()
        if whileAnotherWaits { options.session.listenInterfaces += ",[::1]:0" }
        let client = try makeClient(options: options)
        func left() -> Int { client.engine.session.statuses().reduce(whileAnotherWaits ? -1 : 0) { $0 + $1.connectCandidates + $1.peers } }
        let adding = forItsFiles ? Task { try await client.add(magnet: magnet) } : nil
        if !forItsFiles {
            let taskID = try await client.add(torrent: before.torrentData)
            if whileAnotherWaits {
                let other = try TorrentSession(settings: .localOnly(host: "::1"))
                seeders.append(other)
                let torrent = try other.add(TorrentAddParams(torrentData: before.torrentData, savePath: tempRoot.appendingPathComponent("other").path))
                try await waitUntil("it can be asked") { other.listenPort != 0 && other.status(torrent)?.state == .downloading }
                client.engine.connectPeer(taskID, host: "::1", port: other.listenPort)
                try await waitUntil("it is there") { client.engine.torrentStatus(for: taskID)?.peers == 1 }
            }
            client.engine.connectPeer(taskID, host: "127.0.0.1", port: before.port)
        }
        try await waitUntil("it is asked") { left() > 0 }
        // (Between two of the three times nobody is left, either, for some seconds.)
        var gone = Date()
        try await waitUntil("it is given up") {
            if left() > 0 { gone = Date() }
            return Date().timeIntervalSince(gone) > 8
        }
        let after = try await startSeeder(content: content, port: before.port)
        XCTAssertEqual(after.port, before.port)
        try await waitUntil("it is asked again") { client.store.allTasks.first?.state == .seeding }
        _ = try await adding?.value
    }

    #if !os(Windows)
    /// Who sends has given the connection up and says so.
    func testALostConnectionIsMadeAnew() async throws { try await lostConnection(losingResets: false) }
    /// Not everybody says so, or that is lost, too.
    func testALostConnectionThatNobodySpeaksOfIsMadeAnew() async throws { try await lostConnection(losingResets: true) }

    private func lostConnection(losingResets: Bool) async throws {
        let content = try makeContent(name: "Lost", files: ["film.bin": 3 << 20])
        let seeder = try await startSeeder(content: content)
        let way = try LossyWay(to: seeder.port, losingResets: losingResets)
        defer { way.stop() }
        let client = try makeClient(), taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: way.port)
        try await waitUntil("a packet is lost") { way.losses > 0 }
        // (More than a minute when nobody says anything. It is sent three times, if nothing else ends the connection before.)
        try await waitUntil("it is complete", timeout: 40) { client.store.task(taskID)?.state == .seeding }
        try assertSameFiles(["film.bin": 0], source: content, copy: client.layout.downloadsRoot.appendingPathComponent("Lost", isDirectory: true))
    }

    /// Where a seeder listens for TCP somebody else speaks uTP: they say goodbye at once, and are not taken for the seeder for good.
    func testSomebodyElseHasTheSeedersNumberForUDP() async throws {
        let film = try makeContent(name: "Film", files: ["film.bin": 300_000]), other = try makeContent(name: "Other", files: ["other.bin": 300_000])
        for _ in 0..<20 {
            // Its number is taken for UDP: the first seeder has the next one for that, and the second one listens there for TCP.
            let taken = try LossyWay(to: 9, losingResets: false)
            defer { taken.stop() }
            let first = try await startSeeder(content: other, port: taken.port)
            guard first.port == taken.port else { continue }
            let seeder = try await startSeeder(content: film, port: taken.port + 1)
            guard seeder.port == taken.port + 1 else { continue }
            let client = try makeClient(), id = try await client.add(torrent: seeder.torrentData)
            client.engine.connectPeer(id, host: "127.0.0.1", port: seeder.port)
            try await waitUntil("it is complete", timeout: 30) { client.store.task(id)?.state == .seeding }
            return
        }
        throw XCTSkip("no two numbers beside each other")
    }
    #endif

    /// The only one who has it sends a piece that is wrong: libtorrent sends them away for good. They have what is right, too.
    func testAWrongPieceIsNotTheEnd() async throws { try await wrongPiece(v1Only: false) }
    /// With the older kind libtorrent sends them away a second time, when the piece came right.
    func testAWrongPieceOfTheOlderKindIsNotTheEnd() async throws { try await wrongPiece(v1Only: true) }

    private func wrongPiece(v1Only: Bool) async throws {
        let content = try makeContent(name: "Harmed", files: ["film.bin": 3 << 20]), file = content.appendingPathComponent("film.bin")
        let seeder = try await startSeeder(content: content, uploadLimit: 1 << 20, v1Only: v1Only), right = try Data(contentsOf: file)
        func write(_ byte: UInt8) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: 1_500_000)
            try handle.write(contentsOf: Data([byte]))
        }
        try write(~right[1_500_000])
        var options = TorrentEngine.Options.localOnly()
        options.askAgainAfter = 2
        let client = try makeClient(options: options), taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("it is sent away") {
            guard let status = client.engine.torrentStatus(for: taskID) else { return false }
            return status.totalWantedDone > 0 && status.peers + status.connectCandidates == 0
        }
        XCTAssertNotEqual(client.store.task(taskID)?.state, .seeding)
        try write(right[1_500_000])
        try await waitUntil("it is complete") { client.store.task(taskID)?.state == .seeding }
        XCTAssertTrue(try Data(contentsOf: client.layout.downloadsRoot.appendingPathComponent("Harmed/film.bin")) == right)
    }

    /// The only one who has it sends nothing that is right: that is not asked for for ever, and the user hears of it.
    func testNothingButWrongPieces() async throws {
        let content = try makeContent(name: "Rubbish", files: ["film.bin": 3 << 20]), file = content.appendingPathComponent("film.bin")
        let seeder = try await startSeeder(content: content), right = try Data(contentsOf: file)
        // (Not made anew: Windows does not cut a file that somebody has mapped.)
        func write(_ data: Data) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
        }
        try write(Data(count: right.count))
        var options = TorrentEngine.Options.localOnly()
        options.askAgainAfter = 0.5
        let client = try makeClient(options: options), taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("the task has failed") { client.store.task(taskID)?.state == .failed }
        XCTAssertEqual(client.store.task(taskID)?.entries.first?.error, L("The remaining sources only send damaged data"))
        // Its place may be another's now: it does not go on by itself when somebody comes who has what is right.
        try write(right)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await sleep(3)
        XCTAssertEqual(client.store.task(taskID)?.state, .failed)
        XCTAssertEqual(client.engine.torrentStatus(for: taskID)?.isPaused, true)
        client.engine.start(taskID)
        try await waitUntil("it is complete") { client.store.task(taskID)?.state == .seeding }
        XCTAssertTrue(try Data(contentsOf: client.layout.downloadsRoot.appendingPathComponent("Rubbish/film.bin")) == right)
    }

    /// A write that fails stops nothing for good: for a moment nobody hears of it, later the task says so, and the user can go on.
    func testAWriteThatFails() async throws {
        #if !os(Windows)
        try XCTSkipIf(getuid() == 0, "root writes everywhere")
        #endif
        let content = try makeContent(name: "Held", files: ["film.bin": 12 << 20])
        let seeder = try await startSeeder(content: content, uploadLimit: 1 << 20)
        var options = TorrentEngine.Options.localOnly()
        options.resumeSaveInterval = 1 // (On Windows the file stays open but for a moment each time.)
        let client = try makeClient(options: options), file = client.layout.downloadsRoot.appendingPathComponent("Held/film.bin")
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        func received() -> Int64 { client.store.task(taskID)?.receivedBytes ?? 0 }
        func hasStopped() -> Bool { client.engine.torrentStatus(for: taskID)?.hasStoppedWriting == true }
        #if os(Windows)
        // Another program has it open, and nobody else may write in it.
        var held: UnsafeMutableRawPointer?
        func forbid() async throws {
            let path = file.withUnsafeFileSystemRepresentation { String(cString: $0!) }
            held = UnsafeMutableRawPointer(bitPattern: await Task.detached { () -> UInt in
                for _ in 0..<20_000 {
                    // GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING; INVALID_HANDLE_VALUE is -1
                    let handle = path.withCString(encodedAs: UTF16.self) { CreateFileW($0, 0x8000_0000, 1, nil, 3, 0, nil) }
                    if let handle, Int(bitPattern: handle) != -1 { return UInt(bitPattern: handle) }
                    Sleep(1)
                }
                return 0
            }.value)
            XCTAssertNotNil(held, "the file was never free")
        }
        func allow() throws { if let held { CloseHandle(held) }; held = nil }
        #else
        func set(_ mode: Int) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path) }
        func forbid() async throws { try set(0o444) }
        func allow() throws { try set(0o644) }
        #endif

        try await waitUntil("some progress") { received() > 500_000 }
        try await forbid()
        try await waitUntil("a write failed") { hasStopped() }
        XCTAssertEqual(client.store.task(taskID)?.state, .downloading, client.store.task(taskID)?.entries.first?.error ?? "")
        try allow()
        let before = received()
        try await waitUntil("it goes on by itself", timeout: 20) { received() > before + 500_000 }

        try await forbid()
        try await waitUntil("the task has failed", timeout: 40) { client.store.task(taskID)?.state == .failed }
        XCTAssertNotNil(client.store.task(taskID)?.entries.first?.error)
        try allow()
        client.engine.start(taskID)
        try await waitUntil("it is complete") { client.store.task(taskID)?.state == .seeding }
        XCTAssertTrue(try Data(contentsOf: file) == Data(contentsOf: content.appendingPathComponent("film.bin")))
    }

    /// The write that fails can be the last of its piece, which is then checked at once, with nothing there to read.
    func testAWholePieceThatCannotBeWritten() async throws {
        #if os(Windows)
        throw XCTSkip("a folder cannot be closed like that")
        #else
        try XCTSkipIf(getuid() == 0, "root writes everywhere")
        let content = try makeContent(name: "Shut", files: ["one.bin": 10_000])
        let seeder = try await startSeeder(content: content, uploadLimit: 0)
        let client = try makeClient(), folder = client.layout.downloadsRoot.appendingPathComponent("Shut")
        let taskID = try await client.add(torrent: seeder.torrentData)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func allow(_ writes: Bool) throws { try FileManager.default.setAttributes([.posixPermissions: writes ? 0o755 : 0o555], ofItemAtPath: folder.path) }
        try allow(false)
        defer { try? allow(true) }
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("a write failed") { client.engine.torrentStatus(for: taskID)?.hasStoppedWriting == true }
        XCTAssertEqual(client.store.task(taskID)?.state, .downloading, client.store.task(taskID)?.entries.first?.error ?? "")
        try allow(true)
        try await waitUntil("it goes on by itself", timeout: 20) { client.store.task(taskID)?.state == .seeding }
        #endif
    }

    /// How many tasks download is the app's to say. The engine has no limit of its own, and hears nothing of those that wait.
    func testTheAppsLimitIsTheOnlyOne() async throws {
        let client = try makeClient(), coordinator = client.coordinator
        var tasks: [(UUID, Seeder)] = []
        func add(_ name: String) async throws -> UUID {
            let seeder = try await startSeeder(content: try makeContent(name: name, files: ["film.bin": 400_000]), uploadLimit: 10_000)
            let id = try await client.add(torrent: seeder.torrentData)
            client.engine.connectPeer(id, host: "127.0.0.1", port: seeder.port)
            tasks.append((id, seeder))
            return id
        }
        func state(_ i: Int) -> TaskState? { client.store.task(tasks[i].0)?.state }
        func waits(_ i: Int) -> Bool { client.store.task(tasks[i].0)?.isWaitingInQueue == true }
        for i in 0..<6 { _ = try await add("All\(i)") }
        try await waitUntil("all six download") { (0..<6).allSatisfy { state($0) == .downloading && client.engine.torrentStatus(for: tasks[$0].0)?.isPaused == false } }

        // Two too many go on, but nothing else begins.
        coordinator.maxConcurrent = 5
        let late = try await add("Late")
        try await sleep(2)
        XCTAssertTrue(waits(6))
        XCTAssertFalse(client.engine.isInSession(late))
        // One that the user stopped waits, too, when it is to go on, and the engine is not asked.
        coordinator.pause(tasks[0].0)
        try await waitUntil("paused") { state(0) == .paused }
        coordinator.resume(tasks[0].0)
        try await sleep(3)
        XCTAssertTrue(waits(0))
        XCTAssertEqual(state(0), .queued)
        XCTAssertEqual(client.engine.torrentStatus(for: tasks[0].0)?.isPaused, true)
        // A place is free: who has waited longest.
        coordinator.pause(tasks[1].0)
        try await waitUntil("the next begins") { !waits(6) && client.engine.isInSession(late) }
        XCTAssertTrue(waits(0))
        coordinator.pause(tasks[2].0)
        try await waitUntil("and the last") { state(0) == .downloading && client.engine.torrentStatus(for: tasks[0].0)?.isPaused == false }
    }

    /// Every state is what it was before the app ended; only what was at work goes on.
    func testStatesStayAsTheyWereAcrossARelaunch() async throws {
        let states: [(TaskState, waits: Bool)] = [(.downloading, false), (.needsForeground, false), (.paused, false), (.needsUser, false), (.queued, true)]
        var client = try makeClient(), ids: [UUID] = []
        for (i, _) in states.enumerated() {
            let seeder = try await startSeeder(content: try makeContent(name: "Pack \(i)", files: ["film.bin": 400_000 + i]), uploadLimit: 20_000)
            ids.append(try await client.add(torrent: seeder.torrentData))
            client.engine.connectPeer(ids[i], host: "127.0.0.1", port: seeder.port)
        }
        try await waitUntil("they are saved") { ids.allSatisfy { FileManager.default.fileExists(atPath: client.resumeFile($0).path) } }
        client.engine.shutdown()
        for (id, (state, waits)) in zip(ids, states) {
            client.store.update(id) { task in
                for i in task.entries.indices { task.entries[i].state = state }
                task.queuedAt = waits ? Date() : nil
            }
        }
        client.store.saveNow()

        client = try makeClient(layout: client.layout)
        client.coordinator.maxConcurrent = 2
        client.engine.restore()
        try await sleep(2)
        XCTAssertEqual(ids.map { client.store.task($0)?.state }, [.downloading, .downloading, .paused, .needsUser, .queued])
        XCTAssertEqual(ids.map { client.engine.torrentStatus(for: $0).map(\.isPaused) }, [false, false, true, nil, nil])
        XCTAssertEqual(client.store.task(ids[4])?.isWaitingInQueue, true)
        client.coordinator.pause(ids[0])
        try await waitUntil("a place is free") { client.store.task(ids[4])?.isWaitingInQueue == false && client.engine.isInSession(ids[4]) }
        XCTAssertEqual(client.store.task(ids[2])?.state, .paused)
    }

    /// What seeds holds no slot: not when the app went away, not when it ended there and is started again.
    func testWhatSeedsTakesNoSlotAfterARelaunch() async throws {
        let done = try await startSeeder(content: try makeContent(name: "Done", files: ["film.bin": 100_000])), slow = try await startSeeder(content: try makeContent(name: "Slow", files: ["film.bin": 400_000]), uploadLimit: 20_000)
        var client = try makeClient()
        let seeds = try await client.add(torrent: done.torrentData)
        client.engine.connectPeer(seeds, host: "127.0.0.1", port: done.port)
        try await waitUntil("it seeds") { client.store.task(seeds)?.state == .seeding }
        let loads = try await client.add(torrent: slow.torrentData)
        client.engine.connectPeer(loads, host: "127.0.0.1", port: slow.port)
        try await waitUntil("the other loads") { (client.store.task(loads)?.receivedBytes ?? 0) > 0 }
        client.coordinator.appDidEnterBackground()
        XCTAssertEqual(client.store.task(seeds)?.state, .seeding)
        XCTAssertEqual(client.store.task(loads)?.state, .needsForeground)
        client.engine.shutdown()
        client.store.saveNow()

        client = try makeClient(layout: client.layout)
        client.coordinator.maxConcurrent = 1
        XCTAssertEqual(client.store.task(seeds)?.isWaitingInQueue, false)
        client.engine.restore()
        try await waitUntil("both are at it") { client.store.task(loads)?.state == .downloading && client.engine.isInSession(seeds) }
        XCTAssertEqual(client.store.task(seeds)?.state, .seeding)
        XCTAssertEqual(client.coordinator.runningCount, 1)
    }

    /// What has failed is not begun again because the app was opened again.
    func testWhatHasFailedWaitsForTheUserAfterARelaunch() async throws {
        let seeder = try await startSeeder(content: try makeContent(name: "Given up", files: ["film.bin": 400_000]), uploadLimit: 20_000)
        var client = try makeClient()
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("some progress") { (client.store.task(taskID)?.receivedBytes ?? 0) > 0 }
        client.engine.shutdown()
        client.store.update(taskID) { for i in $0.entries.indices { ($0.entries[i].state, $0.entries[i].error) = (.failed, "why") } }
        client.store.saveNow()

        client = try makeClient(layout: client.layout)
        client.engine.restore()
        try await sleep(2)
        XCTAssertFalse(client.engine.isInSession(taskID))
        XCTAssertEqual(client.store.task(taskID)?.state, .failed)
        XCTAssertEqual(client.store.task(taskID)?.entries.first?.error, "why")
        seeder.session.setLimits(seeder.torrent, download: 0, upload: 0)
        client.coordinator.resume(taskID)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("it is complete") { client.store.task(taskID)?.state == .seeding }
    }

    func testCancelWithDeleteFiles() async throws {
        let files = ["one.bin": 1_048_576, "two/three.bin": 400_000]
        let content = try makeContent(name: "Doomed", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 128 * 1024)
        let client = try makeClient()
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("some progress") { (client.store.task(taskID)?.receivedBytes ?? 0) > 100_000 }
        let folder = client.layout.downloadsRoot.appendingPathComponent("Doomed", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        try await waitUntil("resume data saved") {
            FileManager.default.fileExists(atPath: client.resumeFile(taskID).path)
        }

        client.engine.cancel(taskID, deleteFiles: true)
        XCTAssertNil(client.store.task(taskID))
        XCTAssertFalse(client.engine.isInSession(taskID))
        try await waitUntil("files deleted") { !FileManager.default.fileExists(atPath: folder.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: client.resumeFile(taskID).path))
        try await sleep(1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        // The seeder's own copy is of course untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: content.appendingPathComponent("one.bin").path))
    }

    func testBackgroundPausesAndForegroundResumes() async throws {
        let files = ["data.bin": 1_500_000]
        let content = try makeContent(name: "Trip", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 256 * 1024)
        let client = try makeClient()
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("some progress") { (client.store.task(taskID)?.receivedBytes ?? 0) > 200_000 }

        client.engine.enterBackground()
        XCTAssertTrue(client.engine.isInBackground)
        XCTAssertEqual(client.store.task(taskID)?.state, .needsForeground)
        XCTAssertTrue(FileManager.default.fileExists(atPath: client.resumeFile(taskID).path))
        // The store was written to disk for a possible termination.
        let saved = TaskStore(fileURL: client.layout.tasksFile)
        XCTAssertEqual(saved.task(taskID)?.state, .needsForeground)

        client.engine.enterForeground()
        XCTAssertFalse(client.engine.isInBackground)
        XCTAssertEqual(client.store.task(taskID)?.state, .downloading)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        seeder.session.setLimits(seeder.torrent, download: 0, upload: 0)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        try assertSameFiles(files, source: content,
                            copy: client.layout.downloadsRoot.appendingPathComponent("Trip", isDirectory: true))
    }

    /// Back in the foreground, torrents go on as far as there is room; the others wait, and hold no connection meanwhile.
    func testComingBackKeepsToTheLimit() async throws {
        let client = try makeClient(), coordinator = client.coordinator
        var ids: [UUID] = []
        for i in 0..<3 {
            let seeder = try await startSeeder(content: try makeContent(name: "Pack \(i)", files: ["film.bin": 400_000 + i]), uploadLimit: 20_000)
            ids.append(try await client.add(torrent: seeder.torrentData))
            client.engine.connectPeer(ids[i], host: "127.0.0.1", port: seeder.port)
        }
        try await waitUntil("all go") { ids.allSatisfy { client.store.task($0)?.state == .downloading } }
        coordinator.appDidEnterBackground()
        XCTAssertEqual(Set(ids.map { client.store.task($0)?.state }), [.needsForeground])
        coordinator.maxConcurrent = 1
        coordinator.appWillEnterForeground()
        try await sleep(1)
        XCTAssertEqual(coordinator.runningCount, 1)
        XCTAssertEqual(ids.filter { client.store.task($0)?.isWaitingInQueue == true }.count, 2)
        XCTAssertEqual(ids.filter { client.engine.torrentStatus(for: $0)?.isPaused == false }.count, 1)
        coordinator.maxConcurrent = 0
        try await waitUntil("and then all") { ids.allSatisfy { client.store.task($0)?.state == .downloading && client.engine.torrentStatus(for: $0)?.isPaused == false } }
    }

    // Only iOS takes sockets back.
    #if canImport(Darwin)
    /// iOS takes sockets back while the app is suspended (TN2277). Here the test does it to the seeder's listener: the
    /// number stays, its port goes. After the gate put it back, the seeder takes the client's connection again.
    func testAListenerTheSystemTookBackIsPutBack() async throws {
        let files = ["back.bin": 400_000]
        let content = try makeContent(name: "Back", files: files)
        let seeder = try await startSeeder(content: content)
        let listeners = Self.listeners(on: seeder.port)
        XCTAssertFalse(listeners.isEmpty)
        for fd in listeners { Self.takeBack(fd) }
        XCTAssertTrue(Self.listeners(on: seeder.port).isEmpty, "nobody listens there now")

        let before = TorrentSession.socketsPutBack.replaced
        TorrentSession.socketsMayBeTakenBack()
        // On libtorrent's own thread, the next time it waits.
        try await waitUntil("put back") { Self.listeners(on: seeder.port).count == listeners.count }
        XCTAssertGreaterThanOrEqual(TorrentSession.socketsPutBack.replaced, listeners.count)
        _ = before

        let client = try makeClient()
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        try assertSameFiles(files, source: content, copy: client.layout.downloadsRoot.appendingPathComponent("Back", isDirectory: true))
    }

    /// The process's sockets that listen on this port.
    private static func listeners(on port: Int) -> [Int32] {
        (0..<Int32(4096)).filter { fd in
            var status = stat()
            guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else { return false }
            // A TCP socket with nobody at the other end (the Mac does not answer SO_ACCEPTCONN).
            var type: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0, type == SOCK_STREAM else { return false }
            var peer = sockaddr_storage(), peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            guard withUnsafeMutablePointer(to: &peer, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &peerLength) } }) != 0 else { return false }
            var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            guard withUnsafeMutablePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0 else { return false }
            let found = withUnsafeBytes(of: address) { raw -> UInt16 in
                raw.load(fromByteOffset: 2, as: UInt16.self) // sin_port and sin6_port are at the same place
            }
            return Int(UInt16(bigEndian: found)) == port
        }
    }

    /// What the system does: everything on it fails, its port is free; the number and its flags stay.
    private static func takeBack(_ fd: Int32) {
        var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        let flags = fcntl(fd, F_GETFL), descriptor = fcntl(fd, F_GETFD)
        let useless = socket(Int32(address.ss_family), SOCK_STREAM, 0)
        _ = fcntl(useless, F_SETFL, flags)
        _ = dup2(useless, fd)
        _ = fcntl(fd, F_SETFD, descriptor)
        close(useless)
    }
    #endif

    func testRestoreAfterRelaunchKeepsSeedingWithoutDownloading() async throws {
        let files = ["x.bin": 600_000, "y/z.bin": 10_000]
        let content = try makeContent(name: "Keep", files: files)
        let seeder = try await startSeeder(content: content)
        var client = try makeClient()
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        client.engine.shutdown()
        seeder.session.shutdown() // nobody to download from after the relaunch

        // "Relaunch": a new store from the same JSON and a new engine on the same layout.
        client = try makeClient(layout: client.layout)
        XCTAssertEqual(client.store.task(taskID)?.state, .seeding)
        client.engine.restore()
        XCTAssertTrue(client.engine.isInSession(taskID))
        try await waitUntil("seeding again") { client.engine.torrentStatus(for: taskID)?.isSeeding == true }
        // The seeder is gone, so seeding again proves the data was verified locally, not re-fetched.
        try await sleep(1.5)
        XCTAssertEqual(client.store.task(taskID)?.state, .seeding)
        try assertSameFiles(files, source: content,
                            copy: client.layout.downloadsRoot.appendingPathComponent("Keep", isDirectory: true))
    }

    /// On a disk that is pulled out: midway, while seeding, and before the app starts.
    func testADiskThatComesAndGoes() async throws {
        let files = ["part.bin": 1_200_000, "d/e.bin": 30_000]
        let content = try makeContent(name: "Far", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 256 * 1024)
        var client = try makeClient()
        let disk = client.layout.supportRoot.appendingPathComponent("disk")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        let place = try client.layout.places.add(disk).id, places = client.layout.places
        let taskID = try await client.add(torrent: seeder.torrentData, placement: TaskPlacement(outside: place))
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("some progress") { (client.store.task(taskID)?.receivedBytes ?? 0) > 200_000 }

        places.unplugged = [place]
        try await waitUntil("out of the session") { !client.engine.isInSession(taskID) }
        try await waitUntil("waits for the disk") { client.store.task(taskID)?.state == .needsUser }
        // (One of the two may be there already.)
        XCTAssertTrue(client.store.task(taskID)?.entries.contains { $0.error?.contains("disk") == true } == true)

        places.unplugged = []
        try await waitUntil("back by itself") { client.engine.isInSession(taskID) }
        seeder.session.setLimits(seeder.torrent, download: 0, upload: 0)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        try assertSameFiles(files, source: content, copy: disk.appendingPathComponent("Far", isDirectory: true))

        places.unplugged = [place]
        try await waitUntil("nothing to seed") { client.store.task(taskID)?.state == .completed }
        client.engine.shutdown()

        client.store.update(taskID) { task in for i in task.entries.indices { task.entries[i].state = .seeding } }
        client = try makeClient(layout: client.layout)
        client.engine.restore()
        XCTAssertFalse(client.engine.isInSession(taskID))
        XCTAssertEqual(client.store.task(taskID)?.state, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: SavePlaces.nowhere.path))
    }

    func testRestorePausedPartialDownloadThenFinish() async throws {
        let files = ["part.bin": 1_200_000, "d/e.bin": 30_000]
        let content = try makeContent(name: "Half", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 256 * 1024)
        var client = try makeClient()
        // Make the task's folder "Half (1)" so the restored torrent must keep its renamed paths.
        try FileManager.default.createDirectory(at: client.layout.downloadsRoot.appendingPathComponent("Half"),
                                                withIntermediateDirectories: true)
        let taskID = try await client.add(torrent: seeder.torrentData)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("some progress") { (client.store.task(taskID)?.receivedBytes ?? 0) > 200_000 }
        client.engine.pause(taskID)
        client.engine.shutdown()
        let before = try XCTUnwrap(client.store.task(taskID)?.receivedBytes)

        client = try makeClient(layout: client.layout)
        client.engine.restore()
        XCTAssertTrue(client.engine.isInSession(taskID))
        try await waitUntil("checked") { client.engine.torrentStatus(for: taskID).map { !$0.isChecking } == true }
        try await sleep(1)
        XCTAssertEqual(client.store.task(taskID)?.state, .paused)
        XCTAssertGreaterThanOrEqual(client.store.task(taskID)?.receivedBytes ?? 0, before - 64 * 1024)

        seeder.session.setLimits(seeder.torrent, download: 0, upload: 0)
        client.engine.start(taskID)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        XCTAssertEqual(client.store.task(taskID)?.folderName, "Half (1)")
        try assertSameFiles(files, source: content,
                            copy: client.layout.downloadsRoot.appendingPathComponent("Half (1)", isDirectory: true))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: client.layout.downloadsRoot.appendingPathComponent("Half/part.bin").path))
    }

    /// A link nobody listed (a subtask's, or the app was closed too early): its files are asked for when it starts.
    func testRestoreMagnetWithoutMetadata() async throws {
        let content = try makeContent(name: "Later", files: ["l.bin": 150_000, "m/n.bin": 2_000])
        let seeder = try await startSeeder(content: content)
        let magnet = try XCTUnwrap(URL(string: try XCTUnwrap(seeder.session.magnetLink(seeder.torrent))))
        var client = try makeClient()
        let task = DownloadTask(title: "Later", kind: .file, engine: .libtorrent, entries: [TaskEntry(name: "", request: TaskRequest(url: magnet))]), taskID = task.id
        client.coordinator.add(task) // no peers
        try await sleep(0.5)
        XCTAssertEqual(client.store.task(taskID)?.state, .downloading)
        client.engine.enterBackground()
        XCTAssertEqual(client.store.task(taskID)?.state, .needsForeground)
        client.engine.shutdown()

        client = try makeClient(layout: client.layout)
        client.engine.restore()
        XCTAssertFalse(client.engine.isInSession(taskID))
        try await waitUntil("it is started") { client.store.task(taskID)?.state == .downloading }
        for _ in 0..<60 where !client.engine.isInSession(taskID) {
            client.engine.connectLookups(host: "127.0.0.1", port: seeder.port)
            try await sleep(0.5)
        }
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        let done = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(done.folderName, "Later")
        XCTAssertEqual(done.entries.count, 2)
        try assertSameFiles(["l.bin": 0, "m/n.bin": 0], source: content,
                            copy: client.layout.downloadsRoot.appendingPathComponent("Later", isDirectory: true))
    }

    func testSeedingDisabledCompletesAndLeavesSession() async throws {
        let content = try makeContent(name: "solo.txt", files: ["": 20_000])
        let seeder = try await startSeeder(content: content)
        var options = TorrentEngine.Options.localOnly()
        options.seedingEnabled = false
        let client = try makeClient(options: options)
        let taskID = try await client.add(torrent: seeder.torrentData)
        XCTAssertEqual(client.store.task(taskID)?.kind, .file)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("completed") { client.store.task(taskID)?.state == .completed }
        XCTAssertFalse(client.engine.isInSession(taskID))
        XCTAssertEqual(client.store.task(taskID)?.entries.first?.savedPath, "solo.txt")
        XCTAssertEqual(try Data(contentsOf: client.layout.downloadsRoot.appendingPathComponent("solo.txt")),
                       try Data(contentsOf: content))
    }

    func testCreateTorrentAndParseMagnet() throws {
        let content = try makeContent(name: "Pack", files: ["a": 10, ".hidden": 10, "b/c": 20])
        let data = try TorrentSession.createTorrent(at: content, trackers: ["udp://tracker.invalid:1337/announce"])
        XCTAssertFalse(data.isEmpty)
        let session = try TorrentSession(settings: .localOnly())
        seeders.append(session)
        let id = try session.add(TorrentAddParams(torrentData: data, savePath: tempRoot.path, paused: true))
        let files = try XCTUnwrap(session.files(id)).filter { !$0.isPad }.map(\.path)
        XCTAssertEqual(Set(files), ["Pack/a", "Pack/b/c"]) // hidden files are skipped
        let magnet = try XCTUnwrap(session.magnetLink(id))
        let parsed = try TorrentSession.parseMagnet(magnet)
        XCTAssertEqual(parsed.infoHash, session.infoHash(id))
        XCTAssertEqual(parsed.name, "Pack")
        XCTAssertThrowsError(try TorrentSession.parseMagnet("magnet:?dn=nothing"))
        XCTAssertThrowsError(try session.add(TorrentAddParams(torrentData: Data("garbage".utf8), savePath: tempRoot.path)))
    }

    func testBencodedDictionariesLoseEntries() {
        func without(_ text: String) -> String? { Bencoded.dictionary(Data(text.utf8), without: ["b", "dd"]).map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertEqual(without("d1:ai5e1:bl1:cd1:bi1eee2:ddle1:zd1:b0:ee"), "d1:ai5e1:zd1:b0:ee")
        XCTAssertEqual(without("de"), "de")
        for bad in ["", "i5e", "d", "d1:a", "d1:ai5", "d9:ae", "d1:al", "d-1:ae", "dxe"] { XCTAssertNil(without(bad), bad) }
    }

    // MARK: builtin/libtorrent fields

    func testPluginSettingsMakeEngineOptions() {
        let o = TorrentEngine.Options(settings: [
            "downloadLimit": .number(500), "uploadLimit": .string("64"), "maxConnections": .number(80),
            "activeDownloads": .number(7), "activeSeeds": .number(4), "port": .number(51413),
            "dht": .bool(false), "natpmp": .bool(false), "seeding": .bool(false), "shareRatio": .number(1.5),
        ])
        XCTAssertEqual(o.session.downloadRateLimit, 500 * 1024)
        XCTAssertEqual(o.session.uploadRateLimit, 64 * 1024)
        XCTAssertEqual(o.session.connectionsLimit, 80)
        XCTAssertEqual(o.session.activeDownloads, 7)
        XCTAssertEqual(o.session.activeSeeds, 4)
        XCTAssertEqual(o.session.listenInterfaces, "0.0.0.0:51413,[::]:51413")
        XCTAssertFalse(o.session.enableDHT)
        XCTAssertFalse(o.session.enableNATPMP)
        XCTAssertFalse(o.seedingEnabled)
        XCTAssertEqual(o.shareRatioLimit, 1.5)

        // Defaults of the manifest, half-typed and out-of-range values.
        let d = TorrentEngine.Options(settings: [
            "downloadLimit": .number(0), "port": .number(80), "shareRatio": .number(0),
            "uploadLimit": .string("12a"), "activeSeeds": .number(-50), "seeding": .string("yes"),
        ])
        XCTAssertEqual(d.session.downloadRateLimit, 0)
        XCTAssertEqual(d.session.listenInterfaces, "0.0.0.0:0,[::]:0")
        XCTAssertNil(d.shareRatioLimit)
        XCTAssertEqual(d.session.uploadRateLimit, 0)
        XCTAssertEqual(d.session.activeDownloads, 0)
        XCTAssertEqual(d.session.activeSeeds, -1)
        XCTAssertTrue(d.seedingEnabled)
        XCTAssertTrue(d.session.enableDHT)
    }

    func testTaskOptionsParseTrackersAndSeeding() {
        let o = TorrentTaskOptions([
            "downloadLimit": .number(10), "sequential": .bool(true), "seeding": .string("off"),
            "trackers": .string("udp://tracker.example:1337/announce, https://t.example/announce\n"
                + "ftp://nope.example/x  udp://tracker.example:1337/announce http:///nohost magnet:?xt=1"),
        ])
        XCTAssertEqual(o.downloadLimit, 10 * 1024)
        XCTAssertEqual(o.uploadLimit, 0)
        XCTAssertTrue(o.sequential)
        XCTAssertEqual(o.seeding, .off)
        XCTAssertEqual(o.trackers, ["udp://tracker.example:1337/announce", "https://t.example/announce"])
        XCTAssertEqual(TorrentTaskOptions([:]), TorrentTaskOptions())
        let many = (0..<80).map { "udp://t\($0).example:1/announce" }.joined(separator: " ")
        XCTAssertEqual(TorrentTaskOptions.trackers(from: many).count, TorrentTaskOptions.maxTrackers)
    }

    /// The options a task keeps in its descriptor, and settings changed while the engine runs.
    func testTaskSeedingOptionAndSettingsChangedWhileRunning() async throws {
        let client = try makeClient()

        // A task whose options say "stop seeding" completes although the engine seeds.
        let first = try await startSeeder(content: try makeContent(name: "one.bin", files: ["": 40_000]))
        let a = try await client.add(torrent: first.torrentData)
        setOptions(["seeding": .string("off"), "sequential": .bool(true), "uploadLimit": .number(8),
                    "trackers": .string("udp://127.0.0.1:9/announce")], of: a, in: client)
        client.engine.connectPeer(a, host: "127.0.0.1", port: first.port)
        try await waitUntil("a completes") { client.store.task(a)?.state == .completed }
        XCTAssertFalse(client.engine.isInSession(a))

        // Another seeds, until seeding is turned off in the settings.
        let second = try await startSeeder(content: try makeContent(name: "two.bin", files: ["": 40_000]))
        let b = try await client.add(torrent: second.torrentData)
        client.engine.connectPeer(b, host: "127.0.0.1", port: second.port)
        try await waitUntil("b seeds") { client.store.task(b)?.state == .seeding }
        var options = client.engine.options
        options.seedingEnabled = false
        client.engine.apply(options)
        try await waitUntil("b stops seeding") { client.store.task(b)?.state == .completed }
        XCTAssertFalse(client.engine.isInSession(b))

        // Seeding by hand still works, whatever the settings say, and stays on.
        client.engine.startSeeding(b)
        try await waitUntil("b seeds again") { client.store.task(b)?.state == .seeding }
        try await sleep(1.5)
        XCTAssertEqual(client.store.task(b)?.state, .seeding)

        // The listen port changes in place.
        let probe = try TorrentSession(settings: .localOnly())
        let free = probe.listenPort
        probe.shutdown()
        XCTAssertNotEqual(free, 0)
        options.session.listenInterfaces = "127.0.0.1:\(free)"
        client.engine.apply(options)
        try await waitUntil("listening on the new port") { client.engine.listenPort == free }
    }

    /// What a task's page shows of a torrent and does to it, by the interface every engine has.
    func testTheTasksPage() async throws {
        let client = try makeClient(), coordinator = TaskCoordinator(store: client.store, layout: client.layout)
        coordinator.register(client.engine)
        let files = ["a.bin": 70_000, "b.bin": 90_000, "c.bin": 50_000]
        let content = try makeContent(name: "Album", files: files), seeder = try await startSeeder(content: content)
        let id = try await client.add(torrent: seeder.torrentData), folder = client.layout.downloadsRoot.appendingPathComponent("Album", isDirectory: true)
        client.engine.connectPeer(id, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("it seeds") { client.store.task(id)?.state == .seeding }
        let says = try XCTUnwrap(client.store.liveProgress[id])
        XCTAssertEqual(says.info["magnet"]?.stringValue?.hasPrefix("magnet:?xt=urn:bt"), true, "\(says.info)")
        XCTAssertEqual(Set(says.info.keys), ["state", "error", "peers", "uploaded", "ratio", "magnet"])
        XCTAssertNotNil(says.uploadRate)

        // A file once more while it seeds: only that one, and the task is not done meanwhile. It comes from the seed it had it from, though
        // the two have left each other: who has everything does not stay with another who has.
        try await waitUntil("they have left each other") { client.store.liveProgress[id]?.info["peers"]?.stringValue?.hasPrefix("Peers: 0") == true }
        try await sleep(2)
        let b = try XCTUnwrap(client.store.task(id)?.entries.first { $0.name == "b.bin" })
        XCTAssertTrue(coordinator.canFetchAgain([b.id], of: id))
        coordinator.fetchAgain([b.id], of: id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("b.bin").path))
        XCTAssertNotEqual(client.store.task(id)?.state, .seeding)
        try await waitUntil("it is here again") { client.store.task(id)?.state == .seeding }
        try assertSameFiles(files, source: content, copy: folder)
        XCTAssertNil(client.store.task(id)?.filesAgain)

        // No more seeding: the task says so, and what is worth knowing of it stays.
        coordinator.stopSeeding(id)
        XCTAssertEqual(client.store.task(id)?.state, .completed)
        XCTAssertEqual(client.store.task(id)?.descriptor?.options["seeding"], .string("off"))
        XCTAssertNil(client.store.liveProgress[id])
        XCTAssertEqual(client.store.task(id)?.info?["magnet"], says.info["magnet"])
        try await waitUntil("it has left") { !client.engine.isInSession(id) }

        // A file of a task that is over.
        try await sleep(0.5)
        coordinator.fetchAgain([b.id], of: id)
        try await waitUntil("it is asked for") { client.engine.isInSession(id) }
        try await waitUntil("it is here a third time") { client.store.task(id)?.state == .completed }
        try assertSameFiles(files, source: content, copy: folder)

        // And seeding after all, whatever the settings say.
        var options = client.engine.options
        options.seedingEnabled = false
        client.engine.apply(options)
        try await sleep(0.5)
        coordinator.update(id, .options(["seeding": .string("default")]))
        try await sleep(0.3)
        XCTAssertEqual(client.store.task(id)?.state, .completed, "the settings say no")
        coordinator.update(id, .options(["seeding": .string("on")]))
        try await waitUntil("it seeds again") { client.store.task(id)?.state == .seeding }
        coordinator.update(id, .options(["seeding": .string("off")]))
        try await waitUntil("and stops") { client.store.task(id)?.state == .completed }
    }

    /// A task does not say that it is done before libtorrent has looked at all of it. (Asked of each a moment later than how much came.)
    func testNothingIsCompletedBeforeItIsRight() async throws {
        let client = try makeClient()
        var options = client.engine.options
        options.seedingEnabled = false
        client.engine.apply(options)
        var early: [String] = [], ids: Set<UUID> = []
        let heard = client.store.onTaskChange
        client.store.onTaskChange = { id in
            // (Once the engine is through with what it does now.)
            if ids.contains(id) { Task { if client.store.task(id)?.state == .completed, client.engine.isInSession(id) { early.append(client.store.task(id)?.entries.first?.name ?? "") } } }
            heard?(id)
        }
        var seeders: [Seeder] = []
        for i in 0..<20 { seeders.append(try await startSeeder(content: try makeContent(name: "\(i).bin", files: ["": 3_000_000]))) }
        var added: [(UUID, Int)] = []
        for seeder in seeders { added.append((try await client.add(torrent: seeder.torrentData), seeder.port)) }
        ids = Set(added.map(\.0))
        for (id, port) in added { client.engine.connectPeer(id, host: "127.0.0.1", port: port) }
        func left() -> [String] { ids.filter { client.store.task($0)?.state != .completed }.map { "\(String(describing: client.store.task($0)?.state)) \(String(describing: client.engine.torrentStatus(for: $0)))" } }
        do { try await waitUntil("all complete") { left().isEmpty } } catch {
            // Whose fault is it? (It happened once in 120 runs: two had an address to connect to, and nobody connected for a minute.)
            var told: [String] = []
            for (i, (id, port)) in added.enumerated() where client.store.task(id)?.state != .completed {
                told.append("\(port): answers \(String(describing: Self.answers(port))), gives \(String(describing: seeders[i].session.status(seeders[i].torrent)))")
            }
            told += left()
            try? await waitUntil("all complete, later", timeout: 90) { left().isEmpty }
            return XCTFail("\(told.joined(separator: "\n"))\nlater: \(left())")
        }
        XCTAssertEqual(early, [])
        XCTAssertTrue(ids.allSatisfy { !client.engine.isInSession($0) })
    }

    // MARK: Helpers

    /// What the coordinator does with changed task options: keep them, then tell the engine.
    private func setOptions(_ values: [String: JSONValue], of id: UUID, in client: Client) {
        client.store.update(id) { task in
            var descriptor = task.effectiveDescriptor
            descriptor.options.merge(values) { _, new in new }
            task.descriptor = descriptor
        }
        client.engine.update(id, .options(values))
    }

    private struct Seeder {
        let session: TorrentSession
        let torrent: TorrentID
        let torrentData: Data
        let port: Int
    }

    @MainActor
    private struct Client {
        let engine: TorrentEngine
        let store: TaskStore
        let layout: StorageLayout
        let coordinator: TaskCoordinator

        var torrentsDir: URL { layout.supportRoot.appendingPathComponent("Torrents", isDirectory: true) }
        func resumeFile(_ id: UUID) -> URL { torrentsDir.appendingPathComponent(id.uuidString + ".resume") }
        /// What torrents that are only asked for their files have here.
        var incoming: [String] { (try? FileManager.default.contentsOfDirectory(atPath: torrentsDir.appendingPathComponent("Incoming").path)) ?? [] }

        /// A file the user picked.
        func offer(_ torrent: Data) async throws -> EnginePlan {
            let folder = layout.supportRoot.appendingPathComponent("in-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("some.torrent")
            try torrent.write(to: file)
            return try await coordinator.workOut(EngineOffer(PickedFile(file, engine: .libtorrent)))
        }

        func start(_ plan: EnginePlan, keep: Set<Int>? = nil, placement: TaskPlacement = TaskPlacement()) throws -> UUID {
            let new = try NewTask([(plan, keep)], source: TaskSource(), placement: placement)
            try coordinator.add(new)
            return new.task.id
        }

        func add(torrent: Data, placement: TaskPlacement = TaskPlacement()) async throws -> UUID {
            try start(try await offer(torrent), placement: placement)
        }

        func add(magnet: String, placement: TaskPlacement = TaskPlacement()) async throws -> UUID {
            try start(try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: magnet)!))), placement: placement)
        }
    }

    private struct Timeout: Error {}

    /// Creates `name` under the seed folder: a folder of `files` (relative paths), or, with the
    /// single key "", one file. Contents are random.
    private func makeContent(name: String, files: [String: Int]) throws -> URL {
        let seedDir = tempRoot.appendingPathComponent("seed-\(UUID().uuidString)", isDirectory: true)
        let root = seedDir.appendingPathComponent(name)
        for (path, size) in files {
            let url = path.isEmpty ? root : root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var generator = SystemRandomNumberGenerator()
            let bytes = (0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }
            try Data(bytes).write(to: url)
        }
        return root
    }

    private func startSeeder(content: URL, uploadLimit: Int = 0, port: Int = 0, v1Only: Bool = false) async throws -> Seeder {
        let data = try TorrentSession.createTorrent(at: content, v1Only: v1Only)
        let session = try TorrentSession(settings: .localOnly(port: port))
        seeders.append(session)
        let torrent = try session.add(TorrentAddParams(torrentData: data,
                                                       savePath: content.deletingLastPathComponent().path,
                                                       uploadLimit: uploadLimit))
        try await waitUntil("seeder ready") { session.status(torrent)?.isSeeding == true }
        let port = session.listenPort
        XCTAssertNotEqual(port, 0)
        return Seeder(session: session, torrent: torrent, torrentData: data, port: port)
    }

    /// Whether somebody listens there; nil: nobody looked.
    private static func answers(_ port: Int) -> Bool? {
        #if canImport(Darwin)
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { close(socket) }
        var address = sockaddr_in()
        (address.sin_family, address.sin_port, address.sin_addr.s_addr) = (sa_family_t(AF_INET), in_port_t(port).bigEndian, inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
        #else
        return nil
        #endif
    }

    private func makeClient(options: TorrentEngine.Options = .localOnly(), layout: StorageLayout? = nil) throws -> Client {
        let root = tempRoot.appendingPathComponent("client-\(UUID().uuidString)", isDirectory: true)
        let layout = layout ?? StorageLayout(downloadsRoot: root.appendingPathComponent("Documents", isDirectory: true),
                                             supportRoot: root.appendingPathComponent("Support", isDirectory: true))
        try FileManager.default.createDirectory(at: layout.downloadsRoot, withIntermediateDirectories: true)
        let store = TaskStore(fileURL: layout.tasksFile)
        let engine = try TorrentEngine(store: store, layout: layout, options: options)
        engines.append(engine)
        let coordinator = TaskCoordinator(store: store, layout: layout, declarations: EngineDeclaration.builtins + [.libtorrent])
        coordinator.register(engine)
        return Client(engine: engine, store: store, layout: layout, coordinator: coordinator)
    }

    private func assertSameFiles(_ files: [String: Int], source: URL, copy: URL,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        for path in files.keys {
            let a = try Data(contentsOf: source.appendingPathComponent(path))
            let b = try Data(contentsOf: copy.appendingPathComponent(path))
            XCTAssertEqual(a.count, b.count, path, file: file, line: line)
            XCTAssertTrue(a == b, "\(path) differs", file: file, line: line)
        }
    }

    private func sleep(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 60,
                           file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for \(what)", file: file, line: line)
                throw Timeout()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

#if !os(Windows)
/// Between two that talk uTP: hands on what each sends, but one packet of the film never, however often it is sent.
private final class LossyWay: @unchecked Sendable {
    let port: Int
    private let near: Int32, far: Int32
    private let lock = NSLock()
    private var isOver = false
    private var count = 0

    /// How often the packet was sent.
    var losses: Int { lock.withLock { count } }

    init(to seeder: Int, losingResets: Bool) throws {
        func loopback(_ port: Int) -> sockaddr_in {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
            return address
        }
        func open() throws -> (Int32, Int) {
            #if canImport(Glibc)
            let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
            #else
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            #endif
            var address = loopback(0), size = socklen_t(MemoryLayout<sockaddr_in>.size), room: Int32 = 1 << 20
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
            let isOpen = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 } }
            guard isOpen else { throw POSIXError(.EADDRNOTAVAIL) }
            return (fd, Int(UInt16(bigEndian: address.sin_port)))
        }
        (near, port) = try open()
        far = try open().0
        let near = near, far = far
        Thread.detachNewThread { [weak self] in
            let other = loopback(seeder)
            var client = sockaddr_in(), bytes = [UInt8](repeating: 0, count: 65536), lost: ArraySlice<UInt8>?, films = 0
            while self?.lock.withLock({ self?.isOver }) == false {
                var both = [pollfd(fd: near, events: Int16(POLLIN), revents: 0), pollfd(fd: far, events: Int16(POLLIN), revents: 0)]
                guard poll(&both, 2, 100) > 0 else { continue }
                for (i, one) in both.enumerated() where one.revents != 0 {
                    var from = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(one.fd, &bytes, bytes.count, 0, $0, &size) } }
                    guard n >= 20 else { continue }
                    if i == 0 { client = from } else {
                        // Its kind (0: data, 3: reset), the connection and its number.
                        let kind = bytes[0] >> 4, name = bytes[2..<4] + bytes[16..<18]
                        if kind == 0, n > 500 { films += 1 }
                        if kind == 0, films == 300, lost == nil { lost = name }
                        if kind == 0, name == lost { self?.lock.withLock { self?.count += 1 }; continue }
                        if kind == 3, losingResets { continue }
                    }
                    var next = i == 0 ? other : client
                    _ = withUnsafeMutablePointer(to: &next) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(i == 0 ? far : near, bytes, n, 0, $0, size) } }
                }
            }
            close(near)
            close(far)
        }
    }

    func stop() { lock.withLock { isOver = true } }
}
#endif
