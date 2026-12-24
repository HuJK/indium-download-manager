import XCTest
@testable import DMCore

/// Market minimum versions (user decision 2026-12-21): an installed version below it is revoked -
/// the market won't install it again - but it keeps running; the app shows a warning with the reason.
final class PluginRevocationTests: XCTestCase {
    @MainActor func testMinimumVersionWarnsButDoesNotStopInstalledVersions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let source = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{ "id": "demo", "name": "Demo", "version": "1.2.0", "type": "task" }"#.utf8)
            .write(to: source.appendingPathComponent("plugin.json"))
        let registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        let plugin = try registry.install(from: source, namespace: "m")
        XCTAssertEqual(plugin.id, "m/demo")
        var changes = 0
        registry.onChange = { changes += 1 }

        registry.setMinimumVersions(["demo": "1.1"], reasons: ["demo": "old versions are broken"], market: "m")
        XCTAssertFalse(registry.isRevoked("m/demo"))
        XCTAssertNil(registry.revocationReason("m/demo"), "a reason shows only while the installed version is revoked")

        registry.setMinimumVersions(["demo": "1.10"], reasons: ["demo": "uploads cookies before 1.2"], market: "m")
        XCTAssertTrue(registry.isRevoked("m/demo"))
        XCTAssertEqual(registry.revocationReason("m/demo"), "uploads cookies before 1.2")
        XCTAssertTrue(registry.isEnabled("m/demo"), "the user's switch is untouched")
        XCTAssertTrue(registry.isActive("m/demo"), "revoked plugins keep running")
        XCTAssertEqual(registry.enabledPlugins.map(\.id), ["m/demo"])
        XCTAssertEqual(changes, 0, "nothing that runs changed, so engines are not re-registered")

        // Another market's minimum versions do not touch this one.
        registry.setMinimumVersions(["demo": "inf"], reasons: ["demo": "x"], market: "other")
        XCTAssertEqual(registry.minimumVersions["m/demo"], "1.10")
        XCTAssertEqual(registry.revocationReason("m/demo"), "uploads cookies before 1.2")

        // Fixed: the market lowers the minimum to the installed version.
        registry.setMinimumVersions(["demo": "1.2.0"], market: "m")
        XCTAssertFalse(registry.isRevoked("m/demo"))
        XCTAssertNil(registry.revocationReason("m/demo"))

        registry.setMinimumVersions(["demo": PluginVersion.delisted], reasons: ["demo": "malicious script found"], market: "m")
        XCTAssertTrue(registry.isRevoked("m/demo"))
        XCTAssertTrue(registry.isActive("m/demo"))
        XCTAssertEqual(registry.revocationReason("m/demo"), "malicious script found")
        registry.setMinimumVersions([:], market: "m")
        XCTAssertFalse(registry.isRevoked("m/demo"))
        XCTAssertNil(registry.revocationReasons["m/demo"])
    }

    /// Without its update source a plugin is delisted, and it is not when the source is added back.
    @MainActor func testAPluginWithoutItsSourceIsDelisted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{ "id": "demo", "version": "1.2.0" }"#.utf8).write(to: source.appendingPathComponent("plugin.json"))
        let registry = PluginRegistry(layout: StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"),
                                                            supportRoot: root.appendingPathComponent("Support")), builtinDirectory: nil)
        try registry.install(from: source, namespace: "m")
        XCTAssertFalse(registry.isRevoked("m/demo"), "not checked")
        registry.setSources(["m", "local"])
        XCTAssertFalse(registry.isDelisted("m/demo"))
        registry.setMinimumVersions(["demo": "2"], reasons: ["demo": "old versions are broken"], market: "m")
        XCTAssertTrue(registry.isRevoked("m/demo"))
        XCTAssertFalse(registry.isDelisted("m/demo"), "a newer version is fine")
        registry.setSources(["local"])
        XCTAssertTrue(registry.isDelisted("m/demo"))
        XCTAssertTrue(registry.hasNoSource("m/demo"))
        XCTAssertNil(registry.revocationReason("m/demo"), "the market's reason is not why")
        XCTAssertTrue(registry.isActive("m/demo"), "it keeps running")
        registry.setMinimumVersions([:], market: "m")
        registry.setSources(["m"])
        XCTAssertFalse(registry.isRevoked("m/demo"))
    }
}
