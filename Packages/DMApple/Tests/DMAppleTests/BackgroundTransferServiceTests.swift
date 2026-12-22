import DMCore
@testable import DMApple
import XCTest

/// An engine that only orders transfers and records what it hears back.
@MainActor
private final class OrderingEngine: DownloadEngine {
    nonisolated let ref = EngineRef(id: "m/p", displayName: "P", backgroundCapable: false)
    var events: [TransferEvent] = []
    var starts: [EngineStart] = []
    func start(_ taskID: UUID) {}
    func pause(_ taskID: UUID) {}
    func cancel(_ taskID: UUID, deleteFiles: Bool) {}
    func start(_ message: EngineStart) { starts.append(message) }
    func transferEvent(_ taskID: UUID, _ event: TransferEvent) { events.append(event) }
}

final class BackgroundTransferServiceTests: XCTestCase {
    @MainActor
    func testTransfersLandInTheTaskFolderAndReportBack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        StubProtocol.responses = [
            "https://stub.test/seg1.ts": (200, Data("one".utf8)),
            "https://stub.test/gone": (404, Data("nope".utf8)),
        ]
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        let engine = OrderingEngine()
        coordinator.register(engine)
        let ledgerFile = layout.supportRoot.appendingPathComponent("transfers.json")
        let service = BackgroundTransferService(ledger: TransferLedger(fileURL: ledgerFile), identifier: "t",
                                                stagingDir: layout.stagingDir, background: false) {
            $0.protocolClasses = [StubProtocol.self]
        }
        coordinator.transfers = service
        let request = TaskRequest(url: URL(string: "https://stub.test/seg1.ts")!)
        let task = DownloadTask(title: "t", kind: .file, engine: engine.ref, entries: [TaskEntry(name: "", request: request)])
        coordinator.add(task)

        let ok = try coordinator.engine(task.id, transfer: TransferOrder(request: .request(request), file: "a/seg1.ts"))
        let bad = try coordinator.engine(task.id, transfer: TransferOrder(
            request: .request(TaskRequest(url: URL(string: "https://stub.test/gone")!)), file: "gone.bin"))
        for _ in 0..<200 where engine.events.filter({ if case .progress = $0 { false } else { true } }).count < 2 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(engine.events.contains(.finished(id: ok, file: "a/seg1.ts")), "\(engine.events)")
        XCTAssertTrue(engine.events.contains(.failed(id: bad, file: "gone.bin", message: "HTTP 404")), "\(engine.events)")
        let file = coordinator.folder(for: task).appendingPathComponent("a/seg1.ts")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "one")

        let reread = TransferLedger(fileURL: ledgerFile)
        XCTAssertEqual(Set(reread.statuses(taskID: task.id).map(\.phase)), [.finished, .failed])
    }
}
