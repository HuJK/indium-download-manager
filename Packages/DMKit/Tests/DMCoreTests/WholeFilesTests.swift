@testable import DMCore
import Foundation
import XCTest

final class WholeFilesTests: XCTestCase {
    private let fm = FileManager.default
    private var folder: URL!
    /// On another disk where there is one.
    private var other: URL!

    override func setUpWithError() throws {
        let shared = URL(fileURLWithPath: "/dev/shm", isDirectory: true), id = UUID().uuidString
        folder = fm.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        other = (fm.isWritableFile(atPath: shared.path) ? shared : fm.temporaryDirectory).appendingPathComponent("indium-other-\(id)", isDirectory: true)
        for one in [folder!, other!] { try fm.createDirectory(at: one, withIntermediateDirectories: true) }
    }
    override func tearDown() { for one in [folder!, other!] { try? fm.removeItem(at: one) } }

    func testAFileGoesToAnotherDisk() throws {
        let film = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 / 7) }), then = Date(timeIntervalSince1970: 1_000_000_000)
        for (place, name) in [(folder!, "here"), (other!, "there")] {
            let file = folder.appendingPathComponent("film"), target = place.appendingPathComponent(name)
            try film.write(to: file)
            try fm.setAttributes([.modificationDate: then], ofItemAtPath: file.path)
            #if !os(Windows)
            try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
            #endif
            try file.move(to: target)
            XCTAssertFalse(fm.fileExists(atPath: file.path))
            XCTAssertEqual(try Data(contentsOf: target), film)
            let now = try fm.attributesOfItem(atPath: target.path)
            XCTAssertEqual(try XCTUnwrap(now[.modificationDate] as? Date).timeIntervalSince(then), 0, accuracy: 2)
            #if !os(Windows)
            XCTAssertEqual((now[.posixPermissions] as? NSNumber)?.intValue, 0o640)
            #endif
            // Nothing is there yet, or it stays, and so does this one.
            try Data("other".utf8).write(to: file)
            XCTAssertThrowsError(try file.move(to: target))
            XCTAssertThrowsError(try file.move(to: place.appendingPathComponent("nothing/a")))
            XCTAssertThrowsError(try folder.appendingPathComponent("nothing").move(to: place.appendingPathComponent("b")))
            XCTAssertEqual(try Data(contentsOf: target), film)
            XCTAssertEqual(try Data(contentsOf: file), Data("other".utf8))
        }
    }

    func testAFolderGoesToAnotherDisk() throws {
        let album = folder.appendingPathComponent("album", isDirectory: true), target = other.appendingPathComponent("album", isDirectory: true)
        try fm.createDirectory(at: album.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: album.appendingPathComponent("a/b/one"))
        try Data().write(to: album.appendingPathComponent("a/empty"))
        #if !os(Windows)
        try fm.createSymbolicLink(atPath: album.appendingPathComponent("link").path, withDestinationPath: "a/b/one")
        #endif
        try fm.copy(whole: album, to: target)
        XCTAssertThrowsError(try fm.copy(whole: album, to: target))
        try fm.removeItem(at: target)
        try album.move(to: target)
        XCTAssertFalse(fm.fileExists(atPath: album.path))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a/b/one")), Data("1".utf8))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a/empty")), Data())
        #if !os(Windows)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: target.appendingPathComponent("link").path), "a/b/one")
        #endif
    }

    func testAFullDiskIsCalledThat() {
        XCTAssertEqual([CocoaError(.fileWriteOutOfSpace) as any Error, POSIXError(.ENOSPC)].map(\.told), ["Not enough space", "Not enough space"])
        XCTAssertEqual(UserFacingError("Something else").told, "Something else")
    }
}
