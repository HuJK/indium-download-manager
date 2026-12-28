import DMSockets
import DMTestSupport
import DMWebView2
import Foundation
import XCTest

/// WebView2 behind the web port.
@MainActor
final class WebPortTests: XCTestCase {
    #if arch(arm64)
    static let platform = "windows-arm64"
    #else
    static let platform = "windows-x64"
    #endif
    static let loader = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Binaries/\(platform)/WebView2Loader.dll").standardizedFileURL

    static func engine(_ folder: URL, _ key: SocketProxyKey = SocketProxyKey()) -> WebView2Engine { WebView2Engine(.init(data: folder, loader: loader), key: key, schemes: ["ext"]) }

    func testWebView2() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("web-\(UUID().uuidString)", isDirectory: true)
        let engine = Self.engine(folder), id = UUID()
        let cases = try WebPortCases(engine, profile: engine.profile(id)), only = ProcessInfo.processInfo.environment["CASE"]
        for (name, run) in cases.all where only == nil || only == name {
            do {
                try await run()
                print("  ok: \(name)")
            } catch { XCTFail("\(name): \(error)") }
        }
        await engine.removeProfile(id)
        XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: folder.path), [], "nothing is left of it")
        try? FileManager.default.removeItem(at: folder)
    }
}
