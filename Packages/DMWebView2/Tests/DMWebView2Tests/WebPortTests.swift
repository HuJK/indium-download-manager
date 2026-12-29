import DMSockets
import DMTestSupport
import DMWebView2
import Foundation
import WinSDK
import struct Foundation.UUID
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
        // CASE: this one alone, TIMES: so often.
        let cases = try WebPortCases(engine, profile: engine.profile(id)), only = ProcessInfo.processInfo.environment["CASE"]
        let times = ProcessInfo.processInfo.environment["TIMES"].flatMap { Int($0) } ?? 1
        for (name, run) in cases.all where only == nil || only == name { for _ in 0..<times {
            do {
                try await run()
                print("  ok: \(name)")
            } catch { XCTFail("\(name): \(error)") }
        } }
        await engine.removeProfile(id)
        XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: folder.path), [], "nothing is left of it")
        try? FileManager.default.removeItem(at: folder)
    }

    /// What sites left goes with its plug-in, also when something holds a file of it for longer, or the app is quit before.
    func testWhatIsHeldGoesLater() async throws {
        let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent("web-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: folder) }
        func made(_ name: String) throws -> URL {
            let place = folder.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: place, withIntermediateDirectories: true)
            try Data("a cookie".utf8).write(to: place.appendingPathComponent("Cookies"))
            return place
        }
        func names() -> [String] { (try? fm.contentsOfDirectory(atPath: folder.path)) ?? ["no folder"] }
        let id = UUID(), held = try made(id.uuidString.lowercased()), left = try made(UUID().uuidString.lowercased()), stays = try made(UUID().uuidString.lowercased())
        try Data().write(to: left.appendingPathExtension("gone"))
        // Nobody may remove a file that is read like this.
        let file = held.appendingPathComponent("Cookies").path.withCString(encodedAs: UTF16.self) { CreateFileW($0, GENERIC_READ, DWORD(FILE_SHARE_READ), nil, DWORD(OPEN_EXISTING), 0, nil) }
        XCTAssertNotEqual(file, INVALID_HANDLE_VALUE)
        let engine = Self.engine(folder)
        async let removed: Void = engine.removeProfile(id)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(names().sorted(), [held.lastPathComponent, held.lastPathComponent + ".gone", stays.lastPathComponent].sorted())
        CloseHandle(file)
        await removed
        XCTAssertEqual(names(), [stays.lastPathComponent])
    }
}
