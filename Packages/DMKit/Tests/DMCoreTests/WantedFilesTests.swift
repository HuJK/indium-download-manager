import DMTestSupport
import XCTest
@testable import DMCore

@MainActor
final class WantedFilesTests: XCTestCase {
    private final class Engine: DownloadEngine {
        nonisolated let ref: EngineRef
        let store: TaskStore
        var said: [(UUID, [WantedFile])] = []
        var started: [UUID] = []
        var stopped: [UUID] = []
        var part: ReadablePart?
        init(_ ref: EngineRef, _ store: TaskStore) { (self.ref, self.store) = (ref, store) }
        func start(_ taskID: UUID) {
            started.append(taskID)
            store.update(taskID) { task in for i in task.entries.indices where task.entries[i].state != .completed { task.entries[i].state = .downloading } }
        }
        func pause(_ taskID: UUID) {
            stopped.append(taskID)
            store.update(taskID) { task in for i in task.entries.indices { task.entries[i].state = .paused } }
        }
        func cancel(_ taskID: UUID, deleteFiles: Bool) { store.remove(taskID) }
        func priority(_ taskID: UUID, _ files: [WantedFile]) { said.append((taskID, files)) }
        func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart? {
            part.flatMap { offset < $0.bytes ? ReadablePart(file: $0.file, bytes: $0.bytes - offset) : nil }
        }
    }

    private var root: URL!
    private var layout: StorageLayout { StorageLayout(downloadsRoot: root.appendingPathComponent("Documents"), supportRoot: root.appendingPathComponent("Support")) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wanted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: layout.downloadsRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func make(limit: Int = 0) -> (TaskCoordinator, Engine) {
        let store = TaskStore(fileURL: layout.tasksFile), coordinator = TaskCoordinator(store: store, layout: layout, maxConcurrent: limit)
        let engine = Engine(.http, store)
        coordinator.register(engine)
        return (coordinator, engine)
    }

    private func entry(_ name: String, path: String = "", size: Int64? = 100) -> TaskEntry {
        TaskEntry(name: name, path: path, request: TaskRequest(url: URL(string: "https://a.test/\(name)")!), expectedBytes: size)
    }

    private func folder(_ entries: [TaskEntry], _ name: String = "Show") -> DownloadTask {
        DownloadTask(title: name, kind: .folder, engine: .http, folderName: name, entries: entries)
    }

    // MARK: The list

    func testFoldersCanBeEnteredAndTheUsersOrderIsKept() throws {
        var task = folder([entry("1.mp4", path: "S1"), entry("info.txt"), entry("2.mp4", path: "S1"), entry("3.mp4", path: "S2/x")])
        var files = TaskFiles(task)
        XCTAssertEqual(files.items().map(\.path), ["S1", "S2", "info.txt"])
        XCTAssertEqual(files.items(in: "S1").map(\.name), ["1.mp4", "2.mp4"])
        XCTAssertEqual(files.items(in: "S2").map(\.isFolder), [true])
        XCTAssertEqual(files.all().map(\.path), ["S1/1.mp4", "S1/2.mp4", "S2/x/3.mp4", "info.txt"])

        // As a list says it: the first row dropped behind the second.
        task.fileOrder = files.moved(IndexSet(integer: 0), to: 2, in: "S1")
        files = TaskFiles(task)
        XCTAssertEqual(files.items(in: "S1").map(\.name), ["2.mp4", "1.mp4"])
        XCTAssertEqual(files.items().map(\.path), ["S1", "S2", "info.txt"], "the other folders stay as they are")
        task.fileOrder = files.moved(IndexSet(integer: 2), to: 0)
        files = TaskFiles(task)
        XCTAssertEqual(files.all().map(\.path), ["info.txt", "S1/2.mp4", "S1/1.mp4", "S2/x/3.mp4"])
        XCTAssertEqual(task.entries.map(\.name), ["1.mp4", "info.txt", "2.mp4", "3.mp4"], "the engine's order is another matter")
        // New files come at the end.
        task.entries.append(entry("0.mp4", path: "S1"))
        XCTAssertEqual(TaskFiles(task).items(in: "S1").map(\.name), ["2.mp4", "1.mp4", "0.mp4"])
        // It is saved.
        XCTAssertEqual(try JSONDecoder().decode(DownloadTask.self, from: JSONEncoder().encode(task)).fileOrder, task.fileOrder)
    }

    // MARK: Changes to files

    private func finished(_ coordinator: TaskCoordinator, _ task: DownloadTask, in folder: String? = "Show") throws -> DownloadTask {
        var task = task
        for i in task.entries.indices {
            let saved = [folder, task.entries[i].path, task.entries[i].name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "/"), file = layout.downloadsRoot.appendingPathComponent(saved)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(task.entries[i].name.utf8).write(to: file)
            task.entries[i].savedPath = saved
            task.entries[i].state = .completed
        }
        coordinator.store.add(task)
        return task
    }

    func testRenamingMovesTheFileAndKeepsTheRest() throws {
        let (coordinator, _) = make()
        let task = try finished(coordinator, folder([entry("1.mp4", path: "S1"), entry("2.mp4", path: "S1")]))
        try coordinator.renameFile(task.entries[0].id, of: task.id, to: "One/two.mp4")
        let one = try XCTUnwrap(coordinator.store.task(task.id)?.entries[0])
        XCTAssertFalse(one.name.contains("/"))
        XCTAssertEqual(one.savedPath, "Show/S1/\(one.name)")
        XCTAssertNotNil(coordinator.finishedFile(one, of: task))
        XCTAssertThrowsError(try coordinator.renameFile(task.entries[1].id, of: task.id, to: one.name)) { XCTAssertEqual($0 as? FileNameError, .taken(one.name)) }
        XCTAssertThrowsError(try coordinator.renameFile(task.entries[1].id, of: task.id, to: "  ")) { XCTAssertEqual($0 as? FileNameError, .empty) }

        try coordinator.renameFolder("S1", of: task.id, to: "Season")
        XCTAssertEqual(coordinator.store.task(task.id)?.entries.map(\.savedPath), ["Show/Season/\(one.name)", "Show/Season/2.mp4"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.downloadsRoot.appendingPathComponent("Show/S1").path), "the empty folder goes")
    }

    func testAnUnfinishedFileIsRenamedOnlyWhereTheEngineCan() throws {
        let (coordinator, _) = make()
        let task = folder([entry("1.mp4"), entry("2.mp4")])
        coordinator.store.add(task)
        XCTAssertFalse(coordinator.canChange(task.entries[0].id, of: task.id))
        XCTAssertThrowsError(try coordinator.renameFile(task.entries[0].id, of: task.id, to: "x.mp4")) { XCTAssertEqual($0 as? FileNameError, .unfinished) }
        let single = DownloadTask(title: "a.mp4", kind: .file, engine: .http, entries: [entry("a.mp4")])
        coordinator.store.add(single)
        try coordinator.renameFile(single.entries[0].id, of: single.id, to: "b.mp4")
        XCTAssertEqual(coordinator.store.task(single.id)?.finalName, "b.mp4")
        XCTAssertEqual(coordinator.store.task(single.id)?.title, "b.mp4")
    }

    func testAFinishedFileTaskIsRenamedWithItsTitle() throws {
        let (coordinator, _) = make()
        let task = try finished(coordinator, DownloadTask(title: "a.mp4", kind: .file, engine: .http, entries: [entry("a.mp4")]), in: nil)
        try coordinator.renameFile(task.entries[0].id, of: task.id, to: "b.mp4")
        let now = try XCTUnwrap(coordinator.store.task(task.id))
        XCTAssertEqual([now.title, now.entries[0].name, now.entries[0].savedPath], ["b.mp4", "b.mp4", "b.mp4"])
        XCTAssertNotNil(coordinator.finishedFile(now.entries[0], of: now))
    }

    func testDeletingFilesTakesThemOutOfTheTaskAndTheLastOneTakesTheTask() throws {
        let (coordinator, _) = make()
        let task = try finished(coordinator, folder([entry("1.mp4", path: "S1"), entry("2.mp4")]))
        coordinator.deleteFiles([task.entries[0].id], of: task.id)
        XCTAssertEqual(coordinator.store.task(task.id)?.entries.map(\.name), ["2.mp4"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.downloadsRoot.appendingPathComponent("Show/S1").path))
        // Its engine goes on reporting it.
        coordinator.engine(task.id, files: [EngineFileInfo(path: "S1/1.mp4", size: 100, receivedBytes: 100), EngineFileInfo(path: "2.mp4", size: 100, receivedBytes: 100)])
        XCTAssertEqual(coordinator.store.task(task.id)?.entries.map(\.name), ["2.mp4"])
        coordinator.deleteFiles([task.entries[1].id], of: task.id)
        XCTAssertNil(coordinator.store.task(task.id))
    }

    // MARK: What plays

    func testEnginesHearWhatPlaysAndWhatComesNext() throws {
        let (coordinator, engine) = make()
        let task = folder([entry("1.mp4", path: "S1"), entry("2.mp4", path: "S1")])
        coordinator.add(task)
        coordinator.want([(task.id, task.entries[1].id), (task.id, task.entries[0].id)])
        XCTAssertEqual(engine.said.last?.1, [WantedFile(entry: task.entries[1].id, path: "S1/2.mp4", rank: 1, ranges: [0..<100]), WantedFile(entry: task.entries[0].id, path: "S1/1.mp4", rank: 2, ranges: [0..<100])])
        XCTAssertEqual(coordinator.startMessage(for: task).wanted.map(\.rank), [1, 2], "an engine that starts again hears it")
        coordinator.want([])
        XCTAssertEqual(engine.said.last?.1, [])
    }

    /// Always the whole of what is needed soon: where the reading went on or left, the old part is gone.
    func testEnginesHearWhatIsNeededSoon() throws {
        let (coordinator, engine) = make()
        let film = 900 << 20 as Int64, task = folder([entry("1.mkv", size: film), entry("2.mkv", size: film), entry("3.mkv", size: nil)])
        coordinator.add(task)
        func mb(_ from: Int64, _ to: Int64) -> Range<Int64> { from << 20..<to << 20 }
        var now: [Range<Int64>]? { engine.said.last?.1.first?.ranges }
        let first = ArrivingFile(coordinator, task: task.id, entry: task.entries[0].id), (a, b, c, d) = (UUID(), UUID(), UUID(), UUID())
        coordinator.want([(task.id, task.entries[0].id), (task.id, task.entries[1].id)])
        XCTAssertEqual(now, [mb(0, 4), mb(899, 900), mb(4, 32)], "its start, its end, and more")
        XCTAssertEqual(engine.said.last?.1.last?.ranges, [mb(0, 4), mb(899, 900)], "the next one can begin")

        var count = engine.said.count
        coordinator.reads(first, at: 0, by: a, waits: false)
        coordinator.reads(first, at: 3 << 20, by: a, waits: false)
        coordinator.reads(ArrivingFile(coordinator, task: task.id, entry: task.entries[1].id), at: 600 << 20, by: b, waits: false)
        XCTAssertEqual(engine.said.count, count, "nothing new, and only what plays now counts")
        coordinator.reads(first, at: 4 << 20, by: a, waits: false)
        XCTAssertEqual(now, [mb(4, 8), mb(899, 900), mb(8, 36)])
        XCTAssertEqual(coordinator.startMessage(for: task).wanted.first?.ranges, now, "an engine that starts again hears it")

        // The index at the end, and back.
        coordinator.reads(first, at: 899 << 20, by: b, waits: false)
        XCTAssertEqual(now, [mb(899, 900), mb(4, 36)])
        count = engine.said.count
        coordinator.stopsReading(first, by: b, finished: true)
        // Two that read side by side.
        coordinator.reads(first, at: 5 << 20, by: c, waits: false)
        XCTAssertEqual(engine.said.count, count)
        coordinator.stopsReading(first, by: c, finished: false)
        XCTAssertEqual(engine.said.count, count, "the other one still needs it")

        // The user goes elsewhere: the reader leaves, another one comes.
        coordinator.stopsReading(first, by: a, finished: false)
        XCTAssertEqual(engine.said.count, count, "it is told with where it goes on")
        coordinator.reads(first, at: 500 << 20, by: c, waits: false)
        XCTAssertEqual(now, [mb(500, 504), mb(899, 900), mb(504, 532)])
        // In the other order.
        coordinator.reads(first, at: 700 << 20, by: d, waits: false)
        XCTAssertEqual(now?.first, mb(700, 704))
        XCTAssertEqual(now?.contains(mb(500, 504)), true)
        coordinator.stopsReading(first, by: c, finished: false)
        XCTAssertEqual(now, [mb(700, 704), mb(899, 900), mb(704, 732)])
        // One that had all it came for: the next goes on there.
        coordinator.stopsReading(first, by: d, finished: true)
        coordinator.reads(first, at: 703 << 20, by: a, waits: false)
        coordinator.reads(first, at: 704 << 20, by: a, waits: false)
        XCTAssertEqual(now, [mb(704, 708), mb(899, 900), mb(708, 736)])

        // Where somebody waits, what nobody reads any more is not kept.
        coordinator.stopsReading(first, by: a, finished: true)
        coordinator.reads(first, at: 300 << 20, by: b, waits: false)
        XCTAssertEqual(now, [mb(300, 304), mb(704, 708), mb(899, 900), mb(304, 332), mb(708, 736)])
        coordinator.reads(first, at: 301 << 20, by: b, waits: true)
        XCTAssertEqual(now, [mb(300, 304), mb(899, 900), mb(304, 332)])

        // Another one comes next: what plays now is needed as before.
        coordinator.want([(task.id, task.entries[0].id), (task.id, task.entries[2].id)])
        XCTAssertEqual(now, [mb(300, 304), mb(899, 900), mb(304, 332)])
        XCTAssertEqual(engine.said.last?.1.last?.ranges, [mb(0, 4)], "nobody knows where it ends")
        coordinator.want([(task.id, task.entries[2].id)])
        XCTAssertEqual(now, [mb(0, 32)])
        coordinator.want([(task.id, task.entries[0].id)])
        XCTAssertEqual(now, [mb(0, 4), mb(899, 900), mb(4, 32)], "from its start again")
        coordinator.want([])
        XCTAssertEqual(engine.said.last?.1, [])
        XCTAssertTrue(coordinator.reading.isEmpty)
    }

    /// Played by time: the file has no place for what is not recorded yet.
    func testEnginesHearTimesWhereAFilmIsPlayedByTime() throws {
        let (coordinator, engine) = make()
        let task = folder([entry("1.mp4", size: nil), entry("2.mp4", size: nil)]), film = ArrivingFile(coordinator, task: task.id, entry: task.entries[0].id)
        coordinator.add(task)
        coordinator.want([(task.id, task.entries[0].id)])
        XCTAssertEqual(engine.said.last?.1.first?.ranges, [0..<32 << 20], "nothing is here yet: it is read from its start")
        engine.part = ReadablePart(file: root, bytes: 50)
        coordinator.engine(task.id, files: [EngineFileInfo(path: "1.mp4", film: FilmTimes(span: 0..<100))])
        XCTAssertEqual(film.film?.span, 0..<100)
        film.waits(at: [60])
        XCTAssertEqual(engine.said.last?.1, [WantedFile(entry: task.entries[0].id, path: "1.mp4", rank: 1, times: [60..<100])])
        let count = engine.said.count
        film.waits(at: [60])
        film.waits(at: [])
        XCTAssertEqual(engine.said.count, count, "nothing new")
        film.waits(at: [30, 90])
        XCTAssertEqual(engine.said.last?.1.first?.times, [30..<40, 90..<100, 40..<90])
        // Another one comes next: this one is needed as before.
        coordinator.want([(task.id, task.entries[0].id), (task.id, task.entries[1].id)])
        XCTAssertEqual(engine.said.last?.1.map(\.times), [[30..<40, 90..<100, 40..<90], []])
        XCTAssertEqual(engine.said.last?.1.map(\.ranges), [[], []])
        coordinator.want([(task.id, task.entries[1].id)])
        XCTAssertEqual(engine.said.last?.1.map(\.times), [[]])
    }

    /// The rule engines go by: what is wanted, what follows, what was left out; and then nothing is missing.
    func testWhatIsMissingComesInTheEnd() {
        var parts = Parts([0..<10]), went: [Range<Int>] = [], at = 10
        func go(_ wanted: [Range<Int>], until: Int = .max) {
            while let next = parts.next(in: 0..<100, wanted: wanted, at: at), next.lowerBound < until {
                let part = next.lowerBound..<min(next.upperBound, until)
                if went.last?.upperBound == part.lowerBound { went[went.count - 1] = went.last!.lowerBound..<part.upperBound } else { went.append(part) }
                parts.add(part)
                at = part.upperBound
                if at == until { break }
            }
        }
        go([60..<65], until: 80)
        go([30..<35])
        XCTAssertEqual(went, [60..<80, 30..<60, 80..<100, 10..<30])
        XCTAssertEqual(parts.here, [0..<100])
        XCTAssertNil(parts.next(in: 0..<100, wanted: [3..<5], at: 0))
        XCTAssertEqual(Parts([5..<8, 1..<3, 3..<4, 7..<12]).here, [1..<4, 5..<12])
        XCTAssertEqual(Parts([1..<4, 5..<12]).missing(in: 2..<20), [4..<5, 12..<20])
        XCTAssertEqual(Parts<Int>().missing(in: 0..<3), [0..<3])
    }

    func testAFilmInSeconds() {
        XCTAssertEqual(FilmTimes(.object(["to": .number(60), "lost": .array([.array([.number(7), .number(9)]), .array([.number(3)])])])), FilmTimes(span: 0..<60, lost: [7..<9]))
        XCTAssertEqual(FilmTimes(.object(["from": .number(5), "to": .number(60), "live": .bool(true)])), FilmTimes(span: 5..<60, isLive: true))
        XCTAssertNil(FilmTimes(.object(["to": .number(0)])))
        XCTAssertNil(FilmTimes(nil))
    }

    func testPartsAreNamedOnce() {
        XCTAssertEqual(WantedFile.ranges(at: [2 << 20, 0], size: 7 << 20, plays: true), [2 << 20..<6 << 20, 0..<2 << 20, 6 << 20..<7 << 20])
        XCTAssertEqual(WantedFile.ranges(at: [50], size: 50, plays: true), [])
        XCTAssertEqual(WantedFile.json([WantedFile(entry: UUID(), path: "a", rank: 1, ranges: [3..<5, 0..<2])]),
                       .array([.object(["path": .string("a"), "rank": .number(1), "ranges": .array([.array([.number(3), .number(5)]), .array([.number(0), .number(2)])]), "times": .array([])])]))
    }

    func testWhatPlaysDoesNotWaitForASlot() throws {
        let (coordinator, engine) = make(limit: 1)
        let tasks = (1...3).map { DownloadTask(title: "\($0)", kind: .file, engine: .http, entries: [entry("\($0).mp4")]) }
        tasks.forEach { coordinator.add($0) }
        XCTAssertEqual(engine.started, [tasks[0].id])
        coordinator.want([(tasks[2].id, tasks[2].entries[0].id), (tasks[1].id, tasks[1].entries[0].id)])
        XCTAssertEqual(engine.started, [tasks[0].id, tasks[2].id])
        XCTAssertEqual(engine.stopped, [tasks[0].id])
        XCTAssertEqual(coordinator.store.task(tasks[0].id)?.isWaitingInQueue, true, "it waits, and is not paused for good")
        coordinator.store.update(tasks[2].id) { $0.entries[0].state = .completed }
        coordinator.pumpQueue()
        XCTAssertEqual(engine.started.last, tasks[1].id, "the next one before the others")
        XCTAssertLessThanOrEqual(coordinator.runningCount, 1)
    }

    func testReadyPartsOfAPluginsReportCanBeRead() async throws {
        let (coordinator, _) = make()
        let task = folder([entry("1.mp4", size: 10)])
        coordinator.add(task)
        XCTAssertFalse(coordinator.playsUnfinished(task.entries[0].id, in: task.id))
        let file = coordinator.folder(for: task).appendingPathComponent("1.mp4")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("01234\0\0\0\0\0".utf8).write(to: file)
        coordinator.engine(task.id, files: [EngineFileInfo(path: "1.mp4", size: 10, receivedBytes: 5, ready: EngineFileInfo.ready(.number(5)))])
        XCTAssertTrue(coordinator.playsUnfinished(task.entries[0].id, in: task.id))
        let reader = ArrivingFile(coordinator, task: task.id, entry: task.entries[0].id).reader(from: 2)
        coordinator.want([(task.id, task.entries[0].id)])
        let first = try await reader.next()
        XCTAssertEqual(first, Data("234".utf8))
        XCTAssertEqual(coordinator.reading.map(\.start), [2])
        Task { @MainActor in
            try await Task.sleep(nanoseconds: 300_000_000)
            try Data("0123456789".utf8).write(to: file)
            coordinator.engine(task.id, files: [EngineFileInfo(path: "1.mp4", size: 10, receivedBytes: 10, ready: EngineFileInfo.ready(.array([.array([.number(0), .number(10)])])))])
        }
        let rest = try await reader.next(), end = try await reader.next()
        XCTAssertEqual(rest, Data("56789".utf8))
        XCTAssertNil(end)
        reader.close()
        while coordinator.reading.first?.state == .read { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(coordinator.reading.map(\.state), [.left])
    }

    func testReadyIsACountOrRanges() {
        XCTAssertEqual(EngineFileInfo.ready(.number(5)), [0..<5])
        XCTAssertEqual(EngineFileInfo.ready(.array([.array([.number(2), .number(4)]), .array([.number(9), .number(3)])])), [2..<4])
        XCTAssertNil(EngineFileInfo.ready(nil))
    }

    /// An HTTP download that has stalled: what is there comes from the disk, the rest and a place further on from the server.
    func testAnUnfinishedHTTPFileIsReadThroughToItsEnd() async throws {
        try await EngineCases(transport: URLSessionTransport()).readsWhatIsPlayed()
    }
}
