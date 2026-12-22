import XCTest
@testable import DMCore

/// Market minimum versions (user decision 2026-12-21): an installed version below it is revoked —
/// the market won't install it again — but it keeps running; the app shows a warning with the reason.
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

        registry.setMinimumVersions(["demo": "1.1"], reasons: ["demo": "舊版有問題"], market: "m")
        XCTAssertFalse(registry.isRevoked("m/demo"))
        XCTAssertNil(registry.revocationReason("m/demo"), "a reason shows only while the installed version is revoked")

        registry.setMinimumVersions(["demo": "1.10"], reasons: ["demo": "1.2 以前會上傳 cookie"], market: "m")
        XCTAssertTrue(registry.isRevoked("m/demo"))
        XCTAssertEqual(registry.revocationReason("m/demo"), "1.2 以前會上傳 cookie")
        XCTAssertTrue(registry.isEnabled("m/demo"), "the user's switch is untouched")
        XCTAssertTrue(registry.isActive("m/demo"), "revoked plugins keep running")
        XCTAssertEqual(registry.enabledPlugins.map(\.id), ["m/demo"])
        XCTAssertEqual(changes, 0, "nothing that runs changed, so engines are not re-registered")

        // Another market's minimum versions do not touch this one.
        registry.setMinimumVersions(["demo": "inf"], reasons: ["demo": "x"], market: "other")
        XCTAssertEqual(registry.minimumVersions["m/demo"], "1.10")
        XCTAssertEqual(registry.revocationReason("m/demo"), "1.2 以前會上傳 cookie")

        // Fixed: the market lowers the minimum to the installed version.
        registry.setMinimumVersions(["demo": "1.2.0"], market: "m")
        XCTAssertFalse(registry.isRevoked("m/demo"))
        XCTAssertNil(registry.revocationReason("m/demo"))

        registry.setMinimumVersions(["demo": PluginVersion.delisted], reasons: ["demo": "發現惡意腳本"], market: "m")
        XCTAssertTrue(registry.isRevoked("m/demo"))
        XCTAssertTrue(registry.isActive("m/demo"))
        XCTAssertEqual(registry.revocationReason("m/demo"), "發現惡意腳本")
        registry.setMinimumVersions([:], market: "m")
        XCTAssertFalse(registry.isRevoked("m/demo"))
        XCTAssertNil(registry.revocationReasons["m/demo"])
    }
}
