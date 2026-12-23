import DMCore
import XCTest
@testable import TorrentKit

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

        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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
        // Nothing is left behind in the staging area for not-yet-named files.
        try await waitUntil("incoming folder removed") {
            !FileManager.default.fileExists(atPath: client.incoming(taskID).path)
        }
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

    /// 防火牆設定 → L3: libtorrent's own sockets ask it.
    func testTheFirewallDecidesWhichPeersAreReached() async throws {
        defer { Firewall.shared.apply(FirewallRules()) }
        let content = try makeContent(name: "one.bin", files: ["": 200_000])
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        Firewall.shared.apply(FirewallRules(packets: [.init(endpoints: [try XCTUnwrap(FirewallEndpoint("127.0.0.0/8:\(seeder.port)"))])]))
        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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

    func testMagnetFetchesMetadataFromSeeder() async throws {
        let content = try makeContent(name: "movie.mkv", files: ["": 500_000])
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        // A file with the torrent's name already exists: it must survive untouched.
        let existing = client.layout.downloadsRoot.appendingPathComponent("movie.mkv")
        try Data("not a movie".utf8).write(to: existing)

        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent)) + "&x.pe=127.0.0.1:\(seeder.port)"
        let taskID = try client.engine.add(magnet: magnet)
        var task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.title, "movie.mkv") // from the magnet's dn
        if task.entries.first.map(TorrentEngine.isPlaceholder) == true {
            XCTAssertEqual(task.entries.count, 1)
            XCTAssertEqual(task.entries[0].name, TorrentEngine.placeholderName)
            XCTAssertEqual(task.entries[0].state, .downloading)
            XCTAssertEqual(task.state, .downloading)
        }

        try await waitUntil("metadata") {
            client.store.task(taskID)?.entries.contains(where: TorrentEngine.isPlaceholder) == false
        }
        task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.kind, .file)
        XCTAssertNil(task.folderName)
        XCTAssertEqual(task.entries.map(\.name), ["movie (1).mkv"])
        XCTAssertEqual(task.entries[0].expectedBytes, 500_000)
        XCTAssertEqual(task.title, "movie (1).mkv")

        XCTAssertThrowsError(try client.engine.add(magnet: magnet)) { error in
            XCTAssertEqual(error as? TorrentError, .alreadyAdded(taskID))
        }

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

        let taskID = try client.engine.add(torrentFile: seeder.torrentData, selectFiles: true)
        try await waitUntil("waits for a choice") { client.store.task(taskID)?.state == .needsUser }
        var task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.entries.count, 3, "every file is listed to choose from")
        XCTAssertEqual(task.entries.first?.error, TorrentEngine.selectFilesMessage)
        XCTAssertTrue(client.engine.isAwaitingSelection(taskID))
        try await sleep(1)
        XCTAssertEqual(client.store.task(taskID)?.receivedBytes, 0, "nothing is downloaded before the choice")
        XCTAssertEqual(client.store.task(taskID)?.state, .needsUser)

        let wanted = Set(task.entries.filter { $0.name != "b.bin" }.compactMap { TorrentEngine.fileIndex(of: $0) })
        XCTAssertTrue(client.engine.selectFiles(taskID, indices: wanted))
        XCTAssertFalse(client.engine.isAwaitingSelection(taskID))
        // A stopped torrent keeps no peers: the seeder is found once it runs (in the app, by tracker or DHT).
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("the chosen files finish") { client.store.task(taskID)?.state == .seeding }
        task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(Set(task.entries.map(\.name)), ["a.bin", "c.txt"])
        XCTAssertEqual(task.expectedBytes, 301_000)
        let folder = client.layout.downloadsRoot.appendingPathComponent("Pick", isDirectory: true)
        try assertSameFiles(["a.bin": 300_000, "c.txt": 1_000], source: content, copy: folder)
        let skipped = folder.appendingPathComponent("sub/b.bin")
        let skippedSize = (try? FileManager.default.attributesOfItem(atPath: skipped.path)[.size] as? Int) ?? 0
        XCTAssertLessThan(skippedSize, 600_000, "the skipped file is not downloaded")
    }

    /// The new-task window's name and folder (plan section 7), given with the torrent.
    func testAMagnetGoesWhereTheUserPutsIt() async throws {
        let files = ["a.bin": 300_000, "sub/b.bin": 60_000]
        let content = try makeContent(name: "Album", files: files)
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        // The name is taken in the downloads root, not in the folder the user picked.
        try FileManager.default.createDirectory(at: client.layout.downloadsRoot.appendingPathComponent("我的專輯"), withIntermediateDirectories: true)
        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent)) + "&x.pe=127.0.0.1:\(seeder.port)"
        let taskID = try client.engine.add(magnet: magnet, placement: TaskPlacement(title: "給我聽", name: "我的專輯", directory: "Music/../2026"))
        XCTAssertEqual(client.store.task(taskID)?.title, "給我聽")
        try await waitUntil("download finishes and seeds") { client.store.task(taskID)?.state == .seeding }
        let task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.title, "給我聽", "the file list does not take the title back")
        XCTAssertEqual(task.folderName, "我的專輯")
        XCTAssertEqual(task.directory, "Music/2026")
        XCTAssertNil(task.engineState)
        XCTAssertEqual(Set(task.entries.compactMap(\.savedPath)), ["Music/2026/我的專輯/a.bin", "Music/2026/我的專輯/sub/b.bin"])
        let folder = client.layout.downloadsRoot.appendingPathComponent("Music/2026/我的專輯", isDirectory: true)
        try assertSameFiles(files, source: content, copy: folder)
        client.engine.cancel(taskID, deleteFiles: true)
        try await waitUntil("its files are deleted there") { !FileManager.default.fileExists(atPath: folder.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: client.layout.downloadsRoot.appendingPathComponent("我的專輯").path), "not ours")
    }

    /// Added for the window's preview, then named and moved when the user taps 「下載」.
    func testAPreviewedTorrentIsNamedAndMovedBeforeItStarts() async throws {
        let files = ["a.bin": 300_000, "sub/b.bin": 60_000]
        let content = try makeContent(name: "Album", files: files)
        let seeder = try await startSeeder(content: content)
        let client = try makeClient()
        let taskID = try client.engine.add(torrentFile: seeder.torrentData, selectFiles: true)
        XCTAssertTrue(client.engine.place(taskID, TaskPlacement(name: "新名字", directory: "Music")))
        var task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.folderName, "新名字")
        XCTAssertEqual(task.title, "新名字")
        XCTAssertTrue(client.engine.selectFiles(taskID, indices: Set(task.entries.compactMap { TorrentEngine.fileIndex(of: $0) })))
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes and seeds") { client.store.task(taskID)?.state == .seeding }
        task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(Set(task.entries.compactMap(\.savedPath)), ["Music/新名字/a.bin", "Music/新名字/sub/b.bin"])
        try assertSameFiles(files, source: content, copy: client.layout.downloadsRoot.appendingPathComponent("Music/新名字", isDirectory: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: client.layout.downloadsRoot.appendingPathComponent("Album").path))
        XCTAssertFalse(client.engine.place(taskID, TaskPlacement(name: "again")), "finished files stay where they are")
    }

    func testChoosingFilesOfAMagnetSurvivesARelaunch() async throws {
        let files = ["one.bin": 200_000, "two.bin": 200_000]
        let content = try makeContent(name: "Twins", files: files)
        let seeder = try await startSeeder(content: content)
        let layout = StorageLayout(downloadsRoot: tempRoot.appendingPathComponent("Docs-relaunch"),
                                   supportRoot: tempRoot.appendingPathComponent("Support-relaunch"))
        var client = try makeClient(layout: layout)
        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent)) + "&x.pe=127.0.0.1:\(seeder.port)"
        let taskID = try client.engine.add(magnet: magnet, selectFiles: true)
        try await waitUntil("file list") { client.store.task(taskID)?.state == .needsUser }
        XCTAssertEqual(client.store.task(taskID)?.entries.count, 2)

        // The app is closed before the user chooses: the task still waits afterwards.
        client.engine.shutdown()
        client.store.saveNow()
        client = try makeClient(layout: layout)
        client.engine.restore()
        try await waitUntil("still waiting after the relaunch") {
            client.store.task(taskID)?.state == .needsUser && client.engine.isAwaitingSelection(taskID)
        }
        let task = try XCTUnwrap(client.store.task(taskID))
        let one = try XCTUnwrap(task.entries.first { $0.name == "one.bin" }.flatMap { TorrentEngine.fileIndex(of: $0) })
        XCTAssertTrue(client.engine.selectFiles(taskID, indices: [one]))
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("the chosen file finishes") { client.store.task(taskID)?.state == .seeding }
        XCTAssertEqual(client.store.task(taskID)?.entries.map(\.name), ["one.bin"])
        // libtorrent's disk thread is a moment behind the state.
        let copy = layout.downloadsRoot.appendingPathComponent("Twins/one.bin")
        try await waitUntil("on disk") { (try? FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int) == 200_000 }
        try assertSameFiles(["one.bin": 200_000], source: content,
                            copy: layout.downloadsRoot.appendingPathComponent("Twins", isDirectory: true))
    }

    func testPauseAndResume() async throws {
        let files = ["big.bin": 2 * 1_048_576, "small.txt": 5_000]
        let content = try makeContent(name: "Slow", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 256 * 1024)
        let client = try makeClient()
        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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

    func testCancelWithDeleteFiles() async throws {
        let files = ["one.bin": 1_048_576, "two/three.bin": 400_000]
        let content = try makeContent(name: "Doomed", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 128 * 1024)
        let client = try makeClient()
        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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
        XCTAssertFalse(FileManager.default.fileExists(atPath: client.incoming(taskID).path))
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
        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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

    func testRestoreAfterRelaunchKeepsSeedingWithoutDownloading() async throws {
        let files = ["x.bin": 600_000, "y/z.bin": 10_000]
        let content = try makeContent(name: "Keep", files: files)
        let seeder = try await startSeeder(content: content)
        var client = try makeClient()
        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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

    func testRestorePausedPartialDownloadThenFinish() async throws {
        let files = ["part.bin": 1_200_000, "d/e.bin": 30_000]
        let content = try makeContent(name: "Half", files: files)
        let seeder = try await startSeeder(content: content, uploadLimit: 256 * 1024)
        var client = try makeClient()
        // Make the task's folder "Half (1)" so the restored torrent must keep its renamed paths.
        try FileManager.default.createDirectory(at: client.layout.downloadsRoot.appendingPathComponent("Half"),
                                                withIntermediateDirectories: true)
        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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

    func testRestoreMagnetWithoutMetadata() async throws {
        let content = try makeContent(name: "Later", files: ["l.bin": 150_000, "m/n.bin": 2_000])
        let seeder = try await startSeeder(content: content)
        let magnet = try XCTUnwrap(seeder.session.magnetLink(seeder.torrent))
        var client = try makeClient()
        let taskID = try client.engine.add(magnet: magnet) // no peers: stays without metadata
        try await sleep(0.5)
        XCTAssertTrue(client.store.task(taskID)?.entries.contains(where: TorrentEngine.isPlaceholder) == true)
        client.engine.enterBackground()
        XCTAssertEqual(client.store.task(taskID)?.state, .needsForeground)
        client.engine.shutdown()

        client = try makeClient(layout: client.layout)
        client.engine.restore()
        XCTAssertTrue(client.engine.isInSession(taskID))
        XCTAssertEqual(client.store.task(taskID)?.state, .downloading)
        client.engine.connectPeer(taskID, host: "127.0.0.1", port: seeder.port)
        try await waitUntil("download finishes") { client.store.task(taskID)?.state == .seeding }
        let task = try XCTUnwrap(client.store.task(taskID))
        XCTAssertEqual(task.folderName, "Later")
        XCTAssertEqual(task.entries.count, 2)
        try assertSameFiles(["l.bin": 0, "m/n.bin": 0], source: content,
                            copy: client.layout.downloadsRoot.appendingPathComponent("Later", isDirectory: true))
    }

    func testSeedingDisabledCompletesAndLeavesSession() async throws {
        let content = try makeContent(name: "solo.txt", files: ["": 20_000])
        let seeder = try await startSeeder(content: content)
        var options = TorrentEngine.Options.localOnly()
        options.seedingEnabled = false
        let client = try makeClient(options: options)
        let taskID = try client.engine.add(torrentFile: seeder.torrentData)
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

    // MARK: builtin/libtorrent fields

    func testPluginSettingsMakeEngineOptions() {
        let o = TorrentEngine.Options(settings: [
            "downloadLimit": .number(500), "uploadLimit": .string("64"), "maxConnections": .number(80),
            "activeDownloads": .number(-1), "activeSeeds": .number(4), "port": .number(51413),
            "dht": .bool(false), "natpmp": .bool(false), "seeding": .bool(false), "shareRatio": .number(1.5),
        ])
        XCTAssertEqual(o.session.downloadRateLimit, 500 * 1024)
        XCTAssertEqual(o.session.uploadRateLimit, 64 * 1024)
        XCTAssertEqual(o.session.connectionsLimit, 80)
        XCTAssertEqual(o.session.activeDownloads, -1)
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
        let a = try client.engine.add(torrentFile: first.torrentData)
        setOptions(["seeding": .string("off"), "sequential": .bool(true), "uploadLimit": .number(8),
                    "trackers": .string("udp://127.0.0.1:9/announce")], of: a, in: client)
        client.engine.connectPeer(a, host: "127.0.0.1", port: first.port)
        try await waitUntil("a completes") { client.store.task(a)?.state == .completed }
        XCTAssertFalse(client.engine.isInSession(a))

        // Another seeds, until seeding is turned off in the settings.
        let second = try await startSeeder(content: try makeContent(name: "two.bin", files: ["": 40_000]))
        let b = try client.engine.add(torrentFile: second.torrentData)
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

    private struct Client {
        let engine: TorrentEngine
        let store: TaskStore
        let layout: StorageLayout

        var torrentsDir: URL { layout.supportRoot.appendingPathComponent("Torrents", isDirectory: true) }
        func resumeFile(_ id: UUID) -> URL { torrentsDir.appendingPathComponent(id.uuidString + ".resume") }
        func incoming(_ id: UUID) -> URL {
            torrentsDir.appendingPathComponent("Incoming/" + id.uuidString, isDirectory: true)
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

    private func startSeeder(content: URL, uploadLimit: Int = 0) async throws -> Seeder {
        let data = try TorrentSession.createTorrent(at: content)
        let session = try TorrentSession(settings: .localOnly())
        seeders.append(session)
        let torrent = try session.add(TorrentAddParams(torrentData: data,
                                                       savePath: content.deletingLastPathComponent().path,
                                                       uploadLimit: uploadLimit))
        try await waitUntil("seeder ready") { session.status(torrent)?.isSeeding == true }
        let port = session.listenPort
        XCTAssertNotEqual(port, 0)
        return Seeder(session: session, torrent: torrent, torrentData: data, port: port)
    }

    private func makeClient(options: TorrentEngine.Options = .localOnly(), layout: StorageLayout? = nil) throws -> Client {
        let root = tempRoot.appendingPathComponent("client-\(UUID().uuidString)", isDirectory: true)
        let layout = layout ?? StorageLayout(downloadsRoot: root.appendingPathComponent("Documents", isDirectory: true),
                                             supportRoot: root.appendingPathComponent("Support", isDirectory: true))
        try FileManager.default.createDirectory(at: layout.downloadsRoot, withIntermediateDirectories: true)
        let store = TaskStore(fileURL: layout.tasksFile)
        let engine = try TorrentEngine(store: store, layout: layout, options: options)
        engines.append(engine)
        return Client(engine: engine, store: store, layout: layout)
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
