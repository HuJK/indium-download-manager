import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import DMCore

final class UserscriptTests: XCTestCase {
    static let sample = """
    // ==UserScript==
    // @name         Wide Video
    // @name:zh-TW   \u{5F71}\u{7247}\u{52A0}\u{5BEC}
    // @namespace    https://example.org/users/1
    // @version      1.2.0
    // @description  Makes the player wide
    // @description:zh-TW  \u{628A}\u{64AD}\u{653E}\u{5668}\u{52A0}\u{5BEC}
    // @author       someone
    // @match        https://www.example.com/watch*
    // @match        https://example.com/search?q=*
    // @include      /^https://m\\.example\\.com/.*$/
    // @exclude      *://www.example.com/watch/live*
    // @run-at       document-start
    // @grant        none
    // @license      MIT
    // @noframes
    // ==/UserScript==
    (function () { 'use strict'; document.title += ' (wide)'; })();
    """

    func testMetadataParsing() throws {
        let meta = try XCTUnwrap(UserscriptMetadata.parse(Self.sample))
        XCTAssertEqual(meta.first("name"), "Wide Video")
        XCTAssertEqual(meta.translations("name"), ["zh-TW": "\u{5F71}\u{7247}\u{52A0}\u{5BEC}"])
        XCTAssertEqual(meta.values("match").count, 2)
        XCTAssertTrue(meta.has("noframes"))
        XCTAssertTrue(meta.block.hasPrefix("// ==UserScript=="))
        XCTAssertTrue(meta.block.hasSuffix("// ==/UserScript=="))
        XCTAssertNil(UserscriptMetadata.parse("console.log(1)"))
        XCTAssertNil(UserscriptMetadata.parse("// ==UserScript==\n// @name x\n"), "an unclosed block is not metadata")
    }

    @MainActor func testPageWorldScript() throws {
        let meta = try XCTUnwrap(UserscriptMetadata.parse(Self.sample))
        let m = UserscriptConversion.convert(meta, file: "wide.user.js", record: nil, exists: { _ in false }).localized(for: ["zh-Hant-TW"])
        XCTAssertEqual(m.type, .script)
        XCTAssertTrue(m.isUserscriptCompat)
        XCTAssertEqual(m.name, "\u{5F71}\u{7247}\u{52A0}\u{5BEC}")
        XCTAssertEqual(m.summary, "\u{628A}\u{64AD}\u{653E}\u{5668}\u{52A0}\u{5BEC}")
        XCTAssertEqual(m.version, "1.2.0")
        XCTAssertTrue(m.id.hasPrefix("userscript-"))
        XCTAssertEqual(m.id, UserscriptConversion.convert(meta, file: "other.user.js", record: nil, exists: { _ in false }).id,
                       "the id comes from @namespace and @name, not the file")
        XCTAssertTrue(PluginRegistry.isValidComponent(m.id))
        XCTAssertNil(m.unsupported)
        XCTAssertEqual(m.permissions.web?.script, "page")
        XCTAssertFalse(m.permissions.storage)
        XCTAssertNil(m.mainPage)
        XCTAssertEqual(m.requiredEnvs, [])
        let script = try XCTUnwrap(m.attachedScripts.first)
        XCTAssertEqual(script.runAt, "start")
        XCTAssertEqual(script.frames, "main")
        XCTAssertEqual(m.userscript?.license, "MIT")

        XCTAssertTrue(script.applies(to: URL(string: "https://www.example.com/watch?v=1")!))
        XCTAssertTrue(script.applies(to: URL(string: "https://example.com/search?q=cats")!), "@match with a query")
        XCTAssertFalse(script.applies(to: URL(string: "https://example.com/search?x=1")!))
        XCTAssertTrue(script.applies(to: URL(string: "https://m.example.com/anything")!), "regex @include")
        XCTAssertFalse(script.applies(to: URL(string: "https://www.example.com/watch/live/9")!), "@exclude")
        XCTAssertFalse(script.applies(to: URL(string: "https://other.org/watch")!))
    }

    func testGrantsAndPermissions() throws {
        let source = """
        // ==UserScript==
        // @name     Saver
        // @match    https://a.example/*
        // @grant    GM_setValue
        // @grant    GM_getValue
        // @grant    GM_download
        // @grant    GM_addStyle
        // @grant    unsafeWindow
        // @connect  api.example
        // @connect  self
        // @require  https://cdn.example/lib.js
        // @require  https://cdn.example/missing.js
        // @resource css https://cdn.example/a.css
        // ==/UserScript==
        """
        let meta = try XCTUnwrap(UserscriptMetadata.parse(source))
        let pinned = UserscriptConversion.requireFile(for: "https://cdn.example/lib.js")
        XCTAssertTrue(pinned.hasPrefix("require/") && pinned.hasSuffix(".js"))
        let m = UserscriptConversion.convert(meta, file: "s.user.js", record: nil, exists: { $0 == pinned })
        XCTAssertEqual(m.permissions.web?.script, "page", "unsafeWindow with GM_*: the page's world, through the channel")
        XCTAssertTrue(m.permissions.storage)
        XCTAssertTrue(m.permissions.tasks)
        XCTAssertEqual(m.permissions.network, [HostPattern("*.api.example")], "a @connect domain covers its subdomains")
        XCTAssertEqual(m.unsupported, ["@require https://cdn.example/missing.js", "@resource css"])
        XCTAssertEqual(m.attachedScripts.first?.requires, [pinned])
        XCTAssertEqual(m.attachedScripts.first?.runAt, "end")
        XCTAssertEqual(m.attachedScripts.first?.frames, "all")
    }

    func testNoGrantLineGrantsWhatTheScriptUses() throws {
        let source = "// ==UserScript==\n// @name Guess\n// @match *://*/*\n// ==/UserScript==\nGM_addStyle('a{}');\n"
        let meta = try XCTUnwrap(UserscriptMetadata.parse(source))
        XCTAssertEqual(UserscriptConversion.usedGrants(in: source), ["GM_addStyle"])
        let page = UserscriptConversion.convert(meta, file: "g.user.js", record: nil, source: source, exists: { _ in false })
        XCTAssertEqual(page.permissions.web?.script, "page")
        let usesValues = source + "GM_getValue('k');\n"
        let isolated = UserscriptConversion.convert(meta, file: "g.user.js", record: nil, source: usesValues, exists: { _ in false })
        XCTAssertNil(isolated.permissions.web?.script)
        XCTAssertNil(isolated.unsupported)
    }

    func testWorldsAndUnsupportedGrants() throws {
        func convert(_ lines: String, inject: String? = nil) throws -> PluginManifest {
            let source = "// ==UserScript==\n// @name W\n// @match https://a.example/*\n\(lines)"
                + (inject.map { "// @inject-into \($0)\n" } ?? "") + "// ==/UserScript==\n"
            let meta = try XCTUnwrap(UserscriptMetadata.parse(source))
            return UserscriptConversion.convert(meta, file: "w.user.js", record: nil, source: source, exists: { _ in false })
        }
        let values = try convert("// @grant GM_setValue\n// @grant GM_xmlhttpRequest\n// @connect api.example.com\n")
        XCTAssertNil(values.permissions.web?.script, "the app's channel without unsafeWindow: the plugin's own world")
        XCTAssertNil(values.unsupported)
        XCTAssertTrue(UserscriptConversion.needsBridge(values.userscript?.grants ?? []))
        let page = try convert("// @grant GM_setValue\n", inject: "page")
        XCTAssertEqual(page.permissions.web?.script, "page")
        let content = try convert("// @grant unsafeWindow\n", inject: "content")
        XCTAssertNil(content.permissions.web?.script)
        XCTAssertEqual(content.unsupported, ["unsafeWindow"], "the own world cannot reach the page's window")
        let tm = try convert("// @grant GM_cookie\n// @grant GM_openInTab\n// @grant GM_registerMenuCommand\n// @grant GM_foo\n")
        XCTAssertEqual(tm.unsupported, ["GM_foo"])
        XCTAssertFalse(UserscriptConversion.needsBridge(["GM_addStyle", "GM_getResourceText", "unsafeWindow"]))
    }

    func testCookiesReachTheScriptsOwnSites() throws {
        func cookie(_ name: String, _ domain: String, path: String = "/", secure: Bool = false, httpOnly: Bool = false) -> HTTPCookie {
            var p: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "v", .domain: domain, .path: path]
            if secure { p[.secure] = "TRUE" }
            if httpOnly { p[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            return HTTPCookie(properties: p)!
        }
        let jar = [cookie("a", "www.example.com"), cookie("b", ".example.com"), cookie("c", "api.example.com"),
                   cookie("d", "www.example.com", path: "/app"), cookie("e", "other.test"), cookie("f", "www.example.com", secure: true)]
        let page = URL(string: "https://www.example.com/app/x")!
        let matched = Set(["https://other.test/watch/1"])
        let applies = { (url: URL) in matched.contains(url.absoluteString) || url.host == "cdn.example.net" }
        func names(_ details: [String: Any]) -> [String] {
            UserscriptCookies.list(jar, details: .init(details), page: page, applies: applies).map(\.name).sorted()
        }
        XCTAssertEqual(names([:]), ["a", "b", "d", "f"], "the cookies the page itself sends")
        XCTAssertEqual(names(["url": "http://www.example.com/"]), ["a", "b"])
        XCTAssertEqual(names(["domain": "example.com"]), ["a", "b", "d", "f"], "api.example.com is another site")
        XCTAssertEqual(names(["url": "https://other.test/"]), [], "not the page's site, not its @match")
        XCTAssertEqual(names(["name": "d"]), ["d"])
        // Its own @match/@include reach further.
        XCTAssertTrue(UserscriptCookies.allows(host: "cdn.example.net", page: page, applies: applies))
        XCTAssertTrue(UserscriptCookies.allows(host: ".example.com", page: page, applies: applies))
        XCTAssertFalse(UserscriptCookies.allows(host: "evil.test", page: page, applies: applies))

        let set = try UserscriptCookies.make(["name": "n", "value": "1", "domain": "example.com", "httpOnly": true,
                                              "expirationDate": 4_102_444_800.0, "sameSite": "lax"],
                                             page: page, applies: applies).get()
        XCTAssertEqual(set.domain, ".example.com")
        XCTAssertTrue(set.isHTTPOnly)
        #if canImport(Darwin)
        XCTAssertEqual(set.sameSitePolicy, .sameSiteLax)
        #endif
        XCTAssertEqual(UserscriptCookies.object(set)["hostOnly"] as? Bool, false)
        XCTAssertEqual(UserscriptCookies.object(set)["session"] as? Bool, false)
        XCTAssertThrowsError(try UserscriptCookies.make(["name": "n", "url": "https://evil.test/"], page: page, applies: applies).get())
        XCTAssertThrowsError(try UserscriptCookies.make(["name": "n", "domain": "other.test"], page: page, applies: applies).get())
        XCTAssertThrowsError(try UserscriptCookies.make(["name": "a;b"], page: page, applies: applies).get())
        XCTAssertEqual(UserscriptCookies.deleting(jar, details: .init(["name": "b"]), page: page, applies: applies).map(\.name), ["b"])
        XCTAssertTrue(UserscriptRules.isAllowed(.cookie, grants: ["GM.cookie"], permissions: AreaPermissions()))
        XCTAssertFalse(UserscriptRules.isAllowed(.cookie, grants: ["GM_xmlhttpRequest"], permissions: AreaPermissions()))
    }

    func testConnectPatterns() throws {
        XCTAssertEqual(UserscriptConversion.connectPatterns(["example.com", "*.cdn.example", "self", "*", "localhost",
                                                              "192.168.1.2", "", " api.example.org "]),
                       [HostPattern("*.example.com"), HostPattern("*.cdn.example"), HostPattern("*"),
                        HostPattern("localhost"), HostPattern("192.168.1.2"), HostPattern("*.api.example.org")])
        let source = "// ==UserScript==\n// @name N\n// @match https://a.example/*\n// @grant GM_xmlhttpRequest\n// ==/UserScript==\n"
        let meta = try XCTUnwrap(UserscriptMetadata.parse(source))
        let sideloaded = UserscriptConversion.convert(meta, file: "n.user.js", record: nil, exists: { _ in false })
        XCTAssertEqual(sideloaded.permissions.network, [HostPattern("*")], "side-loaded, no @connect: any site, like Gopeed")
        let record = try JSONDecoder().decode(PluginManifest.self, from: Data(#"{ "id": "n", "name": "n", "version": "1" }"#.utf8))
        let reviewed = UserscriptConversion.convert(meta, file: "n.user.js", record: record, exists: { _ in false })
        XCTAssertEqual(reviewed.permissions.network, [], "a market record without network: none")
    }

    func testPinnedResources() throws {
        let url = "https://cdn.example/style.css"
        let source = "// ==UserScript==\n// @name R\n// @match https://a.example/*\n// @resource css \(url)\n"
            + "// @resource logo https://cdn.example/logo.png\n// @grant GM_getResourceText\n// ==/UserScript==\n"
        let meta = try XCTUnwrap(UserscriptMetadata.parse(source))
        let pinned = UserscriptConversion.resourceFile(for: url)
        XCTAssertTrue(pinned.hasPrefix("resource/"))
        let m = UserscriptConversion.convert(meta, file: "r.user.js", record: nil, exists: { $0 == pinned })
        XCTAssertEqual(m.unsupported, ["@resource logo"])
        XCTAssertEqual(m.userscript?.resources["css"], url)
        XCTAssertEqual(UserscriptRules.mimeType(forResource: url), "text/css")
        XCTAssertEqual(UserscriptRules.mimeType(forResource: "https://x/y.PNG?v=2"), "image/png")
        XCTAssertEqual(UserscriptRules.mimeType(forResource: "https://x/y"), "application/octet-stream")
    }

    func testChannelRules() {
        var permissions = AreaPermissions()
        XCTAssertFalse(UserscriptRules.isAllowed(.setValues, grants: ["GM_setValue"], permissions: permissions),
                       "storage needs the permission too")
        permissions.storage = true
        XCTAssertTrue(UserscriptRules.isAllowed(.setValues, grants: ["GM.setValue"], permissions: permissions))
        XCTAssertFalse(UserscriptRules.isAllowed(.xhr, grants: ["GM_setValue"], permissions: permissions))
        XCTAssertTrue(UserscriptRules.isAllowed(.xhr, grants: ["GM.xmlHttpRequest"], permissions: permissions))
        XCTAssertFalse(UserscriptRules.isAllowed(.download, grants: ["GM_download"], permissions: permissions))
        permissions.tasks = true
        XCTAssertTrue(UserscriptRules.isAllowed(.download, grants: ["GM_download"], permissions: permissions))
        XCTAssertTrue(UserscriptRules.isAllowed(.poll, grants: [], permissions: AreaPermissions()))
        XCTAssertFalse(UserscriptRules.isAllowed(.clipboard, grants: ["GM_notification"], permissions: permissions))

        let network = [HostPattern("*.example.com")]
        XCTAssertTrue(UserscriptRules.allowsConnection(to: URL(string: "https://api.example.com/x")!, network: network, pageHost: nil))
        XCTAssertTrue(UserscriptRules.allowsConnection(to: URL(string: "http://example.com/")!, network: network, pageHost: nil))
        XCTAssertFalse(UserscriptRules.allowsConnection(to: URL(string: "https://evil.test/")!, network: network, pageHost: nil))
        XCTAssertTrue(UserscriptRules.allowsConnection(to: URL(string: "https://page.test/api")!, network: [], pageHost: "page.test"),
                      "the page's own site")
        XCTAssertFalse(UserscriptRules.allowsConnection(to: URL(string: "ftp://example.com/")!, network: [HostPattern("*")], pageHost: nil))
        XCTAssertFalse(UserscriptRules.allowsConnection(to: URL(string: "file:///etc/hosts")!, network: [HostPattern("*")], pageHost: nil))
        XCTAssertNotNil(UserscriptRules.tabURL("https://a.example/x"))
        XCTAssertNil(UserscriptRules.tabURL("javascript:alert(1)"))
    }

    func testValues() throws {
        let store = MemoryKeyValueStore()
        var changes = try UserscriptRules.apply(["a": "1", "b": #"{"x":[1,2]}"#], to: store)
        XCTAssertEqual(changes.map(\.key), ["a", "b"])
        changes = try UserscriptRules.apply(["a": "1", "b": nil, "c": #""text""#], to: store)
        XCTAssertEqual(changes, [UserscriptRules.ValueChange(key: "b", old: #"{"x":[1,2]}"#, new: nil),
                                 UserscriptRules.ValueChange(key: "c", old: nil, new: #""text""#)],
                       "setting the same value is not a change")
        XCTAssertThrowsError(try UserscriptRules.apply(["d": "not json", "e": "2"], to: store))
        XCTAssertNil(store.get("e"), "nothing changes when one value is invalid")
        let big = "\"" + String(repeating: "x", count: UserscriptRules.maxValueBytes - 10) + "\""
        for i in 0..<4 { try UserscriptRules.apply(["big\(i)": big], to: store) }
        XCTAssertThrowsError(try UserscriptRules.apply(["big4": big], to: store)) {
            XCTAssertEqual($0 as? UserscriptRules.ValueError, .full)
        }
        store.set("broken", "{")
        let snapshot = UserscriptRules.snapshot(of: store)
        XCTAssertNil(snapshot["broken"])
        XCTAssertEqual(snapshot["a"], "1")
    }

    func testRequestBuilding() throws {
        let json = #"""
        { "id": "1", "method": "post", "url": "https://api.example.com/x?q=1",
          "headers": { "X-Test": "1", "Host": "evil", "Content-Length": "9" },
          "body": { "base64": "aGk=" }, "timeout": 1500, "user": "u", "password": "p",
          "cookie": "extra=1", "userAgent": "UA", "nocache": true }
        """#
        let request = try JSONDecoder().decode(UserscriptRequest.self, from: Data(json.utf8))
        let built = try XCTUnwrap(request.urlRequest(cookieHeader: "sid=abc"))
        XCTAssertEqual(built.httpMethod, "POST")
        XCTAssertEqual(built.httpBody, Data("hi".utf8))
        XCTAssertEqual(built.timeoutInterval, 1.5)
        XCTAssertEqual(built.value(forHTTPHeaderField: "X-Test"), "1")
        XCTAssertNil(built.value(forHTTPHeaderField: "Host"))
        XCTAssertEqual(built.value(forHTTPHeaderField: "Cookie"), "sid=abc; extra=1")
        XCTAssertEqual(built.value(forHTTPHeaderField: "User-Agent"), "UA")
        XCTAssertEqual(built.value(forHTTPHeaderField: "Authorization"), "Basic dTpw")
        XCTAssertEqual(built.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertFalse(built.httpShouldHandleCookies)

        var anonymous = request
        anonymous.anonymous = true
        XCTAssertNil(anonymous.urlRequest(cookieHeader: "sid=abc")?.value(forHTTPHeaderField: "Cookie"))
        var own = request
        own.headers = ["Cookie": "mine=1"]
        XCTAssertEqual(own.urlRequest(cookieHeader: "sid=abc")?.value(forHTTPHeaderField: "Cookie"), "mine=1",
                       "a Cookie header the script set is sent as it is")
    }

    func testMarketRecordWins() throws {
        let meta = try XCTUnwrap(UserscriptMetadata.parse(Self.sample))
        let record = try JSONDecoder().decode(PluginManifest.self, from: Data("""
        { "id": "wide-video", "name": "wide-video", "version": "1.2.0", "compat": "userscript@1",
          "permissions": { "network": ["api.example.com"] }, "unsupported": ["reviewer note"] }
        """.utf8))
        let m = UserscriptConversion.convert(meta, file: "wide.user.js", record: record, exists: { _ in false })
        XCTAssertEqual(m.id, "wide-video")
        XCTAssertEqual(m.localized(for: ["zh-TW"]).name, "\u{5F71}\u{7247}\u{52A0}\u{5BEC}", "a record name equal to the id means it was not set")
        XCTAssertEqual(m.permissions.network, [HostPattern("api.example.com")])
        XCTAssertEqual(m.unsupported, ["reviewer note"])
    }

    func testLoadFromFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("us-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.sample.write(to: dir.appendingPathComponent("wide.user.js"), atomically: true, encoding: .utf8)
        let bare = try PluginManifest.load(from: dir)
        XCTAssertEqual(bare.type, .script)
        XCTAssertEqual(bare.userscript?.file, "wide.user.js")

        try #"{ "id": "wide", "name": "wide", "version": "1.2.0", "compat": "userscript@1" }"#
            .write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        let recorded = try PluginManifest.load(from: dir)
        XCTAssertEqual(recorded.id, "wide")

        // The converted manifest survives a round trip (the registry may cache it).
        let again = try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(recorded))
        XCTAssertEqual(again, recorded)
    }

    func testURLGlob() throws {
        let glob = try XCTUnwrap(URLGlob("*://*.example.tld/*"))
        XCTAssertTrue(glob.matches(URL(string: "https://www.example.com/a")!))
        XCTAssertTrue(glob.matches(URL(string: "http://m.example.co.uk/")!))
        XCTAssertFalse(glob.matches(URL(string: "https://www.example.com.evil.net/a")!))
        XCTAssertTrue(try XCTUnwrap(URLGlob("*")).matches(URL(string: "https://anything.example/")!))
        XCTAssertTrue(try XCTUnwrap(URLGlob("HTTPS://A.EXAMPLE/*")).matches(URL(string: "https://a.example/x")!), "ignores case")
        XCTAssertTrue(try XCTUnwrap(URLGlob("https://a.example/?q=1")).matches(URL(string: "https://a.example/?q=1")!), "? is literal")
        XCTAssertNil(URLGlob("/[unclosed/"))
    }

    func testMatchPatternQuery() {
        let p = MatchPattern("https://a.example/search?q=*", query: true)!
        XCTAssertTrue(p.matches(URL(string: "https://a.example/search?q=1")!))
        XCTAssertFalse(p.matches(URL(string: "https://a.example/search")!))
        // Without a `?` the query is still ignored, and `accepts` (Gopeed's rule) never compares it.
        XCTAssertTrue(MatchPattern("https://a.example/watch/*", query: true)!.matches(URL(string: "https://a.example/watch?v=1")!))
        XCTAssertFalse(MatchPattern("https://a.example/search?q=*")!.matches(URL(string: "https://a.example/search?q=1")!))
    }

    // MARK: Attaching to host browsers

    private func plugin(_ id: String, _ manifest: PluginManifest) -> InstalledPlugin {
        InstalledPlugin(id: id, namespace: String(id.split(separator: "/")[0]), manifest: manifest,
                        directory: URL(fileURLWithPath: "/tmp/" + id), builtin: false)
    }

    private func host(_ attach: String?) throws -> InstalledPlugin {
        let browser = attach.map { #", "attach": \#($0)"# } ?? ""
        let json = """
        { "id": "browser", "name": "Browser", "version": "1", "type": "task",
          "operation": { "env": "web", "browser": { "title": "B"\(browser) }, "permissions": { "web": { "navigate": ["*"] } } } }
        """
        return plugin("builtin/browser", try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8)))
    }

    private func script(_ id: String, name: String) throws -> InstalledPlugin {
        let meta = try XCTUnwrap(UserscriptMetadata.parse("// ==UserScript==\n// @name \(name)\n// @match https://a.example/*\n// ==/UserScript=="))
        return plugin(id, UserscriptConversion.convert(meta, file: "x.user.js", record: nil, exists: { _ in false }))
    }

    func testAttachListDecoding() throws {
        let all = try JSONDecoder().decode(BrowserAttach.self, from: Data(#"{ "manual": "*" }"#.utf8))
        XCTAssertEqual(all.mode(for: "x/y"), .manual)
        let mixed = try JSONDecoder().decode(BrowserAttach.self, from: Data(#"{ "auto": ["official/a", "friends/*"], "manual": "*" }"#.utf8))
        XCTAssertEqual(mixed.mode(for: "official/a"), .auto)
        XCTAssertEqual(mixed.mode(for: "friends/zz"), .auto)
        XCTAssertEqual(mixed.mode(for: "official/b"), .manual)
        XCTAssertEqual(try JSONDecoder().decode(AttachList.self, from: Data(#"["a/b", "*"]"#.utf8)), .all)
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(AttachList.all), as: UTF8.self), #""*""#)
        let none = BrowserAttach(auto: .only(["official/a"]))
        XCTAssertNil(none.mode(for: "official/b"))
        XCTAssertFalse(AttachList.only(["official/*"]).contains("officialx/a"))
    }

    func testAvailableScripts() throws {
        let a = try script("official/a", name: "B script")
        let b = try script("local/b", name: "A script")
        let notScript = try host(nil)
        let host = try host(#"{ "auto": ["official/a"], "manual": "*" }"#)
        let list = ScriptAttachment.available(for: host, among: [a, b, notScript, host], isRevoked: { _ in false })
        XCTAssertEqual(list.map(\.id), ["local/b", "official/a"], "by name; hosts and the host itself are not scripts")
        XCTAssertEqual(list.map(\.mode), [.manual, .auto])
        XCTAssertFalse(list[0].isOn(choice: nil))
        XCTAssertTrue(list[1].isOn(choice: nil))
        XCTAssertFalse(list[1].isOn(choice: false), "the user can turn an auto script off")
        XCTAssertTrue(list[0].applies(to: URL(string: "https://a.example/x")!))

        let revoked = ScriptAttachment.available(for: host, among: [a], isRevoked: { $0 == "official/a" })
        XCTAssertEqual(revoked.first?.declared, .auto)
        XCTAssertEqual(revoked.first?.mode, .manual, "a revoked script waits for a tick")
        XCTAssertTrue(revoked.first?.revoked ?? false)

        XCTAssertTrue(ScriptAttachment.available(for: try self.host(nil), among: [a, b], isRevoked: { _ in false }).isEmpty,
                      "no attach: no scripts")
        let whitelist = try self.host(#"{ "manual": ["local/b"] }"#)
        XCTAssertEqual(ScriptAttachment.available(for: whitelist, among: [a, b], isRevoked: { _ in false }).map(\.id), ["local/b"])
    }

    func testResponseHeadersHideCookies() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://api.example.com/x")!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain", "Set-Cookie": "sid=secret; HttpOnly", "X-Test": "1"]))
        let text = UserscriptRequest.headerText(response)
        XCTAssertFalse(text.lowercased().contains("set-cookie"))
        XCTAssertFalse(text.contains("secret"))
        XCTAssertEqual(text, "content-type: text/plain\r\nx-test: 1")
    }

    // MARK: Tampermonkey's reading of the metadata (plan section 14, matching the official Tampermonkey)

    func testLenientMatchPatterns() throws {
        func applies(_ pattern: String, _ url: String) throws -> Bool {
            let source = "// ==UserScript==\n// @name M\n// @match \(pattern)\n// ==/UserScript==\n"
            let m = UserscriptConversion.convert(try XCTUnwrap(UserscriptMetadata.parse(source)), file: "m.user.js",
                                                 record: nil, source: source, exists: { _ in false })
            XCTAssertNil(m.unsupported, pattern)
            return try XCTUnwrap(m.attachedScripts.first).applies(to: try XCTUnwrap(URL(string: url)))
        }
        // Strict patterns stay match patterns.
        XCTAssertEqual(UserscriptMatch.rule("*://*.example.com/*"), .pattern("*://*.example.com/*"))
        XCTAssertEqual(UserscriptMatch.rule("<all_urls>"), .pattern("<all_urls>"))
        // http*
        XCTAssertTrue(try applies("http*://example.com/*", "http://example.com/a"))
        XCTAssertTrue(try applies("http*://example.com/*", "https://example.com/a?b=1"))
        XCTAssertFalse(try applies("http*://example.com/*", "ftp://example.com/a"))
        // * in the host and .tld
        XCTAssertTrue(try applies("*://*.google.*/*", "https://www.google.co.uk/search?q=1"))
        XCTAssertTrue(try applies("*://*.google.*/*", "https://google.com/"))
        XCTAssertFalse(try applies("*://*.google.*/*", "https://evil.com/google.com/"))
        XCTAssertTrue(try applies("https://www.example.tld/*", "https://www.example.co.jp/x"))
        XCTAssertFalse(try applies("https://www.example.tld/*", "https://www.example.evil.com.attacker.net/x"))
        // Ports, and no path
        XCTAssertTrue(try applies("http://localhost:8080/*", "http://localhost:8080/x"))
        XCTAssertFalse(try applies("http://localhost:8080/*", "http://localhost:9090/x"))
        XCTAssertTrue(try applies("http://localhost:*/*", "http://localhost:9090/x"))
        XCTAssertTrue(try applies("http*://example.com", "https://example.com/deep/page"))
        // Paths: the query only counts when the pattern has one; a missing trailing slash is ignored.
        XCTAssertTrue(try applies("http*://example.com/watch", "https://example.com/watch/?v=1"))
        XCTAssertFalse(try applies("http*://example.com/watch", "https://example.com/watchlater"))
        XCTAssertTrue(try applies("http*://example.com/s?q=*", "https://example.com/s?q=cat"))
        XCTAssertFalse(try applies("http*://example.com/s?q=*", "https://example.com/s?x=cat"))
        // Not a pattern
        XCTAssertNil(UserscriptMatch.rule("example.com"))
        XCTAssertNil(UserscriptMatch.rule("http*://example.com:abc/*"))
        // @exclude-match goes the same way.
        let source = "// ==UserScript==\n// @name M\n// @match *://*/*\n// @exclude-match http*://*.bank.*/*\n// ==/UserScript==\n"
        let m = UserscriptConversion.convert(try XCTUnwrap(UserscriptMetadata.parse(source)), file: "m.user.js",
                                             record: nil, source: source, exists: { _ in false })
        let script = try XCTUnwrap(m.attachedScripts.first)
        XCTAssertFalse(script.applies(to: URL(string: "https://www.bank.com/login")!))
        XCTAssertTrue(script.applies(to: URL(string: "https://www.example.com/")!))
    }

    func testSandboxUnwrapRunInAndShownMetadata() throws {
        func convert(_ lines: String, exists: @escaping (String) -> Bool = { _ in false }) throws -> PluginManifest {
            let source = "// ==UserScript==\n// @name S\n// @match https://a.example/*\n\(lines)// ==/UserScript==\nvar top = 1;\n"
            return UserscriptConversion.convert(try XCTUnwrap(UserscriptMetadata.parse(source)), file: "s.user.js",
                                                record: nil, source: source, exists: exists)
        }
        let raw = try convert("// @sandbox raw\n// @grant GM_setValue\n")
        XCTAssertEqual(raw.permissions.web?.script, "page", "raw: the page's world, with the channel under a random name")
        XCTAssertEqual(raw.userscript?.sandbox, "raw")
        XCTAssertEqual(try convert("// @sandbox JavaScript\n// @grant GM_setValue\n").permissions.web?.script, "page")
        XCTAssertNil(try convert("// @sandbox DOM\n// @grant none\n").permissions.web?.script, "DOM: the script's own world")
        XCTAssertNil(try convert("// @sandbox raw\n// @inject-into content\n").permissions.web?.script, "@inject-into wins")

        let unwrap = try convert("// @unwrap\n// @grant GM_setValue\n// @grant none\n")
        XCTAssertEqual(unwrap.userscript?.unwrap, true)
        XCTAssertEqual(unwrap.userscript?.grants, [])
        XCTAssertEqual(unwrap.permissions.web?.script, "page")
        XCTAssertEqual(unwrap.unsupported, ["GM_setValue"])
        XCTAssertFalse(unwrap.permissions.storage)

        let incognito = try convert("// @run-in incognito-tabs\n")
        XCTAssertEqual(incognito.unsupported, ["@run-in incognito-tabs"])
        XCTAssertFalse(try XCTUnwrap(incognito.attachedScripts.first).applies(to: URL(string: "https://a.example/x")!))
        let normal = try convert("// @run-in normal-tabs incognito-tabs\n")
        XCTAssertNil(normal.unsupported)
        XCTAssertTrue(try XCTUnwrap(normal.attachedScripts.first).applies(to: URL(string: "https://a.example/x")!))

        let shown = try convert("""
        // @antifeature ads Shows a banner
        // @antifeature:fr ads Montre une pub
        // @tag video
        // @tag  tools
        // @icon https://a.example/icon.png
        // @supportURL https://a.example/issues
        // @copyright 2026, someone

        """, exists: { $0 == UserscriptConversion.resourceFile(for: "https://a.example/icon.png") })
        let info = try XCTUnwrap(shown.userscript)
        XCTAssertEqual(info.antifeatures, ["ads Shows a banner"])
        XCTAssertEqual(info.tags, ["video", "tools"])
        XCTAssertEqual(info.icon, "https://a.example/icon.png")
        XCTAssertEqual(shown.icon, UserscriptConversion.resourceFile(for: "https://a.example/icon.png"), "the market's copy is the icon")
        XCTAssertEqual(info.supportURL, "https://a.example/issues")
        XCTAssertEqual(info.copyright, "2026, someone")
        XCTAssertNil(try convert("// @icon https://a.example/icon.png\n").icon, "no copy in the folder: no icon")
    }

    func testMessagesAndAudio() throws {
        XCTAssertEqual(UserscriptRules.MessageTarget("*"), .all)
        XCTAssertEqual(UserscriptRules.MessageTarget("i3f2a"), .copy("i3f2a"))
        XCTAssertNil(UserscriptRules.MessageTarget("self"), "stays in the page")
        XCTAssertNil(UserscriptRules.MessageTarget(""))
        XCTAssertTrue(UserscriptRules.isAllowed(.message, grants: [], permissions: AreaPermissions()))
        XCTAssertTrue(UserscriptRules.isAllowed(.audio, grants: ["GM.audio"], permissions: AreaPermissions()))
        XCTAssertFalse(UserscriptRules.isAllowed(.audio, grants: ["GM_cookie"], permissions: AreaPermissions()))
        let source = "// ==UserScript==\n// @name A\n// @match https://a.example/*\n// @grant GM_audio\n// @grant GM.audio\n// ==/UserScript==\n"
        let audio = UserscriptConversion.convert(try XCTUnwrap(UserscriptMetadata.parse(source)), file: "a.user.js", record: nil,
                                                 exists: { _ in false })
        XCTAssertNil(audio.unsupported)
        XCTAssertTrue(UserscriptConversion.needsBridge(audio.userscript?.grants ?? []))
    }

    func testTabDataWindowAndMenuScripts() throws {
        func convert(_ lines: String) throws -> PluginManifest {
            let source = "// ==UserScript==\n// @name T\n// @match https://a.example/*\n\(lines)// ==/UserScript==\n"
            return UserscriptConversion.convert(try XCTUnwrap(UserscriptMetadata.parse(source)), file: "t.user.js",
                                                record: nil, source: source, exists: { _ in false })
        }
        let menu = try convert("// @run-at context-menu\n// @grant none\n")
        XCTAssertNil(menu.unsupported)
        XCTAssertEqual(menu.attachedScripts.first?.runAt, "menu")
        XCTAssertEqual(menu.userscript?.runAt, "context-menu", "GM_info keeps what the script wrote")

        let window = try convert("// @grant window.close\n// @grant window.focus\n// @grant window.onurlchange\n// @grant GM_saveTab\n")
        XCTAssertNil(window.unsupported)
        XCTAssertNil(window.permissions.web?.script, "they go through the app: the script's own world")
        let grants = window.userscript?.grants ?? []
        let none = AreaPermissions(network: [])
        for command in [UserscriptRules.Command.closeSelf, .focusSelf, .saveTab, .getTab, .getTabs] {
            XCTAssertTrue(UserscriptRules.isAllowed(command, grants: grants, permissions: none), "\(command)")
            XCTAssertFalse(UserscriptRules.isAllowed(command, grants: ["GM_setValue"], permissions: none), "\(command)")
        }
        XCTAssertFalse(UserscriptRules.isAllowed(.closeSelf, grants: ["window.focus"], permissions: none))
    }

    func testScriptCookiesReplaceSameNameAndRevalidate() throws {
        XCTAssertEqual(UserscriptRequest.mergeCookies("sid=1; theme=dark", "sid=2; extra=x"), "theme=dark; sid=2; extra=x")
        XCTAssertEqual(UserscriptRequest.mergeCookies(nil, "a=1"), "a=1")
        XCTAssertEqual(UserscriptRequest.mergeCookies("a=1", nil), "a=1")
        XCTAssertNil(UserscriptRequest.mergeCookies(nil, " "))
        let json = #"{"id":"1","url":"https://a.example/x","cookie":"sid=2","revalidate":true}"#
        let request = try JSONDecoder().decode(UserscriptRequest.self, from: Data(json.utf8))
        let built = try XCTUnwrap(request.urlRequest(cookieHeader: "sid=1; t=2"))
        XCTAssertEqual(built.value(forHTTPHeaderField: "Cookie"), "t=2; sid=2")
        XCTAssertEqual(built.cachePolicy, .reloadRevalidatingCacheData)
        XCTAssertEqual(built.value(forHTTPHeaderField: "Cache-Control"), "max-age=0")
    }
}
