import XCTest
@testable import DMCore

/// Plugins that come with the app are plugins of the store all the same (user decision 2026-12-25).
@MainActor
final class PreinstalledPluginsTests: XCTestCase {
    private var root: URL!
    private var bundled: URL { root.appendingPathComponent("app", isDirectory: true) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("preinstalled-\(UUID().uuidString)")
        try write("web", "0.4.0", to: bundled)
        try write("media", "0.3.0", to: bundled)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func write(_ id: String, _ version: String, to folder: URL) throws -> URL {
        let plugin = folder.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data(#"{ "id": "\#(id)", "name": "\#(id)", "version": "\#(version)", "type": "task" }"#.utf8).write(to: plugin.appendingPathComponent("plugin.json"))
        return plugin
    }

    /// The app starts.
    private func start() -> PluginRegistry {
        PluginRegistry(layout: StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support")),
                       builtinDirectory: nil, preinstalled: .init(directory: bundled, namespace: "official"))
    }

    private func versions(_ registry: PluginRegistry) -> [String: String] {
        Dictionary(uniqueKeysWithValues: registry.plugins.map { ($0.id, $0.manifest.version) })
    }

    func testTheyAreThereAtOnceAndLikeAnyOther() throws {
        let registry = start()
        XCTAssertEqual(versions(registry), ["official/web": "0.4.0", "official/media": "0.3.0"])
        XCTAssertFalse(registry.plugins.contains { $0.builtin })
        registry.setEnabled("official/web", false)
        XCTAssertFalse(start().isEnabled("official/web"), "off stays off")
    }

    /// The app's files are root's where it is installed for everybody, and who uses it is not root.
    func testSomebodyElsesFolders() throws {
        #if os(Linux)
        let folder = bundled.appendingPathComponent("web/pages/more", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a page".utf8).write(to: folder.appendingPathComponent("one.html"))
        try XCTSkipUnless(geteuid() == 0, "only root can give a folder to somebody else")
        for path in ["pages", "pages/more"] { XCTAssertEqual(chown(bundled.appendingPathComponent("web/\(path)").path, 12345, 12345), 0) }
        let there = try XCTUnwrap(start().plugin("official/web")).directory
        XCTAssertEqual(try String(contentsOf: there.appendingPathComponent("pages/more/one.html"), encoding: .utf8), "a page")
        for path in ["pages", "pages/more"] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: there.appendingPathComponent(path).path)[.ownerAccountID] as? Int, 0, "as root, Foundation would have given it away; as anybody else, failed")
        }
        #else
        throw XCTSkip("of Linux")
        #endif
    }

    func testOneTheUserRemovedStaysAway() throws {
        try start().uninstall("official/web")
        XCTAssertEqual(versions(start()), ["official/media": "0.3.0"])
        try write("web", "0.5.0", to: bundled)
        XCTAssertEqual(versions(start()), ["official/media": "0.3.0"], "a new version of the app doesn't bring it back")
        // The user wants it again: from the store.
        try start().install(from: write("web", "0.4.0", to: root.appendingPathComponent("store")), namespace: "official")
        XCTAssertEqual(versions(start())["official/web"], "0.5.0")
    }

    func testTheNewerVersionStays() throws {
        let registry = start()
        try registry.saveSettings(["home": .string("https://a.test")], for: "official/web")
        try registry.install(from: write("web", "0.6.0", to: root.appendingPathComponent("store")), namespace: "official")
        XCTAssertEqual(versions(start())["official/web"], "0.6.0", "the store's is newer")
        try write("web", "0.10.0", to: bundled)
        try write("third", "1.0.0", to: bundled)
        let updated = start()
        XCTAssertEqual(versions(updated), ["official/web": "0.10.0", "official/media": "0.3.0", "official/third": "1.0.0"], "the app's is newer, and has one more")
        XCTAssertEqual(updated.storedSettings("official/web")["home"], .string("https://a.test"))
    }
}

private extension PluginRegistry {
    @MainActor func storedSettings(_ id: String) -> [String: JSONValue] {
        (try? JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: stateFile("settings.json", for: id)))) ?? [:]
    }
}
