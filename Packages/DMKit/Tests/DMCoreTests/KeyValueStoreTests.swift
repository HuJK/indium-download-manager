import DMCore
import Foundation
import XCTest

final class KeyValueStoreTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("state/storage.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testStaysAfterwards() throws {
        let store = JSONFileKeyValueStore(fileURL: file)
        XCTAssertNil(store.get("a"))
        try store.set("a", "1")
        try store.set("b", "2")
        try store.remove("a")
        let again = JSONFileKeyValueStore(fileURL: file)
        XCTAssertEqual(again.keys(), ["b"])
        XCTAssertEqual(again.get("b"), "2")
        try again.clear()
        XCTAssertEqual(JSONFileKeyValueStore(fileURL: file).keys(), [])
    }

    /// What could not be written is not there either.
    func testSaysWhatCouldNotBeWritten() throws {
        let store = JSONFileKeyValueStore(fileURL: file), above = file.deletingLastPathComponent()
        try store.set("a", "1")
        try FileManager.default.removeItem(at: above)
        try Data().write(to: above) // no folder: nothing can be written in it
        XCTAssertThrowsError(try store.set("a", "2"))
        XCTAssertThrowsError(try store.remove("a"))
        XCTAssertThrowsError(try store.clear())
        XCTAssertEqual(store.get("a"), "1")
        try FileManager.default.removeItem(at: above)
        try store.set("b", "2")
        XCTAssertEqual(JSONFileKeyValueStore(fileURL: file).keys(), ["a", "b"])
    }

    /// One that is there, but cannot be read now, is not taken for an empty one and written over.
    func testWaitsForAFileItCannotRead() throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true) // a folder: reading it fails
        let store = JSONFileKeyValueStore(fileURL: file)
        XCTAssertNil(store.get("a"))
        XCTAssertThrowsError(try store.set("b", "2"))
        try FileManager.default.removeItem(at: file)
        try Data(#"{"a":"1"}"#.utf8).write(to: file)
        XCTAssertEqual(store.get("a"), "1")
        try store.set("b", "2")
        XCTAssertEqual(JSONFileKeyValueStore(fileURL: file).keys(), ["a", "b"])
    }
}
