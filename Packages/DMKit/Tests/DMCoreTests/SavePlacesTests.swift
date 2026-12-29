@testable import DMCore
import DMTestSupport
import XCTest
#if canImport(Android)
import Android
#endif

/// Downloads to a folder outside the app's own space, as on an external disk. TEST_DISK: a folder on a real one, to try it there.
@MainActor
final class SavePlacesTests: XCTestCase {
    private var root: URL!, disk: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var server: TestHTTPServer!
    private var place: SavePlaces.Place!
    private let fm = FileManager.default
    private nonisolated static let film = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 8) })
    /// The ranges the server was asked for, and whether it holds back most of what it was asked for.
    /// The server has a thread for each connection.
    private nonisolated let said = Said()
    private var asked: [String] { get { said.asked } set { said.asked = newValue } }
    private var stalls: Bool { get { said.stalls } set { said.stalls = newValue } }

    override func setUp() async throws {
        TaskCoordinator.diskInterval = 0.1
        root = fm.temporaryDirectory.appendingPathComponent("places-\(UUID().uuidString)")
        disk = (ProcessInfo.processInfo.environment["TEST_DISK"].map { URL(fileURLWithPath: $0) } ?? root).appendingPathComponent("disk-\(UUID().uuidString)")
        try fm.createDirectory(at: disk, withIntermediateDirectories: true)
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared))
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared, ref: .libcurl, timeout: 10))
        place = try layout.places.add(disk)
        server = try TestHTTPServer { [said] request in
            let stalls = said.note(request.headers["range"] ?? "")
            let from = request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0 != "-" }) } ?? 0
            let body = Self.film[from...]
            return .init(status: from > 0 ? 206 : 200, headers: [("ETag", "\"1\""), ("Accept-Ranges", "bytes")]
                + (from > 0 ? [("Content-Range", "bytes \(from)-\(Self.film.count - 1)/\(Self.film.count)")] : []),
                         body: Data(body), stallAfter: stalls ? 200_000 : nil, stallSeconds: 8)
        }
    }

    override func tearDown() async throws {
        TaskCoordinator.diskInterval = 3
        server.stop()
        try? fm.removeItem(at: root)
        try? fm.removeItem(at: disk)
    }

    private final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var ranges: [String] = [], holdsBack = false
        var asked: [String] { get { lock.withLock { ranges } } set { lock.withLock { ranges = newValue } } }
        var stalls: Bool { get { lock.withLock { holdsBack } } set { lock.withLock { holdsBack = newValue } } }
        func note(_ range: String) -> Bool { lock.withLock { ranges.append(range); return holdsBack } }
    }

    private func task(_ name: String = "film.bin", kind: TaskKind = .file, size: Int64? = nil) -> DownloadTask {
        let request = TaskRequest(url: URL(string: server.baseURL + "/" + name)!)
        var task = DownloadTask(title: name, kind: kind, engine: .http, folderName: kind == .folder ? "Pack" : nil,
                                entries: [TaskEntry(name: name, request: request, expectedBytes: size)])
        task.outside = place.id
        return task
    }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out: \(what); \(store.tasks.map { ($0.state, $0.entries.map(\.error)) })") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private var there: [String] { (try? fm.subpathsOfDirectory(atPath: disk.path))?.filter { !$0.contains("._") }.sorted() ?? [] }

    func testAFileGoesStraightToTheDisk() async throws {
        stalls = true
        var film = task()
        film.directory = "Movies"
        coordinator.add(film)
        XCTAssertEqual(store.task(film.id)?.engine, .libcurl, "the system would keep it on its own disk until it is whole")
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        XCTAssertEqual(there, [".indium", ".indium/\(place.id.uuidString)", ".indium/\(place.id.uuidString)/\(film.entries[0].id.uuidString).part"])
        XCTAssertFalse(fm.fileExists(atPath: layout.stagingDir.path))
        stalls = false
        coordinator.pause(film.id)
        coordinator.resume(film.id)
        try await wait("done") { store.task(film.id)?.state == .completed }
        XCTAssertEqual(there, ["Movies", "Movies/film.bin"])
        XCTAssertEqual(try Data(contentsOf: disk.appendingPathComponent("Movies/film.bin")), Self.film)
        XCTAssertEqual(store.task(film.id)?.entries[0].savedPath, "Movies/film.bin")

        coordinator.delete(film.id, deleteFiles: true)
        XCTAssertEqual(there, ["Movies"])
    }

    func testAnUnpluggedDiskIsWaitedFor() async throws {
        stalls = true
        let film = task()
        coordinator.add(film)
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        layout.places.unplugged = [place.id]
        try await wait("it waits") { store.task(film.id)?.state == .needsUser }
        XCTAssertEqual(store.task(film.id)?.trouble, "\"\(place.name)\" isn't connected")
        XCTAssertEqual(store.task(film.id)?.waitsForDisk, true)
        // Starting it changes nothing while the disk is away.
        coordinator.resume(film.id)
        try await wait("it still waits") { store.task(film.id)?.state == .needsUser && store.task(film.id)?.waitsForDisk == true }
        stalls = false
        asked = []
        layout.places.unplugged = []
        try await wait("done") { store.task(film.id)?.state == .completed }
        XCTAssertEqual(asked, ["bytes=200000-"], "it goes on where it was")
        XCTAssertEqual(try Data(contentsOf: disk.appendingPathComponent("film.bin")), Self.film)
        XCTAssertNil(store.task(film.id)?.waitsForDisk)
    }

    /// The app was ended while the disk was away, and is launched before it is back.
    func testAnUnpluggedDiskIsWaitedForAfterALaunch() async throws {
        stalls = true
        let film = task()
        coordinator.add(film)
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        layout.places.unplugged = [place.id]
        try await wait("it waits") { store.task(film.id)?.waitsForDisk == true }
        store.saveNow()
        stalls = false
        asked = []

        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.appWillEnterForeground()
        layout.places.unplugged = []
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.task(film.id)?.waitsForDisk, true, "its engine is not there yet")
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared, ref: .libcurl, timeout: 10))
        try await wait("done") { store.task(film.id)?.state == .completed }
        XCTAssertEqual(asked, ["bytes=200000-"], "it goes on where it was")
        XCTAssertEqual(try Data(contentsOf: disk.appendingPathComponent("film.bin")), Self.film)
    }

    #if os(macOS)
    /// A disk that really goes, and comes back. TEST_IMAGE: a disk image to do it with, not attached.
    func testADiskIsPulledOut() async throws {
        guard let image = ProcessInfo.processInfo.environment["TEST_IMAGE"] else { throw XCTSkip("no TEST_IMAGE") }
        func hdiutil(_ words: String...) throws -> String {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            (process.arguments, process.standardOutput, process.standardError) = (words, output, FileHandle.nullDevice)
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return text
        }
        func attach() async throws -> URL {
            for _ in 0..<20 {
                let text = try hdiutil("attach", "-nobrowse", image)
                if let place = text.range(of: "/Volumes/") { return URL(fileURLWithPath: String(text[place.lowerBound...].prefix { $0 != "\n" })) }
                try await Task.sleep(nanoseconds: 500_000_000) // it is still being let go of
            }
            throw XCTSkip("the image can't be attached")
        }
        let volume = try await attach()
        defer { _ = try? hdiutil("detach", "-force", volume.path) }
        let real = try layout.places.add(volume)
        stalls = true
        var film = task("pulled-\(UUID().uuidString).bin")
        film.outside = real.id
        coordinator.add(film)
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        _ = try hdiutil("detach", "-force", volume.path)
        try await wait("it waits") { store.task(film.id)?.waitsForDisk == true }
        XCTAssertEqual(store.task(film.id)?.trouble, "\"\(real.name)\" isn't connected")
        stalls = false
        asked = []
        let again = try await attach()
        XCTAssertEqual(again, volume)
        try await wait("done") { store.task(film.id)?.state == .completed }
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked.first?.hasPrefix("bytes=") == true, "it goes on with what is there: \(asked)")
        let file = volume.appendingPathComponent(film.title)
        XCTAssertEqual(try Data(contentsOf: file), Self.film)
        XCTAssertFalse(fm.fileExists(atPath: volume.appendingPathComponent(".indium/\(real.id.uuidString)").path))
        try fm.removeItem(at: file)
    }
    #endif

    func testAPausedOneStaysPausedWhenItsDiskIsBack() async throws {
        stalls = true
        let film = task()
        coordinator.add(film)
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        layout.places.unplugged = [place.id]
        try await wait("it waits") { store.task(film.id)?.waitsForDisk == true }
        coordinator.pause(film.id)
        layout.places.unplugged = []
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNotEqual(store.task(film.id)?.state, .downloading)
    }

    func testWhatHasNoRoomDoesNotBegin() async throws {
        let film = task(size: 1 << 60)
        coordinator.add(film)
        XCTAssertEqual(store.task(film.id)?.state, .needsUser)
        let most = FolderAbilities(of: disk).maxFile
        XCTAssertTrue(store.task(film.id)?.trouble?.hasPrefix(most == nil ? "Not enough space: " : "\"film.bin\" is too large") == true, store.task(film.id)?.trouble ?? "")
        XCTAssertEqual(asked, [])
        if let most { XCTAssertEqual(layout.obstacle(task(size: most + 1)), .tooLarge("film.bin", most)) }
    }

    func testItGoesOnWhenThereIsRoomAgain() async throws {
        let film = task(size: FolderAbilities(of: disk).maxFile ?? 1 << 60)
        coordinator.add(film)
        XCTAssertEqual(store.task(film.id)?.state, .needsUser)
        XCTAssertEqual(asked, [])
        store.update(film.id) { $0.entries[0].expectedBytes = Int64(Self.film.count) }
        try await wait("done") { store.task(film.id)?.state == .completed }
        XCTAssertNil(store.task(film.id)?.waitsForDisk)
    }

    /// A loose plug: the engine fails, and the disk is back before anybody looks.
    func testADiskThatIsGoneForAMoment() async throws {
        TaskCoordinator.diskInterval = 1.5
        stalls = true
        let film = task()
        coordinator.add(film)
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        coordinator.pause(film.id)
        stalls = false
        layout.places.unplugged = [place.id]
        store.update(film.id) { ($0.entries[0].state, $0.entries[0].error) = (.failed, "input/output error") }
        try await Task.sleep(nanoseconds: 100_000_000)
        layout.places.unplugged = []
        try await wait("done") { store.task(film.id)?.state == .completed }
        XCTAssertEqual(try Data(contentsOf: disk.appendingPathComponent("film.bin")), Self.film)
    }

    /// What the disk did not take after all comes again, also when the app was ended in between.
    func testWhatTheDiskRefusedIsNotHere() throws {
        let file = disk.appendingPathComponent("a.part"), record = disk.appendingPathComponent("a.json")
        func made(_ parts: FileParts) { parts.keep(.init(url: URL(string: "http://a.test/a")!, method: "GET", validator: "x")) }
        // In its order.
        try Data(count: 100).write(to: file)
        var parts = FileParts(file, record: record)
        made(parts)
        parts.know(size: 1000, gives: true)
        parts.grew(to: 100)
        try Data(count: 300).write(to: file)
        parts.wrote(200)
        XCTAssertEqual([parts.received, parts.unsettled], [300, 200])
        parts.lostSome()
        XCTAssertEqual([parts.received, parts.unsettled, parts.position], [100, 0, 100])
        parts.save()
        XCTAssertEqual(FileParts(file, record: record).received, 100)
        parts.wrote(50)
        parts.settled()
        parts.lostSome()
        XCTAssertEqual(parts.received, 150)

        // With something left out.
        try Data(count: 1000).write(to: file)
        try Data(#"{ "url": "http://a.test/a", "method": "GET", "validator": "x", "size": 1000, "parts": [[0, 100], [500, 600]] }"#.utf8).write(to: record)
        parts = FileParts(file, record: record)
        parts.begins(HTTPBody(BodyBuffer(left: {})) {}, at: 600)
        parts.wrote(100)
        XCTAssertEqual(parts.received, 300)
        parts.lostSome()
        parts.save()
        XCTAssertEqual(parts.received, 200)
        XCTAssertEqual(FileParts(file, record: record).received, 200)
        XCTAssertNoThrow(try FileHandle(forWritingTo: file).settle())
    }

    func testFoldersOfTwoDisksAreNotOne() async throws {
        let pack = task(kind: .folder)
        var own = task(kind: .folder)
        own.outside = nil
        for one in [own, pack] { coordinator.add(one) }
        XCTAssertEqual(store.tasks.map(\.folderName), ["Pack", "Pack"])
        XCTAssertEqual(coordinator.folder(for: pack).path, disk.appendingPathComponent("Pack").path)
        coordinator.add(task(kind: .folder))
        XCTAssertEqual(store.tasks.first?.folderName, "Pack (1)")
        XCTAssertThrowsError(try coordinator.checkFolder("Pack", in: place.id))
        XCTAssertNoThrow(try coordinator.checkFolder("Other", in: place.id))
        layout.places.unplugged = [place.id]
        XCTAssertThrowsError(try coordinator.checkFolder("Other", in: place.id))
    }

    func testItMovesToAnotherDiskUntilItHasBegun() async throws {
        stalls = true
        var film = task()
        film.outside = nil
        coordinator.maxConcurrent = 1
        coordinator.add(task("first.bin"))
        coordinator.add(film)
        XCTAssertEqual(store.task(film.id)?.isWaitingInQueue, true)
        try coordinator.edit(film.id, TaskPlacement(directory: "New", outside: place.id))
        XCTAssertEqual(store.task(film.id)?.outside, place.id)
        XCTAssertEqual(store.task(film.id)?.engine, .libcurl)
        coordinator.maxConcurrent = 0
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        XCTAssertThrowsError(try coordinator.edit(film.id, TaskPlacement(directory: nil, outside: nil)))
        XCTAssertNoThrow(try coordinator.edit(film.id, TaskPlacement(directory: "Other", outside: place.id)))
    }

    func testAPlaceIsRemembered() throws {
        XCTAssertEqual(try layout.places.add(disk).id, place.id, "one folder is one place")
        let later = SavePlaces(file: layout.supportRoot.appendingPathComponent("places.json"))
        XCTAssertEqual(later.all, [place])
        XCTAssertEqual(later.url(place.id)?.resolvingSymlinksInPath().path, disk.resolvingSymlinksInPath().path)
        later.remove(place.id)
        XCTAssertNil(later.url(place.id))
        XCTAssertEqual(SavePlaces(file: layout.supportRoot.appendingPathComponent("places.json")).all, [])

        let locked = root.appendingPathComponent("locked")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        // Nothing is locked for root.
        if try setReadOnly(locked, true) { XCTAssertThrowsError(try later.add(locked)) }
        try setReadOnly(locked, false)
    }

    /// Its task was deleted while the disk was away. What another device left there is not this app's.
    func testWhatIsLeftOfDeletedTasksGoes() async throws {
        stalls = true
        let film = task()
        coordinator.add(film)
        try await wait("the first part") { store.task(film.id)?.receivedBytes ?? 0 >= 200_000 }
        layout.places.unplugged = [place.id]
        try await wait("it waits") { store.task(film.id)?.waitsForDisk == true }
        coordinator.delete(film.id, deleteFiles: true)
        let others = disk.appendingPathComponent(".indium/\(UUID().uuidString)")
        try fm.createDirectory(at: others, withIntermediateDirectories: true)
        layout.places.unplugged = []
        let own = disk.appendingPathComponent(".indium/\(place.id.uuidString)")
        try fm.createDirectory(at: own, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: own.appendingPathComponent("\(film.entries[0].id.uuidString).part"))
        coordinator.appWillEnterForeground()
        XCTAssertEqual(there, [".indium", ".indium/" + others.lastPathComponent])
    }

    func testTransfersGoByPlace() async throws {
        let ledger = TransferLedger(fileURL: nil), own = TransferLedger(fileURL: nil)
        let direct = HTTPTransferService(ledger: ledger, transport: URLSessionTransport.shared) { [unowned self] in layout.staging(for: store.task($0.taskID)!) }
        let system = HTTPTransferService(ledger: own, transport: URLSessionTransport.shared, stagingDir: layout.stagingDir)
        let both = TransfersByPlace(own: system, outside: direct) { [unowned self] in store.task($0)?.outside != nil }
        coordinator.transfers = both
        let outside = task(kind: .folder)
        var inside = task(kind: .folder)
        inside.outside = nil
        [outside, inside].forEach(store.add)
        stalls = true
        for one in [outside, inside] {
            _ = try coordinator.engine(one.id, transfer: TransferOrder(request: .request(one.entries[0].request), file: "a/b.bin"))
        }
        XCTAssertEqual(ledger.records.count, 1)
        XCTAssertEqual(own.records.count, 1)
        XCTAssertTrue(both.needsForeground(taskID: outside.id))
        try await wait("the first part of both") { [outside, inside].allSatisfy { both.statuses(taskID: $0.id).first?.receivedBytes ?? 0 >= 200_000 } }
        XCTAssertTrue(there.contains { $0.hasPrefix(".indium/\(place.id.uuidString)/transfer-") }, "\(there)")
        both.enterBackground()
        stalls = false
        asked = []
        both.enterForeground()
        try await wait("both are done") { [outside, inside].allSatisfy { both.statuses(taskID: $0.id).first?.phase == .finished } }
        XCTAssertEqual(asked.sorted(), ["bytes=200000-", "bytes=200000-"])
        XCTAssertEqual(try Data(contentsOf: disk.appendingPathComponent("Pack/a/b.bin")), Self.film)
    }

    func testASubtaskWorksOnTheDiskOfItsTask() async throws {
        let pack = task(kind: .folder)
        store.add(pack)
        let child = try coordinator.engine(pack.id, create: SubtaskOrder(files: [ResolvedFile(name: "one.bin", request: pack.entries[0].request)]), handle: nil)
        let made = try XCTUnwrap(store.task(child))
        XCTAssertEqual(made.engine, .libcurl)
        XCTAssertEqual(layout.root(for: made).path, disk.appendingPathComponent(".indium/\(place.id.uuidString)/subtasks/\(child.uuidString)").path)
        try await wait("done") { fm.fileExists(atPath: disk.appendingPathComponent("Pack/one.bin").path) }
        XCTAssertEqual(try Data(contentsOf: disk.appendingPathComponent("Pack/one.bin")), Self.film)
    }
}
