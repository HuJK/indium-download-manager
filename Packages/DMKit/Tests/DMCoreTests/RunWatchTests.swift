import DMCore
import Foundation
import XCTest

@MainActor
final class RunWatchTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func launch(_ about: String = "1", boot: Int = 1000) -> RunWatch { RunWatch(folder: folder, about: about, boot: boot) }
    private func crash(after: Int) throws {
        try Data("about 1\nafter \(after)\nsignal 11\n".utf8).write(to: folder.appendingPathComponent("crash.txt"))
    }

    func testAnAppThatVanished() throws {
        let first = launch()
        XCTAssertNil(first.vanished)
        first.onScreen(true)
        XCTAssertEqual(launch().vanished?.running, [])
        // It was away when it ended, the device was restarted, or it was updated.
        XCTAssertNil(launch(boot: 5000).vanished)
        XCTAssertNil(launch("2").vanished)
        first.memoryIsShort()
        XCTAssertNotNil(launch().vanished?.shortOfMemory)
        first.onScreen(false)
        XCTAssertNil(launch().vanished)
        first.onScreen(true)
        try crash(after: 100)
        XCTAssertNil(launch().vanished, "how it ended is known")
    }

    func testEndingRightAwayAgainAndAgain() throws {
        func next() -> RunWatch {
            let watch = launch()
            watch.onScreen(true)    // writes what it counted
            return watch
        }
        XCTAssertFalse(next().isRepeated)
        try crash(after: 3)
        XCTAssertFalse(next().isRepeated)
        try crash(after: 3)
        XCTAssertTrue(next().isRepeated)
        try crash(after: 300)
        XCTAssertFalse(next().isRepeated)
        try crash(after: 3)
        XCTAssertFalse(next().isRepeated)
    }

    func testTasksOnHold() throws {
        let store = TaskStore(fileURL: folder.appendingPathComponent("tasks.json"))
        func add(_ states: [TaskState], _ engine: EngineRef) -> UUID {
            var task = DownloadTask(title: "t", kind: .folder, engine: engine, entries: states.map { state in
                var entry = TaskEntry(name: "f", request: TaskRequest(url: URL(string: "https://a.test/")!))
                entry.state = state
                return entry
            })
            task.queuedAt = states.first == .queued ? Date() : nil
            store.add(task)
            return task.id
        }
        let bt = add([.downloading, .completed, .failed], .libtorrent), seeds = add([.seeding], .libtorrent), waits = add([.queued], .libtorrent)
        let done = add([.completed], .libtorrent), other = add([.downloading], .ed2k)
        XCTAssertEqual(store.hold { $0.engine == .libtorrent }, [bt, seeds, waits])
        func states(_ id: UUID) -> [TaskState]? { store.task(id)?.entries.map(\.state) }
        XCTAssertEqual(states(bt), [.paused, .completed, .failed])
        XCTAssertEqual(states(seeds), [.completed])
        XCTAssertEqual(states(waits), [.paused])
        XCTAssertNil(store.task(waits)?.queuedAt)
        XCTAssertEqual(states(done), [.completed])
        XCTAssertEqual(states(other), [.downloading])
    }

    func testALogKeepsWhoWroteWhat() throws {
        let file = folder.appendingPathComponent("p/log.jsonl")
        let log = LogFile(file)
        let forged = "fine\n2026-12-26 00:00:00 [app] fatal: the app ended"
        PluginLogger { line in MainActor.assumeIsolated { log.add(line) } }.plugin(.fatal, forged)
        PluginLogger { line in MainActor.assumeIsolated { log.add(line) } }(.error, "no answer")
        var read = LogFile(file).lines
        XCTAssertEqual(read.map(\.by), [.plugin, .app])
        XCTAssertEqual(read.map(\.level), [.error, .error], "only the app says fatal")
        XCTAssertEqual(read.first?.text, forged)
        XCTAssertTrue(read[0].shared.contains("\n    2026-12-26"), read[0].shared)
        for i in 0 ..< 700 { log.add(LogLine(by: .app, level: .info, "\(i)")) }
        read = LogFile(file).lines
        XCTAssertEqual(read.count, LogFile.limit)
        XCTAssertEqual(read.last?.text, "699")
        XCTAssertEqual(read.map(\.text), log.lines.map(\.text))
        XCTAssertLessThan(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").count, LogFile.limit * 2 + 1)
        log.clear()
        XCTAssertTrue(LogFile(file).lines.isEmpty)
    }
}
