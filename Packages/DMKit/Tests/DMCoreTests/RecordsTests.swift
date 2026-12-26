@testable import DMCore
import XCTest

final class RecordsTests: XCTestCase {
    private var folder: URL!
    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// A disk that is full, for a while.
    private final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var _isFull = false
        var isFull: Bool {
            get { lock.withLock { _isFull } }
            set { lock.withLock { _isFull = newValue } }
        }
        private var _told: [String] = []
        var told: [String] { lock.withLock { _told } }
        func tell(_ why: String) { lock.withLock { _told.append(why) } }
        func write(_ data: Data, _ file: URL) throws {
            if isFull { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(whole: file)
        }
    }

    func testWhatDoesNotFitIsWrittenLater() async throws {
        let disk = Disk(), records = Records(pause: 0.05, silence: 0.5) { try disk.write($0, $1) }
        records.onTrouble = { disk.tell($0) }
        let one = folder.appendingPathComponent("a/one.json"), two = folder.appendingPathComponent("two.json")
        records.keep([1], in: one)
        XCTAssertEqual(try Data(contentsOf: one), Data("[1]".utf8))
        disk.isFull = true
        records.keep([2], in: one)
        records.keep([3], in: one)
        records.keep([4], in: two)
        XCTAssertEqual(disk.told, ["Not enough space"], "once")
        XCTAssertEqual(try Data(contentsOf: one), Data("[1]".utf8))
        XCTAssertEqual(records.data(one), Data("[3]".utf8), "whoever asks gets the newest")
        records.remove(two)
        disk.isFull = false
        for _ in 0..<100 where try Data(contentsOf: one) != Data("[3]".utf8) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(try Data(contentsOf: one), Data("[3]".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: two.path), "it was removed meanwhile")
        try await Task.sleep(nanoseconds: 600_000_000)
        disk.isFull = true
        records.keep([5], in: one)
        XCTAssertEqual(disk.told.count, 2, "after a while it is said again")
    }

    /// The file is there as a whole, with the rights the old one had, and nothing else is left in its folder.
    func testWritesWholeFiles() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("a b.json"), big = Data(repeating: 7, count: 3 << 20)
        try Data("one".utf8).write(whole: file)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #endif
        for _ in 0..<20 { try big.write(whole: file) }
        XCTAssertEqual(try Data(contentsOf: file), big)
        try Data().write(whole: file)
        XCTAssertEqual(try Data(contentsOf: file), Data())
        #if !os(Windows)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        #endif
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["a b.json"])
        XCTAssertThrowsError(try big.write(whole: folder.appendingPathComponent("no such folder/a.json")))
    }

    func testKnowsAFullDisk() {
        XCTAssertTrue(Records.isFull(CocoaError(.fileWriteOutOfSpace)))
        XCTAssertTrue(Records.isFull(POSIXError(.ENOSPC)))
        XCTAssertTrue(Records.isFull(CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError])))
        XCTAssertFalse(Records.isFull(CocoaError(.fileWriteNoPermission)))
    }

    /// A plug-in was removed meanwhile, with its folder.
    func testAFolderThatIsGoneStaysGone() async throws {
        let disk = Disk(), records = Records(pause: 0.05) { try disk.write($0, $1) }
        let file = folder.appendingPathComponent("plugin/preferences.json")
        records.keep([1], in: file)
        disk.isFull = true
        records.keep([2], in: file)
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        disk.isFull = false
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
        XCTAssertNil(records.data(file))
    }
}
