import XCTest
@testable import DMCore

/// `apiVersion`: a plug-in made for another version of the API is not installed, and one that is there does not run.
@MainActor
final class PluginAPITests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func registry(_ api: String) throws -> PluginRegistry {
        try PluginRegistry(layout: StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support")),
                       builtinDirectory: root.appendingPathComponent("Builtin"), languages: ["en"], apiVersion: XCTUnwrap(PluginAPIVersion(api)))
    }

    @discardableResult
    private func write(_ version: String, api: String?, to folder: String = "src", id: String = "demo") throws -> URL {
        let source = root.appendingPathComponent(folder).appendingPathComponent(id)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{ "id": "\#(id)", "name": "Demo", "version": "\#(version)", \#(api.map { #""apiVersion": \#($0), "# } ?? "")"engine": { "env": "js", "entry": "a.js" } }"#.utf8)
            .write(to: source.appendingPathComponent("plugin.json"))
        try Data().write(to: source.appendingPathComponent("a.js"))
        return source
    }

    func testVersions() {
        XCTAssertEqual(PluginAPIVersion("1.12.3"), PluginAPIVersion(1, 12, 3))
        XCTAssertEqual(PluginAPIVersion(1, 12, 3).description, "1.12.3")
        for bad in ["", "1", "1.0", "1.0.0.0", "1..0", "1.0.", "v1.0.0", "1.0.0-beta", "1.0.x", "01.0.0", "1.+1.0", "1.-1.0", " 1.0.0", "1.0.99999999999999999999"] {
            XCTAssertNil(PluginAPIVersion(bad), bad)
        }
        let order = ["1.0.0", "1.0.2", "1.0.10", "1.2.0", "1.10.0", "2.0.0", "10.0.0"].compactMap { PluginAPIVersion($0) }
        XCTAssertEqual(order.count, 7)
        XCTAssertEqual(order.reversed().sorted(), order)
    }

    func testWhatIsWritten() throws {
        func range(_ text: String) -> PluginAPIRange? { try? JSONDecoder().decode([PluginAPIRange].self, from: Data("[\(text)]".utf8)).first }
        func fits(_ text: String, _ versions: [String]) throws -> [Bool] {
            let range = try XCTUnwrap(range(text))
            return try versions.map { range.contains(try XCTUnwrap(PluginAPIVersion($0))) }
        }
        // What came later with the same first number only has more.
        XCTAssertEqual(try fits(#""1.2.1""#, ["1.0.0", "1.2.0", "1.2.1", "1.2.2", "1.9.0", "2.0.0"]), [false, false, true, true, true, false])
        XCTAssertEqual(try fits(#"{ "min": "1.2.0", "max": "3.1.0" }"#, ["1.1.9", "1.2.0", "2.0.0", "3.1.0", "3.4.0", "4.0.0"]), [false, true, true, true, true, false])
        // No end left open: nobody knows what comes.
        for bad in ["1", "1.5", #""1""#, #""1.0""#, #"["1.0.0"]"#, #"{ "min": "1.0.0" }"#, #"{ "max": "2.0.0" }"#, #"{ "min": 1, "max": 2 }"#,
                    #"{ "min": "2.0.1", "max": "2.0.0" }"#, "null"] {
            XCTAssertNil(range(bad), bad)
        }
        for text in [#""2.0.0""#, #"{"max":"3.0.0","min":"1.0.0"}"#] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            XCTAssertEqual(String(decoding: try encoder.encode(XCTUnwrap(range(text))), as: UTF8.self), text)
        }
        XCTAssertThrowsError(try PluginManifest.load(from: write("1.0.0", api: "1")))
    }

    func testOnlyWhatFitsIsInstalled() throws {
        let both = #"{ "min": "1.0.0", "max": "2.0.0" }"#
        for (declared, api, fits) in [(nil, "1.0.0", true), (nil, "1.4.0", true), (nil, "2.0.0", false), (#""1.1.0""#, "1.0.0", false), (#""1.1.0""#, "1.1.0", true),
                                      (#""2.0.0""#, "1.9.0", false), (both, "2.3.0", true), (both, "3.0.0", false)] as [(String?, String, Bool)] {
            let source = try write("1.0.0", api: declared), registry = try registry(api)
            if fits { XCTAssertNoThrow(try registry.install(from: source, namespace: "m")) } else {
                XCTAssertThrowsError(try registry.install(from: source, namespace: "m")) {
                    XCTAssertTrue($0.localizedDescription.hasSuffix("; this version has \(api)"), $0.localizedDescription)
                }
            }
        }
    }

    func testAnInstalledOneStopsWithTheAPIAndComesBackWithItsUpdate() throws {
        let before = try registry("1.0.0")
        try before.install(from: write("1.0.0", api: nil), namespace: "m")
        XCTAssertTrue(before.isActive("m/demo"))
        XCTAssertTrue(try registry("1.1.0").isActive("m/demo"), "something was added")

        // The app is newer now, and something else is gone.
        let registry = try registry("2.0.0")
        XCTAssertNotNil(registry.plugin("m/demo"), "it stays, with what it keeps")
        XCTAssertTrue(registry.isIncompatible("m/demo"))
        XCTAssertFalse(registry.isActive("m/demo"))
        XCTAssertTrue(registry.isEnabled("m/demo"), "the user's switch is untouched")
        XCTAssertEqual(registry.enabledPlugins, [])

        // An update that does not fit either leaves it alone.
        XCTAssertThrowsError(try registry.install(from: write("1.1.0", api: #""1.0.0""#), namespace: "m"))
        XCTAssertEqual(registry.plugin("m/demo")?.manifest.version, "1.0.0")
        try registry.install(from: write("2.0.0", api: #"{ "min": "1.0.0", "max": "2.0.0" }"#), namespace: "m")
        XCTAssertFalse(registry.isIncompatible("m/demo"))
        XCTAssertEqual(registry.enabledPlugins.map(\.id), ["m/demo"])
    }

    /// Those come with the app, or were made by it.
    func testBuiltInAndConvertedOnesAlwaysFit() throws {
        try write("1.0.0", api: nil, to: "Builtin", id: "engine")
        let source = root.appendingPathComponent("gopeed")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{ "name": "ext", "author": "a", "title": "Ext", "version": "1.0.0", "scripts": [{ "event": "onResolve", "match": { "urls": ["*://a.test/*"] }, "entry": "i.js" }] }"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data().write(to: source.appendingPathComponent("i.js"))
        let registry = try registry("7.0.0"), converted = try registry.install(from: source, namespace: "local")
        XCTAssertEqual(Set(registry.enabledPlugins.map(\.id)), ["builtin/engine", converted.id])
    }

    /// The plug-ins in this repository: when the API changes, they have to say that they work with it.
    func testOurOwnFit() throws {
        let top = sourceRoot(), fm = FileManager.default
        var found = 0
        for folder in ["App/PreinstalledPlugins", "Samples"] {
            for plugin in try fm.contentsOfDirectory(at: top.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            where fm.fileExists(atPath: plugin.appendingPathComponent("plugin.json").path) {
                found += 1
                XCTAssertTrue(try PluginManifest.load(from: plugin).runs(on: PluginAPI.version), plugin.lastPathComponent)
            }
        }
        XCTAssertGreaterThan(found, 4)
    }

    private func sourceRoot(_ file: String = #filePath) -> URL { URL(fileURLWithPath: file).appendingPathComponent("../../../../..").standardizedFileURL }
}
