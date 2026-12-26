@testable import DMCore
import Foundation
import XCTest

/// What the disks of Linux take, and names made to fit them.
final class FolderAbilitiesTests: XCTestCase {
    func testLinuxsOwnDisksTakeEveryName() throws {
        let ext4 = FolderAbilities(linux: 0xef53)
        XCTAssertEqual([ext4.type, ext4.forbidden], ["ext4", ""])
        for name in ["a:b", "aux.txt", "what?", "ends.", String(repeating: "\u{4e2d}", count: 85)] {
            XCTAssertNoThrow(try ext4.check(name))
            XCTAssertEqual(ext4.fitting(name), name)
        }
        XCTAssertThrowsError(try ext4.check(String(repeating: "\u{4e2d}", count: 86)), "255 bytes, not characters")
    }

    func testADiskForOtherSystemsTooTakesWhatAllOfThemDo() throws {
        for (number, type) in [(UInt32(0x4d44), "vfat"), (0x2011_bab0, "exfat"), (0x6573_5546, "fuse"), (1, "unknown")] {
            let can = FolderAbilities(linux: number)
            XCTAssertEqual(can.type, type)
            for name in ["a:b", "aux.txt", "what?", "ends."] { XCTAssertThrowsError(try can.check(name), "\(type) \(name)") }
            XCTAssertNoThrow(try can.check(String(repeating: "\u{4e2d}", count: 255)))
        }
        XCTAssertEqual(FolderAbilities(linux: 0x4d44).maxFile, 4_294_967_295)
        XCTAssertNil(FolderAbilities(linux: 0x2011_bab0).maxFile)
    }

    /// A long title becomes a file: its beginning and its ending stay, and a second one of the name fits, too.
    func testALongNameIsMadeToFit() throws {
        let ext4 = FolderAbilities(linux: 0xef53), title = String(repeating: "\u{96fb}\u{5f71}", count: 100)
        for ending in [".mp4", ".tar.gz", ""] {
            let name = ext4.fitting(title + ending)
            XCTAssertNoThrow(try ext4.check(name))
            XCTAssertTrue(name.hasPrefix("\u{96fb}\u{5f71}\u{96fb}") && name.hasSuffix(ending), name)
            XCTAssertLessThanOrEqual(name.utf8.count, 247)
            XCTAssertGreaterThan(name.utf8.count, 240)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let here = FolderAbilities(of: folder)
        for _ in 1...3 { try Data("x".utf8).write(to: FileNames.unique(folder.appendingPathComponent(here.fitting(title + ".mp4")))) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 3)
    }
}
