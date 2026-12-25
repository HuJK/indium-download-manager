import XCTest
@testable import DMCore

/// The browser declaration (plan section 10, point 8) and how web-page downloads are handled.
final class BrowserManifestTests: XCTestCase {
    private func decode(_ json: String) throws -> PluginManifest {
        try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8))
    }

    func testBrowserOnlyPluginIsJustADeclaration() throws {
        let m = try decode("""
        { "id": "webdownload", "name": "Web Downloads", "version": "0.2.0", "type": "task",
          "operation": { "env": "web",
            "browser": { "title": "Browser", "home": "https://www.google.com",
                         "toolbar": [ { "id": "media", "icon": "film", "panel": "ui/panel.html" } ] },
            "scripts": [ { "matches": ["*://*.example.com/*"], "file": "page/sniff.js", "runAt": "start", "frames": "all" } ],
            "permissions": { "web": { "navigate": ["*"], "downloads": { "page": "on", "user": "event" },
                                      "linkMenu": ["download", { "id": "save-image", "title": "Save image", "contexts": ["image"] }] } } } }
        """)
        let op = try XCTUnwrap(m.operation)
        XCTAssertEqual(op.browser?.home, "https://www.google.com")
        XCTAssertEqual(op.browser?.toolbar?.first, PluginToolbarItem(id: "media", icon: "film", panel: "ui/panel.html"))
        XCTAssertNil(op.entry)
        let web = try XCTUnwrap(op.permissions.web)
        XCTAssertEqual(web.handling(.page), .on)
        XCTAssertEqual(web.handling(.user), .event)
        XCTAssertTrue(web.offersLinkDownload)
        XCTAssertEqual(web.linkMenu?.last, PluginLinkMenuItem(id: "save-image", title: "Save image", contexts: ["image"]))
        let script = try XCTUnwrap(op.scripts?.first)
        XCTAssertTrue(script.applies(to: URL(string: "https://www.example.com/watch?v=1")!))
        XCTAssertTrue(script.applies(to: URL(string: "https://example.com/")!))
        XCTAssertFalse(script.applies(to: URL(string: "https://example.org/")!))

        // Written back, the declaration reads the same (string items stay strings).
        let again = try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(again, m)
        let text = String(decoding: try JSONEncoder().encode(web), as: UTF8.self)
        XCTAssertTrue(text.contains(#""download""#), text)
    }

    func testDownloadsNotDeclaredAreOnAndUnknownValuesToo() throws {
        let web = WebPermissions(navigate: [HostPattern("*")])
        XCTAssertEqual(web.handling(.page), .on)
        XCTAssertEqual(web.handling(.user), .on)
        XCTAssertFalse(web.offersLinkDownload)
        let odd = WebPermissions(downloads: ["page": "off", "user": "sometimes"])
        XCTAssertEqual(odd.handling(.page), .off)
        XCTAssertEqual(odd.handling(.user), .on)
    }

    /// A page leaves for another app only when the plugin says so.
    func testOtherAppsAreOffUnlessDeclared() throws {
        func leaving(_ web: String) throws -> WebAppLinks? {
            try decode(#"{ "id": "b", "name": "b", "version": "1", "type": "task", "operation": { "env": "web", "browser": {}, "permissions": { "web": \#(web) } } }"#)
                .operation?.permissions.web?.leaving
        }
        XCTAssertEqual(try leaving(#"{ "navigate": ["*"] }"#), .off)
        XCTAssertEqual(try leaving(#"{ "openApps": "on" }"#), .on)
        XCTAssertEqual(try leaving(#"{ "openApps": "event" }"#), .event)
        XCTAssertEqual(try leaving(#"{ "openApps": "sometimes" }"#), .off)
    }

    /// The external WebView (plan section 0): a plugin whose screen is one website.
    func testAPageCanBeAWebsite() throws {
        func plugin(_ operation: String) throws -> PluginManifest {
            try decode(#"{ "id": "drive", "name": "d", "version": "1", "type": "task", "operation": { "env": "web", \#(operation) } }"#)
        }
        let site = try plugin(#""pages": [ { "id": "main", "url": "https://drive.test/files" } ]"#)
        XCTAssertEqual(site.website?.url, URL(string: "https://drive.test/files"))
        XCTAssertTrue(site.showsWebsites)
        XCTAssertNil(site.mainPage?.entry)
        XCTAssertEqual(try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(site)), site)

        let own = try plugin(#""pages": [ { "id": "main", "entry": "index.html" } ]"#)
        XCTAssertNil(own.website)
        XCTAssertFalse(own.showsWebsites)
        XCTAssertTrue(try plugin(#""browser": {}"#).showsWebsites)

        for bad in [#"{ "id": "main" }"#, #"{ "id": "main", "entry": "a.html", "url": "https://a.test/" }"#,
                    #"{ "id": "main", "url": "ftp://a.test/" }"#, #"{ "id": "main", "url": "index.html" }"#] {
            XCTAssertThrowsError(try plugin(#""pages": [ \#(bad) ]"#), bad)
        }
        XCTAssertThrowsError(try plugin(#""browser": {}, "pages": [ { "id": "main", "url": "https://a.test/" } ]"#),
                             "a browser or one website, not both")
    }

    @MainActor func testPreferencesAreKeptPerPlugin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = PluginRegistry(layout: StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support")), builtinDirectory: nil)
        XCTAssertNil(registry.preference("confirmDownloads", for: "local/a"))
        registry.setPreference("confirmDownloads", .bool(true), for: "local/a")
        XCTAssertEqual(registry.preference("confirmDownloads", for: "local/a"), .bool(true))
        XCTAssertNil(registry.preference("confirmDownloads", for: "local/b"))
        registry.setPreference("confirmDownloads", nil, for: "local/a")
        XCTAssertNil(registry.preference("confirmDownloads", for: "local/a"))
    }

    /// A plugin that allows it (`cookiesAdjustable`) gets the user's custody choice in its manifest;
    /// one that does not keeps what it declared (plan section 9).
    @MainActor func testCookieCustodyChoice() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        func source(_ id: String, _ permissions: String) throws -> URL {
            let folder = root.appendingPathComponent("src-" + id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("""
            { "id": "\(id)", "name": "\(id)", "version": "1.0", "type": "task",
              "operation": { "env": "web", "permissions": \(permissions) } }
            """.utf8).write(to: folder.appendingPathComponent("plugin.json"))
            return folder
        }
        let registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        try registry.install(from: source("open", #"{ "cookies": "read", "cookiesAdjustable": true }"#), namespace: "m")
        try registry.install(from: source("kept", #"{ "cookiesAdjustable": true }"#), namespace: "m")
        try registry.install(from: source("fixed", #"{ "cookies": "managed" }"#), namespace: "m")

        var open = try XCTUnwrap(registry.plugin("m/open"))
        XCTAssertTrue(open.cookieCustodyAdjustable)
        XCTAssertFalse(open.cookieCustody)
        XCTAssertNil(open.declaredCookies)

        registry.setCookieCustody(true, for: "m/open")
        open = try XCTUnwrap(registry.plugin("m/open"))
        XCTAssertEqual(open.manifest.permissions.cookies, .managed, "read becomes managed: the app attaches the cookies")
        XCTAssertTrue(open.cookieCustody)
        XCTAssertEqual(open.declaredCookies, .read)

        registry.setCookieCustody(nil, for: "m/open")
        open = try XCTUnwrap(registry.plugin("m/open"))
        XCTAssertEqual(open.manifest.permissions.cookies, .read)
        XCTAssertNil(open.declaredCookies)

        registry.setCookieCustody(false, for: "m/kept")
        let kept = try XCTUnwrap(registry.plugin("m/kept"))
        XCTAssertEqual(kept.manifest.permissions.cookies, .read)
        XCTAssertEqual(kept.declaredCookies, CookieAccess.none)

        registry.setCookieCustody(false, for: "m/fixed")
        let fixed = try XCTUnwrap(registry.plugin("m/fixed"))
        XCTAssertFalse(fixed.cookieCustodyAdjustable)
        XCTAssertEqual(fixed.manifest.permissions.cookies, .managed, "not adjustable: the choice is ignored")
        XCTAssertNil(registry.preference(PluginRegistry.cookieCustodyKey, for: "m/fixed"))
    }
}
