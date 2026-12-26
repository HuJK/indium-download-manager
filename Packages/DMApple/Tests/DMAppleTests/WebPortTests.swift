import DMApple
import DMTestSupport
import XCTest

/// WebKit behind the web port.
@MainActor
final class WebPortTests: XCTestCase {
    func testWebKit() async throws {
        let engine = WebKitEngine(), id = UUID()
        let cases = try WebPortCases(engine, profile: engine.profile(id))
        for (name, run) in cases.all {
            do { try await run() } catch { XCTFail("\(name): \(error)") }
        }
        await engine.removeProfile(id)
    }
}
