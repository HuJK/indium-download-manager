import CWebKitGTK
import DMTestSupport
import DMWebKitGTK
import Foundation
import XCTest

/// WebKitGTK behind the web port. INDIUM_WEB_PROCESS is the folder with the IndiumWebProcess library.
@MainActor
final class WebPortTests: XCTestCase {
    /// GTK has a thread of its own, as in the app.
    static let gtk: Void = {
        let thread = Thread {
            gtk_init(nil, nil)
            gtk_main()
        }
        thread.stackSize = 8 << 20
        thread.start()
    }()

    func testWebKitGTK() async throws {
        _ = Self.gtk
        let helper = try XCTUnwrap(ProcessInfo.processInfo.environment["INDIUM_WEB_PROCESS"], "INDIUM_WEB_PROCESS")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("web-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = WebKitGTKEngine(.init(data: folder.appendingPathComponent("data"), cache: folder.appendingPathComponent("cache"), helper: URL(fileURLWithPath: helper))), id = UUID()
        let cases = try WebPortCases(engine, profile: engine.profile(id)), only = ProcessInfo.processInfo.environment["CASE"]
        for (name, run) in cases.all where only == nil || only == name {
            do {
                try await run()
                print("  ok: \(name)")
            } catch { XCTFail("\(name): \(error)") }
        }
        await engine.removeProfile(id)
    }
}
