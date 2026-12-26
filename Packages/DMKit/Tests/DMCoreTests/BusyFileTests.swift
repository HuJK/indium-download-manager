#if os(Windows)
@testable import DMCore
import Foundation
import WinSDK
import XCTest

/// Somebody else has a file for themselves for a moment, as the program that looks for viruses does with one that was just written.
final class BusyFileTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// - Parameter seconds: how long.
    private func hold(_ file: URL, for seconds: Double) throws {
        let handle = file.path.replacingOccurrences(of: "/", with: "\\").withCString(encodedAs: UTF16.self) {
            CreateFileW($0, DWORD(GENERIC_READ), 0, nil, DWORD(OPEN_EXISTING), 0, nil)
        }
        let held = UInt(bitPattern: try XCTUnwrap(handle == INVALID_HANDLE_VALUE ? nil : handle))
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { CloseHandle(HANDLE(bitPattern: held)) }
    }

    func testWhatIsThereOfADownloadIsNotThrownAway() throws {
        let file = folder.appendingPathComponent("a.part"), record = folder.appendingPathComponent("a.resume"), url = URL(string: "https://a.test/a")!
        try Data(count: 1000).write(to: file)
        try JSONEncoder().encode(FileParts.Record(url: url, method: "GET", validator: "\"1\"")).write(to: record)
        for busy in [file, record] {
            try hold(busy, for: 0.2)
            let parts = FileParts(file, record: record)
            XCTAssertNotNil(parts.resume(url, "GET"))
            XCTAssertEqual(parts.received, 1000)
        }
    }

    /// Nobody looks whether these were written.
    func testWhatIsKeptIsWrittenWhenItIsFree() throws {
        let file = folder.appendingPathComponent("a.json")
        try Data("old".utf8).write(whole: file)
        try hold(file, for: 0.2)
        try Data("new".utf8).write(whole: file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new")
        XCTAssertThrowsError(try Data().write(whole: folder.appendingPathComponent("nothing/a")))
    }

    func testAFinishedFileIsMovedWhenItIsFree() throws {
        let file = folder.appendingPathComponent("a"), place = folder.appendingPathComponent("b")
        try Data("new".utf8).write(to: file)
        try hold(file, for: 0.2)
        try file.move(to: place)
        XCTAssertEqual(try String(contentsOf: place, encoding: .utf8), "new")

        try Data("newer".utf8).write(to: file)
        try hold(place, for: 0.2)
        try file.takePlace(of: place)
        XCTAssertEqual(try String(contentsOf: place, encoding: .utf8), "newer")
    }

    func testOneThatIsDiscardedGoesWhenItIsFree() async throws {
        let inner = folder.appendingPathComponent("task", isDirectory: true), file = inner.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: file)
        try hold(file, for: 0.4)
        inner.discard()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        for _ in 0..<40 where FileManager.default.fileExists(atPath: inner.path) { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: inner.path))
    }

    func testOneThatIsNeverFreeFails() throws {
        let file = folder.appendingPathComponent("a")
        try Data("new".utf8).write(to: file)
        try hold(file, for: 1.5)
        XCTAssertThrowsError(try file.move(to: folder.appendingPathComponent("b")))
        XCTAssertThrowsError(try folder.appendingPathComponent("nothing").move(to: folder.appendingPathComponent("c")))
    }
}
#endif
