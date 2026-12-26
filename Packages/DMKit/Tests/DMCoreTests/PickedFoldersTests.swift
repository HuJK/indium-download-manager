@testable import DMCore
import XCTest
#if canImport(Android)
import Android
#endif

/// Folders the user gave to plug-ins: which question they answer, for how long, and what for.
final class PickedFoldersTests: XCTestCase {
    private var root: URL!, music: URL!, films: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("picked-\(UUID().uuidString)")
        (music, films) = (root.appendingPathComponent("Music"), root.appendingPathComponent("Films"))
        for folder in [music!, films!] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    /// The disk's name comes first where the temporary folder is not on the system's own.
    private func ownName(_ name: String) -> String { String(name.split(separator: "\u{203A}").last ?? "").trimmingCharacters(in: .whitespaces) }

    func testTheSameQuestionGetsTheSameFolder() throws {
        let store = root.appendingPathComponent("Support"), task = UUID(), all = PickedFolders(in: store)
        let first = try all.add(music, plugin: "p", task: task, question: "out", writing: true)
        _ = try all.add(films, plugin: "p", task: nil, question: "out", writing: false)
        // After the app was ended, too.
        let later = PickedFolders(in: store)
        XCTAssertEqual(later.known(plugin: "p", task: task, question: "out", writing: true), first)
        XCTAssertEqual(later.url(first.id)?.resolvingSymlinksInPath().path, music.resolvingSymlinksInPath().path)
        XCTAssertEqual(ownName(later.name(first)), "Music")
        // Another question, another plug-in, or one that may not do so much, is asked again.
        XCTAssertNil(later.known(plugin: "p", task: task, question: "in", writing: false))
        XCTAssertNil(later.known(plugin: "q", task: task, question: "out", writing: false))
        XCTAssertNil(later.known(plugin: "p", task: nil, question: "out", writing: true))
        XCTAssertEqual(later.known(plugin: "p", task: nil, question: "out", writing: false).map { ownName(later.name($0)) }, "Films")
        // The user picked another one for it.
        let second = try later.add(films, plugin: "p", task: task, question: "out", writing: true)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertNil(later.folder(first.id))
        XCTAssertEqual(later.places.all.map { ownName($0.name) }, ["Films"], "nothing is kept of what nobody has")
    }

    @MainActor
    func testTakenBackItIsGone() throws {
        let all = PickedFolders(in: nil), folder = try all.add(music, plugin: "p", task: nil, question: "out", writing: true)
        var heard: [String] = []
        all.takenBack = { heard.append($0) }
        all.takeBack(folder.id)
        XCTAssertEqual(heard, [folder.id])
        XCTAssertNil(all.url(folder.id))
        XCTAssertNil(all.known(plugin: "p", task: nil, question: "out", writing: false))
        XCTAssertEqual(all.places.all, [])
        XCTAssertTrue(fm.fileExists(atPath: music.path), "the folder itself is the user's")
    }

    func testThoseOfTasksThatAreGoneAreForgotten() throws {
        let all = PickedFolders(in: nil), task = UUID()
        for (plugin, id) in [("p", task), ("p", UUID()), ("q", task)] { _ = try all.add(music, plugin: plugin, task: id, question: "out", writing: false) }
        _ = try all.add(films, plugin: "p", task: nil, question: "out", writing: false)
        all.tidy(tasks: [task], plugins: ["p"])
        XCTAssertEqual(all.all(of: "p").map(\.task), [task, nil])
        XCTAssertEqual(all.all(of: "q"), [])
    }

    /// To be read only, nothing is written there, not even to try.
    func testAFolderThatCanOnlyBeRead() throws {
        guard getuid() != 0 else { throw XCTSkip("root can write everywhere") }
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: music.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: music.path) }
        let all = PickedFolders(in: nil)
        XCTAssertNoThrow(try all.add(music, plugin: "p", task: nil, question: "in", writing: false))
        XCTAssertThrowsError(try all.add(music, plugin: "p", task: nil, question: "out", writing: true))
    }
}
