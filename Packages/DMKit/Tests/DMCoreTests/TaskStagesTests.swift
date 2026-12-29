@testable import DMCore
import DMTestSupport
import Foundation
import XCTest

/// The parts of a task's work, its own fields, and what the user does to its files (TaskStages.swift).
@MainActor
final class TaskStagesTests: XCTestCase {
    private func task(_ sizes: [Int64?]) -> DownloadTask {
        var task = DownloadTask(title: "t", kind: .folder, engine: .http,
                                entries: sizes.enumerated().map { TaskEntry(name: "\($0)", request: TaskRequest(url: URL(string: "https://a.test/\($0)")!), expectedBytes: $1) })
        for i in task.entries.indices { task.entries[i].state = .downloading }
        return task
    }

    /// Downloading is 80 of 100, and converting starts from nothing: the whole goes on where it was.
    func testTheWholeAndTheStage() {
        var one = task([1000])
        one.plan([TaskStage(id: "get", title: "Downloading", weight: 80), TaskStage(id: "make", title: "Converting", weight: 20)])
        XCTAssertEqual(one.stage?.id, "get")
        XCTAssertNil(one.fractionCompleted, "nobody said")
        XCTAssertEqual(one.overallFraction, 0)
        one.report(EngineProgress(receivedBytes: 500, expectedBytes: 1000))
        XCTAssertEqual([one.fractionCompleted, one.overallFraction], [0.5, 0.4])
        XCTAssertEqual(one.shownBytes.received, 500)
        one.report(EngineProgress(stage: "make", fraction: 0, receivedBytes: nil))
        XCTAssertEqual([one.fractionCompleted, one.overallFraction], [0, 0.8])
        XCTAssertNil(one.shownBytes.received, "it does not go by bytes")
        // Without its name it is the present one; a name nobody declared is none.
        one.report(EngineProgress(fraction: 0.5, receivedBytes: nil))
        XCTAssertEqual(one.stage?.title, "Converting")
        one.report(EngineProgress(stage: "other", fraction: 7, receivedBytes: nil))
        XCTAssertEqual([one.fractionCompleted, one.overallFraction], [1, 1])
        // It turns out that nothing is to be converted.
        one.plan([TaskStage(id: "get", title: "Downloading")])
        one.report(EngineProgress(receivedBytes: 250, expectedBytes: 1000))
        XCTAssertEqual([one.fractionCompleted, one.overallFraction], [0.25, 0.25])
        // Weights that are none.
        one.plan([TaskStage(id: "a", title: "A", weight: 0), TaskStage(id: "a", title: "B"), TaskStage(id: "b", title: "C", weight: .nan)])
        XCTAssertEqual(one.stages?.map(\.title), ["A", "C"])
        one.report(EngineProgress(fraction: 0.5, receivedBytes: nil))
        XCTAssertEqual(one.overallFraction, 0.5)
    }

    /// Everything together goes by size, and evenly where one has none; it never goes back when a stage begins.
    func testTotals() {
        var staged = task([1000]), plain = task([3000])
        staged.plan([TaskStage(id: "get", title: "", weight: 80), TaskStage(id: "make", title: "", weight: 20)])
        plain.entries[0].receivedBytes = 1500
        staged.report(EngineProgress(receivedBytes: 1000, expectedBytes: 1000))
        let before = TaskTotals([staged, plain])
        XCTAssertEqual(before.fractionCompleted, (800 + 1500) / 4000)
        XCTAssertEqual([before.shownReceived, before.shownExpected], [2500, 4000])
        staged.report(EngineProgress(stage: "make", fraction: 0, receivedBytes: nil))
        let after = TaskTotals([staged, plain])
        XCTAssertEqual([after.fractionCompleted, before.fractionCompleted], [before.fractionCompleted, 0.575])
        XCTAssertEqual([after.shownReceived, after.shownExpected], [1500, nil], "what is made has no bytes")
        XCTAssertNil(TaskTotals([staged]).shownReceived)
        XCTAssertEqual(TaskTotals.systemProgress([staged, plain]).completed, 2300)
        var unknown = task([nil])
        XCTAssertNil(TaskTotals([unknown]).fractionCompleted)
        XCTAssertNil(TaskTotals([staged, unknown]).fractionCompleted)
        unknown.report(EngineProgress(fraction: 0.2, receivedBytes: nil))
        XCTAssertEqual(try XCTUnwrap(TaskTotals([staged, unknown]).fractionCompleted), 0.5, accuracy: 0.0001)
        XCTAssertGreaterThan(TaskTotals.systemProgress([unknown]).total, TaskTotals.systemProgress([unknown]).completed)
        // Nothing changes for tasks without stages.
        XCTAssertEqual(TaskTotals([plain]).fractionCompleted, 0.5)
        XCTAssertEqual(TaskTotals([plain]).receivedBytes, 1500)
    }

    func testFields() throws {
        let declared = try JSONDecoder().decode([PluginField].self, from: Data("""
        [{ "name": "seeding", "type": "boolean", "always": true, "icon": "arrow.up" }, { "name": "limit", "type": "number", "min": 0, "max": 10, "step": 1 }, { "name": "save", "type": "action" }]
        """.utf8))
        var one = task([10])
        XCTAssertEqual(one.usable(declared).map(\.isEnabled), [true, true, true])
        one.change(["seeding": FieldChange(value: .bool(true), state: FieldState(title: "Seeds")), "limit": FieldChange(state: FieldState(shown: false)),
                    "save": FieldChange(state: FieldState(enabled: false))])
        XCTAssertEqual(one.usable(declared).map(\.field.title), ["Seeds", "save"])
        XCTAssertEqual(one.usable(declared).map(\.isEnabled), [true, false])
        XCTAssertEqual(one.descriptor?.options["seeding"], .bool(true))
        one.change(["save": FieldChange(state: FieldState(enabled: true, title: "Save now"))])
        XCTAssertEqual(one.fieldStates?["save"], FieldState(enabled: true, title: "Save now"))
        // A button needs a program that runs; when all is done there is what says so.
        one.entries[0].state = .paused
        XCTAssertEqual(one.usable(declared).map(\.isEnabled), [true, false])
        var always = declared
        always[2].always = true
        XCTAssertEqual(one.usable(always).map(\.isEnabled), [true, true])
        one.entries[0].state = .completed
        XCTAssertEqual(one.usable(declared).map(\.field.name), ["seeding"])
        XCTAssertEqual([-3, 4.4, 12].map(declared[1].fitting), [0, 4, 10])

        let info = try JSONDecoder().decode([PluginField].self, from: Data(#"[{ "name": "peers", "type": "string" }, { "name": "link", "type": "link", "always": true }]"#.utf8))
        XCTAssertEqual(info[1].kind, .link)
        one.info = ["peers": .string("3"), "link": .string("magnet:x")]
        XCTAssertEqual(one.info(info, live: nil).map(\.field.name), ["link"])
        one.entries[0].state = .downloading
        XCTAssertEqual(one.info(info, live: EngineProgress(receivedBytes: 0, info: ["peers": .string("4"), "link": .string("")])).map(\.value), [.string("4")])
    }

    /// A file once more, and files before the others, with an engine that knows nothing of it.
    func testFilesAgainAndFirst() async throws {
        let server = try TestHTTPServer { .init(body: Data("\($0.path)!".utf8), stallAfter: $0.path == "/slow" ? 1 : nil, stallSeconds: 0.4) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("again-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support")), store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.filesPerTask = 1
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared))
        func file(_ name: String) -> TaskEntry { TaskEntry(name: name, request: TaskRequest(url: URL(string: server.baseURL + "/" + name)!)) }
        func wait(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<500 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(done(), what)
        }
        let task = DownloadTask(title: "All", kind: .folder, engine: .http, folderName: "All", entries: ["slow", "b", "c", "d"].map(file))
        coordinator.add(task)
        XCTAssertFalse(coordinator.canFetchAgain([task.entries[1].id], of: task.id), "it is on its way")
        coordinator.setFirst([task.entries[3].id], true, of: task.id)
        XCTAssertEqual(coordinator.wantedFiles(of: try XCTUnwrap(store.task(task.id))).map(\.rank), [3])
        try await wait("all are here") { store.task(task.id)?.state == .completed }
        XCTAssertEqual(server.requests.map(\.path), ["/slow", "/d", "/b", "/c"])
        coordinator.setFirst([task.entries[3].id], false, of: task.id)
        XCTAssertNil(store.task(task.id)?.filesFirst)

        let b = root.appendingPathComponent("Docs/All/b")
        try Data("spoilt".utf8).write(to: b)
        coordinator.fetchAgain([task.entries[1].id], of: task.id)
        XCTAssertNil(store.task(task.id)?.completedAt)
        try await wait("it is here again") { store.task(task.id)?.state == .completed }
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "/b!")
        XCTAssertEqual(server.requests.map(\.path).suffix(1), ["/b"])
        XCTAssertNil(store.task(task.id)?.filesAgain)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Docs/All").path).sorted(), ["b", "c", "d", "slow"])
    }
}
