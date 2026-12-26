import XCTest
@testable import DMCore

/// The market's reviewed permissions are the limit (plan section 15).
@MainActor
final class ReviewedPermissionsTests: XCTestCase {
    private func permissions(_ json: String) throws -> AreaPermissions { try AreaPermissions(reviewed: Data(json.utf8)) }
    private func hosts(_ list: [String]) -> [HostPattern] { list.map { HostPattern($0) } }

    func testHostsAreHeldToWhatBothListsMatch() {
        XCTAssertTrue(HostPattern("*").covers(HostPattern("*.a.com")))
        XCTAssertTrue(HostPattern("*.a.com").covers(HostPattern("a.com")))
        XCTAssertTrue(HostPattern("*.a.com").covers(HostPattern("*.b.a.com")))
        XCTAssertFalse(HostPattern("*.a.com").covers(HostPattern("*")))
        XCTAssertFalse(HostPattern("*.a.com").covers(HostPattern("evila.com")))
        XCTAssertFalse(HostPattern("a.com").covers(HostPattern("*.a.com")))
        XCTAssertEqual(HostPattern.common(hosts(["*"]), hosts(["a.com", "*.b.com"])), hosts(["a.com", "*.b.com"]),
                       "asking for everything gets what was reviewed")
        XCTAssertEqual(HostPattern.common(hosts(["x.b.com", "c.com"]), hosts(["a.com", "*.b.com"])), hosts(["x.b.com"]))
        XCTAssertEqual(HostPattern.common(hosts(["a.com"]), []), [])
    }

    /// A login it only uses and sockets of its own: each is one thing, both are the login itself (2026-12-25).
    func testSocketsMakeALoginReadable() throws {
        let login = try permissions(#"{"network":["a.com"],"cookies":"managed"}"#), sockets = try permissions(#"{"network":["a.com"],"sockets":["tcp"]}"#)
        let both = try permissions(#"{"network":["a.com"],"cookies":"managed","sockets":["tcp"]}"#)
        XCTAssertEqual([login, sockets, both].map(\.readsCookies), [false, false, true])
        XCTAssertEqual(both.beyond(login), ["cookies: read", "sockets: tcp"])
        XCTAssertEqual(both.beyond(sockets), ["cookies: read"])
        XCTAssertEqual(both.beyond(both), [])
        // Whose it is: a site the area may connect to, for an area that has the login.
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(#"""
        { "id": "p", "name": "P", "version": "1", "operation": { "entry": "o.js", "permissions": { "network": ["a.com", "*.b.com"], "cookies": "managed" } },
          "engine": { "entry": "e.js", "permissions": { "network": ["a.com"], "sockets": ["udp"] } } }
        """#.utf8))
        let operation = try XCTUnwrap(manifest.operation?.permissions), engine = try XCTUnwrap(manifest.engine?.permissions)
        XCTAssertEqual(["a.com", "x.b.com", "c.com"].map { manifest.readsCookies(of: $0, in: operation) }, [true, true, false])
        XCTAssertFalse(manifest.readsCookies(of: "a.com", in: engine))
    }

    func testEveryKindOfPermissionIsHeld() throws {
        let asked = try permissions("""
        {"network":["*"],"cookies":"read","cookiesAdjustable":true,"sockets":["tcp","udp"],"tasks":true,
         "engines":["market/x"],"storage":true,"web":{"navigate":["a.com","b.com"],"script":"page","sniff":["all"],"openApps":"event"}}
        """)
        XCTAssertEqual(asked.limited(to: asked), asked)
        XCTAssertEqual(asked.beyond(asked), [])
        let reviewed = try permissions("""
        {"network":["a.com"],"cookies":"managed","tasks":true,"sockets":["tcp"],"web":{"navigate":["a.com"],"script":"isolated","sniff":["hls"]}}
        """)
        let held = asked.limited(to: reviewed)
        XCTAssertEqual(held.network, hosts(["a.com"]))
        XCTAssertEqual(held.cookies, .managed)
        XCTAssertFalse(held.cookiesAdjustable, "custody off would be `read`")
        XCTAssertEqual(held.web?.navigate, hosts(["a.com"]))
        XCTAssertEqual(held.web?.script, "isolated")
        XCTAssertEqual(held.web?.sniff, ["hls"])
        XCTAssertNil(held.web?.openApps)
        XCTAssertEqual(held.sockets, ["tcp"])
        XCTAssertTrue(held.tasks)
        XCTAssertFalse(held.storage)
        XCTAssertEqual(held.engines, [])
        XCTAssertEqual(held.beyond(reviewed), [])
        XCTAssertEqual(asked.beyond(reviewed), ["network: *", "cookies: read", "cookiesAdjustable", "web.navigate: b.com", "web.script: page",
                                                "web.sniff: all", "web.openApps", "sockets: udp", "engines: market/x", "storage"])
        XCTAssertNil(asked.limited(to: AreaPermissions()).web)
        XCTAssertEqual(try permissions(#"{"navigate":["a.com"]}"#).navigate, hosts(["a.com"]), "the first format")
    }

    func testAnInstalledPluginIsHeldAndStaysHeld() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reviewed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let source = root.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("""
        {"id":"demo","name":"Demo","version":"1.0","type":"task","operation":{"env":"js","entry":"a.js","permissions":{"network":["*"],"tasks":true,"storage":true}},
         "engine":{"env":"js","entry":"e.js","permissions":{"network":["*"]}}}
        """.utf8).write(to: source.appendingPathComponent("plugin.json"))
        let registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        let reviewed = AreaPermissions(network: hosts(["a.com"]), tasks: true)
        let plugin = try registry.install(from: source, namespace: "market", reviewed: reviewed)
        XCTAssertEqual(plugin.manifest.operation?.permissions, AreaPermissions(network: hosts(["a.com"]), tasks: true))
        XCTAssertEqual(plugin.manifest.engine?.permissions, AreaPermissions(network: hosts(["a.com"])))
        XCTAssertEqual(PluginRegistry(layout: layout, builtinDirectory: nil).plugin("market/demo")?.manifest, plugin.manifest, "after a restart")

        // The index says less for the installed version: it is held to that. It says more: the user has not agreed.
        registry.setReviewed(["demo": AreaPermissions(tasks: true)], market: "market")
        XCTAssertEqual(registry.plugin("market/demo")?.manifest.permissions.network, [])
        registry.setReviewed(["demo": AreaPermissions(network: hosts(["*"]), tasks: true)], market: "market")
        XCTAssertEqual(registry.plugin("market/demo")?.manifest.permissions.network, [])

        // A folder of the user's own is not a market's.
        XCTAssertEqual(try registry.install(from: source, namespace: "local").manifest.permissions.network, hosts(["*"]))
    }

    /// A folder beside it whose name begins as its own does is not inside of it.
    func testAConversionReadsOnlyTheExtensionsOwnFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gopeed-\(UUID().uuidString)"), own = root.appendingPathComponent("ext"), other = root.appendingPathComponent("ext-other")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [own, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        func convert(_ entry: String) throws -> PluginManifest {
            try Data(#"{"name":"x","author":"y","title":"X","version":"1","scripts":[{"event":"onResolve","match":{"urls":["*://a.com/*"]},"entry":"\#(entry)"}]}"#.utf8).write(to: own.appendingPathComponent("manifest.json"))
            return try GopeedConversion.convert(directory: own, record: nil)
        }
        let script = Data("gopeed.runtime.webview.open()".utf8)
        try script.write(to: other.appendingPathComponent("i.js"))
        XCTAssertNotEqual(try convert("../ext-other/i.js").permissions.navigate, hosts(["*"]))
        try script.write(to: own.appendingPathComponent("i.js"))
        XCTAssertEqual(try convert("i.js").permissions.navigate, hosts(["*"]))
    }

    func testAConvertedExtensionIsHeldByItsHosts() {
        var manifest = GopeedConversion.convert(GopeedManifestSummary(name: "x", author: "y", title: "X", version: "1", scripts: [
            .init(event: "onResolve", match: .init(urls: ["*://a.com/*"]), entry: "i.js"),
        ]), record: nil) { _ in "gopeed.runtime.webview.open()" }
        XCTAssertEqual(manifest.permissions.network, hosts(["*"]))
        manifest.limit(to: AreaPermissions(network: hosts(["*.a.com"])))
        XCTAssertEqual(manifest.permissions.network, hosts(["*.a.com"]))
        XCTAssertEqual(manifest.permissions.navigate, hosts(["*.a.com"]))
        XCTAssertTrue(manifest.permissions.tasks && manifest.permissions.storage, "the conversion's own")
    }
}
