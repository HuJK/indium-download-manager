@testable import DMCore
@testable import DMRuntime
import XCTest

/// The table every way to a file or a folder of the user's asks.
final class HandleFilesTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private let files = HandleFiles()

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("handles-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("a.txt"))
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    private func name(_ work: () throws -> Void) -> String? {
        do { try work(); return nil } catch { return (error as? JSHostError)?.name ?? "\(error)" }
    }
    private func args(_ more: [String: JSHostValue] = [:]) -> JSHostValue { .object(more.merging(["id": "d"]) { $1 }) }
    private func read(_ path: String = "a.txt", offset: Double = 0, length: Double = 100) throws -> Data {
        try files.read(.folder, args(["path": .string(path), "offset": .number(offset), "length": .number(length)]))
    }

    func testADiskThatIsAwayForAWhile() throws {
        nonisolated(unsafe) var isThere = true
        files.give("d", .init(kind: .folder, writable: true) { [root] in isThere ? root : nil })
        XCTAssertEqual(try read(), Data("hello".utf8))
        isThere = false
        XCTAssertEqual(name { _ = try self.read() }, "InvalidStateError")
        XCTAssertEqual(name { _ = try self.files.folder("list", self.args()) }, "InvalidStateError")
        XCTAssertEqual(name { try self.files.write(self.args(["path": "x"]), Data()) }, "InvalidStateError")
        isThere = true
        XCTAssertEqual(try read(offset: 1, length: 3), Data("ell".utf8))
    }

    @MainActor
    func testWhatIsTakenIsGoneForEveryWay() throws {
        var told: [String] = []
        files.gone = { told.append($0) }
        files.give("d", .init(kind: .folder) { [root] in root })
        XCTAssertNoThrow(try files.place("d"))
        files.take("d")
        XCTAssertEqual(told, ["d"], "where it is mounted hears of it")
        XCTAssertEqual(name { _ = try self.files.place("d") }, "InvalidStateError")
        XCTAssertEqual(name { _ = try self.read() }, "InvalidStateError")
    }

    func testWhatAFolderRefuses() throws {
        files.give("d", .init(kind: .folder, writable: true) { [root] in root })
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("out").path, withDestinationPath: "/etc/hosts")
        XCTAssertEqual(name { _ = try self.read("out") }, "TypeError")
        XCTAssertEqual(name { _ = try self.read("sub") }, "NotFoundError", "a folder is no file")
        XCTAssertEqual(name { _ = try self.read(length: Double(HandleFiles.largestPiece + 1)) }, "TypeError")
        XCTAssertEqual(name { _ = try self.read(offset: -1) }, "TypeError")
        XCTAssertEqual(try read(offset: 99), Data(), "nothing after its end")
        XCTAssertEqual(name { try self.files.write(self.args(["path": "out"]), Data("x".utf8)) }, "TypeError")
        XCTAssertEqual(name { _ = try self.files.folder("remove", self.args(["path": ""])) }, "TypeError", "never the folder itself")
        // A file for a folder, or a file in a file's place.
        try files.write(args(["path": "b.txt"]), Data("new".utf8))
        XCTAssertNotNil(name { _ = try self.files.folder("move", self.args(["path": "b.txt", "to": "sub"])) })
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("sub").path))
        _ = try files.folder("move", args(["path": "b.txt", "to": "a.txt"]))
        XCTAssertEqual(try read(), Data("new".utf8))
        // It is a file, not a folder, that goes by the id of a file.
        XCTAssertEqual(name { _ = try self.files.read(.file, self.args(["offset": 0, "length": 1])) }, "InvalidStateError")
    }
}
