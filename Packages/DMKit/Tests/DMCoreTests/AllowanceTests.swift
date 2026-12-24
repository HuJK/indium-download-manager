import XCTest
@testable import DMCore

@MainActor
final class AllowanceTests: XCTestCase {
    func testWhatIsChosenIsHeldToTheLimit() {
        let three = Allowance(concurrent: 3, tasks: 3)
        XCTAssertEqual([1, 3, 5, 10, 0].map(three.concurrent(wanted:)), [1, 3, 3, 3, 3])
        XCTAssertEqual([1, 3, 5, 0].map(three.allows(concurrent:)), [true, true, false, false])
        XCTAssertEqual([1, 10, 0].map(Allowance.unlimited.concurrent(wanted:)), [1, 10, 0])
        XCTAssertTrue(Allowance.unlimited.allows(concurrent: 0))
    }

    func testTheTaskLimitIncludesTheLast() {
        XCTAssertTrue(Allowance(concurrent: 3, tasks: 3).allows(tasks: 3))
        XCTAssertFalse(Allowance(concurrent: 3, tasks: 3).allows(tasks: 4))
        XCTAssertTrue(Allowance(concurrent: 10, tasks: nil).allows(tasks: 10_000))
    }

    func testOnlyWhatIsNotDownloadedCounts() throws {
        let store = TaskStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("allowance-\(UUID()).json"))
        XCTAssertEqual(store.unfinishedCount, 0)
        for state in [TaskState.completed, .seeding] { store.add(task([state])) }
        XCTAssertEqual(store.unfinishedCount, 0)
        for state in [TaskState.queued, .downloading, .paused, .needsForeground, .failed, .needsUser] { store.add(task([state])) }
        XCTAssertEqual(store.unfinishedCount, 6)
    }

    func testAFolderIsOneUntilItsLastFile() throws {
        let store = TaskStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("allowance-\(UUID()).json"))
        let album = task([.completed, .paused, .downloading])
        store.add(album)
        XCTAssertEqual(store.unfinishedCount, 1)
        store.update(album.id) { task in for i in task.entries.indices { task.entries[i].state = .completed } }
        XCTAssertEqual(store.unfinishedCount, 0)
    }

    private func task(_ states: [TaskState]) -> DownloadTask {
        let entries = states.map { state in
            var entry = TaskEntry(name: "a", request: TaskRequest(url: URL(string: "https://example.com/a")!))
            entry.state = state
            return entry
        }
        return DownloadTask(title: "a", kind: states.count == 1 ? .file : .folder, engine: .http, folderName: states.count == 1 ? nil : "a",
                            entries: entries)
    }
}
