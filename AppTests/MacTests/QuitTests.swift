import DMCore
import XCTest
@testable import Indium

/// Quitting stops a download and keeps what there is of it; the next start goes on with it. Two runs of the app, one after the
/// other with the same data: `testStops`, then `testGoesOn`. Nothing downloads after the first, so they run only with `INDIUM_QUIT`.
@MainActor
final class QuitTests: XCTestCase {
    private var model: AppModel { .shared }
    private var note: URL { model.layout.supportRoot.appendingPathComponent("quit-test.txt") }

    override func setUp() async throws {
        try Stage.requireOwnHome()
        try XCTSkipIf(ProcessInfo.processInfo.environment["INDIUM_QUIT"] == nil, "only when asked for")
    }

    func testStops() async throws {
        let site = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_SITE"])
        Stage.shell.overlay.present(NewTaskRequest(subject: .links(site + "slow.bin?quit")))
        try await Stage.until("the new-task window") { Stage.main?.attachedSheet != nil }
        // The button waits until it is known what the address leads to.
        for _ in 0..<8 where Stage.main?.attachedSheet != nil {
            try await Stage.rest(1)
            if let sheet = Stage.main?.attachedSheet { try await Stage.click(L("Download"), in: sheet) }
            try await Stage.rest(0.5)
        }
        try await Stage.until("some of it") { (self.model.store.tasks.first?.receivedBytes ?? 0) > 5_000_000 }
        XCTAssertEqual(Stage.shell.stopsByQuitting, 1)
        Stage.shell.quits()
        await model.apple.quit()
        let task = try XCTUnwrap(model.store.tasks.first)
        XCTAssertEqual(task.state, .downloading, "the next start goes on with it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.layout.resumeDataFile(for: task.entries[0].id).path))
        try "\(task.receivedBytes)".write(to: note, atomically: true, encoding: .utf8)
        model.store.saveNow()
    }

    func testGoesOn() async throws {
        let before = Int64((try? String(contentsOf: note, encoding: .utf8)) ?? "") ?? 0
        try XCTSkipIf(before == 0, "after testStops, with its data")
        try await Stage.until("the rest", 60) { self.model.store.tasks.first?.state == .completed }
        let file = try XCTUnwrap(model.store.tasks.first?.openURL(in: model.layout))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, 40 << 20)
    }
}
