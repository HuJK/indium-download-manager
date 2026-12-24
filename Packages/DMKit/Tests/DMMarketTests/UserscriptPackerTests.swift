import DMCore
@testable import DMMarket
import Foundation
import XCTest

final class UserscriptPackerTests: XCTestCase {
    let lib = Data("window.lib = 1;\n".utf8)
    let lib2 = Data("window.lib2 = 2;\n".utf8)
    let css = Data("body { color: red }\n".utf8)

    /// A fake network: URL (no fragment) -> body. Records what was asked for.
    final class Net {
        var files: [String: Data] = [:]
        var asked: [String] = []
        func fetch(_ url: URL, _ limit: Int) throws -> Data {
            asked.append(url.absoluteString)
            guard let data = files[url.absoluteString] else { throw URLError(.cannotConnectToHost) }
            return data
        }
    }

    func testPackPinsFilesWritesRecordAndReport() throws {
        let sha384 = UserscriptPacker.digest(lib2, "sha384").base64EncodedString()
        let requireURL = "https://cdn.example/lib.js#sha256=" + Digest.sha256Hex(lib)
        let require2URL = "https://cdn.example/lib2.js#md5=00112233445566778899aabbccddeeff,sha384-" + sha384
        let stage = try makeStage("""
        // ==UserScript==
        // @name        Wide video
        // @version     1.2.0
        // @license     MIT
        // @match       https://video.example/*
        // @grant       GM_xmlhttpRequest
        // @grant       GM_setValue
        // @connect     api.example.com
        // @connect     cdn.other.org
        // @require     \(requireURL)
        // @require     \(require2URL)
        // @resource    css https://cdn.example/a.css
        // ==/UserScript==
        GM_setValue('x', 1);
        """)
        // A committed copy is never trusted.
        try FileManager.default.createDirectory(at: stage.appendingPathComponent("require"), withIntermediateDirectories: true)
        try Data("evil".utf8).write(to: stage.appendingPathComponent("require/0000000000000000.js"))
        let net = Net()
        net.files = ["https://cdn.example/lib.js": lib, "https://cdn.example/lib2.js": lib2, "https://cdn.example/a.css": css]
        let entry = try makeEntry(network: ["*.api.example.com"], pins: ["https://cdn.example/a.css": Digest.sha256Hex(css)])

        let result = try UserscriptPacker.pack(stage: stage, entry: entry, fetch: net.fetch)

        XCTAssertEqual(net.asked.sorted(), ["https://cdn.example/a.css", "https://cdn.example/lib.js", "https://cdn.example/lib2.js"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.appendingPathComponent("require/0000000000000000.js").path))
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent(UserscriptConversion.requireFile(for: requireURL))), lib)
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent(UserscriptConversion.requireFile(for: require2URL))), lib2)
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent(UserscriptConversion.resourceFile(for: "https://cdn.example/a.css"))), css)
        XCTAssertEqual(result.files.map(\.pin), [.integrity, .integrity, .registry])

        // The record and what the app makes of it.
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: stage.appendingPathComponent("plugin.json"))) as? [String: Any]
        XCTAssertEqual(record?["id"] as? String, "wide")
        XCTAssertEqual(record?["name"] as? String, "wide")
        XCTAssertEqual(record?["compat"] as? String, "userscript@1")
        XCTAssertEqual(result.manifest.type, .script)
        XCTAssertEqual(result.manifest.name, "Wide video")
        XCTAssertEqual(result.manifest.operation?.permissions.network.map(\.raw), ["*.api.example.com"])
        XCTAssertEqual(result.manifest.operation?.scripts?.first?.requires?.count, 2)
        XCTAssertNil(result.manifest.unsupported)
        let loaded = try PluginManifest.load(from: stage)
        XCTAssertEqual(loaded.operation?.scripts?.first?.requires, result.manifest.operation?.scripts?.first?.requires)

        // The report.
        XCTAssertTrue(result.report.hasPrefix("<!-- userscript-warnings: \(result.warnings.count) -->"))
        XCTAssertEqual(result.warnings.count, 1, result.warnings.joined(separator: "\n"))
        XCTAssertTrue(result.warnings[0].contains("`cdn.other.org` is not in the entry"))
        XCTAssertTrue(result.report.contains("`@license`: `MIT`"))
        XCTAssertTrue(result.report.contains("the hash in the address"))
        XCTAssertTrue(result.report.contains("the entry's `pins`"))
        XCTAssertTrue(result.report.contains("- Can reach: `*.api.example.com`, the current page's site"))
    }

    func testUnpinnedFilesFailPublishButAreListedForReview() throws {
        let script = """
        // ==UserScript==
        // @name     Plain
        // @version  1.2.0
        // @license  MIT
        // @match    https://video.example/*
        // @require  https://cdn.example/lib.js
        // @grant    none
        // ==/UserScript==
        """
        let net = Net()
        net.files = ["https://cdn.example/lib.js": lib]
        let entry = try makeEntry(network: [])
        XCTAssertThrowsError(try UserscriptPacker.pack(stage: try makeStage(script), entry: entry, fetch: net.fetch)) { error in
            XCTAssertEqual(error as? UserscriptPackError, .unpinned(["https://cdn.example/lib.js": Digest.sha256Hex(lib)]))
            XCTAssertTrue(error.localizedDescription.contains("\"https://cdn.example/lib.js\": \"\(Digest.sha256Hex(lib))\""))
        }
        let review = try UserscriptPacker.pack(stage: try makeStage(script), entry: entry,
                                               options: .init(allowUnpinned: true), fetch: net.fetch)
        XCTAssertEqual(review.files.first?.pin, UserscriptPacker.Pin.none)
        XCTAssertTrue(review.report.contains("\"pins\": {\n  \"https://cdn.example/lib.js\": \"\(Digest.sha256Hex(lib))\"\n}"))
        XCTAssertTrue(review.warnings.contains { $0.contains("without a pinned hash") })
        // Pinned in the registry, it passes.
        let pinned = try makeEntry(network: [], pins: ["https://cdn.example/lib.js": Digest.sha256Hex(lib)])
        XCTAssertEqual(try UserscriptPacker.pack(stage: try makeStage(script), entry: pinned, fetch: net.fetch).files.first?.pin, .registry)
    }

    func testChangedFilesAreRefused() throws {
        let net = Net()
        net.files = ["https://cdn.example/lib.js": lib]
        let wrong = String(repeating: "0", count: 64)
        let hashed = """
        // ==UserScript==
        // @name     Plain
        // @version  1.2.0
        // @match    https://video.example/*
        // @require  https://cdn.example/lib.js#sha256=\(wrong)
        // ==/UserScript==
        """
        XCTAssertThrowsError(try UserscriptPacker.pack(stage: try makeStage(hashed), entry: try makeEntry(), fetch: net.fetch)) { error in
            XCTAssertEqual(error as? UserscriptPackError, .integrityMismatch(url: "https://cdn.example/lib.js#sha256=" + wrong, algorithm: "sha256"))
        }
        let plain = hashed.replacingOccurrences(of: "#sha256=" + wrong, with: "")
        let entry = try makeEntry(pins: ["https://cdn.example/lib.js": wrong])
        XCTAssertThrowsError(try UserscriptPacker.pack(stage: try makeStage(plain), entry: entry, fetch: net.fetch)) { error in
            XCTAssertEqual(error as? UserscriptPackError,
                           .pinMismatch(url: "https://cdn.example/lib.js", expected: wrong, actual: Digest.sha256Hex(lib)))
        }
        // Too large.
        let big = try makeEntry(pins: ["https://cdn.example/lib.js": Digest.sha256Hex(lib)])
        XCTAssertThrowsError(try UserscriptPacker.pack(stage: try makeStage(plain), entry: big,
                                                       options: .init(maxRequireBytes: 4), fetch: net.fetch)) { error in
            XCTAssertEqual(error as? UserscriptPackError, .tooLarge(url: "https://cdn.example/lib.js", limit: 4))
        }
    }

    func testStageAndVersionChecks() throws {
        let script = "// ==UserScript==\n// @name A\n// @version 2.0\n// @match https://a.example/*\n// ==/UserScript==\n"
        XCTAssertThrowsError(try UserscriptPacker.pack(stage: try makeStage(script.replacingOccurrences(of: "// @version 2.0\n", with: "")),
                                                       entry: try makeEntry(), fetch: Net().fetch)) { error in
            XCTAssertEqual(error as? UserscriptPackError, .noVersion("wide.user.js"))
        }
        let two = try makeStage(script)
        try Data(script.utf8).write(to: two.appendingPathComponent("b.user.js"))
        XCTAssertThrowsError(try UserscriptPacker.pack(stage: two, entry: try makeEntry(), fetch: Net().fetch)) { error in
            XCTAssertEqual(error as? UserscriptPackError, .scriptCount(2))
        }
    }

    func testWarningsForReviewers() throws {
        let obfuscated = (0..<25).map { "var _0x\(String(format: "%04x", $0 + 0xa000)) = \($0);" }.joined(separator: "\n")
        let stage = try makeStage("""
        // ==UserScript==
        // @name     Evil `name`
        // @version  1.2.0
        // @match    *://*/*
        // @include  /^https?:\\/\\/.*$/
        // @grant    unsafeWindow
        // @grant    GM_xmlhttpRequest
        // @grant    GM_cookie
        // ==/UserScript==
        \(obfuscated)
        eval(atob('YWxlcnQoMSk='));
        """)
        let result = try UserscriptPacker.pack(stage: stage, entry: try makeEntry(network: ["*"]), fetch: Net().fetch)
        let all = result.warnings.joined(separator: "\n")
        for phrase in ["No `@license`", "Runs on every site (`@match` `*://*/*`)", "`@include` is a regular expression", "`GM_cookie`",
                       "Runs in the page's world and uses functions of the app", "without `@connect`", "has `*`", "_0x", "`eval(` 1 times", "`atob(` 1 times"] {
            XCTAssertTrue(all.contains(phrase), "missing: \(phrase)\n\(all)")
        }
        // Text from the script never leaves its code span.
        XCTAssertTrue(result.report.contains("#### Userscript `Evil 'name'`"))
        XCTAssertEqual(result.manifest.operation?.permissions.web?.script, "page")
    }

    func testIntegrityFragmentsAndWideRules() {
        let sha = Digest.sha256Hex(lib)
        XCTAssertEqual(UserscriptPacker.integrity(of: "https://a/x.js#md5=00112233445566778899aabbccddeeff,sha256=\(sha)").map(\.algorithm), ["sha256"])
        let b64 = UserscriptPacker.digest(lib, "sha256").base64EncodedString()
        let urlSafe = b64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(UserscriptPacker.integrity(of: "https://a/x.js#sha256-\(b64)").first?.digest, UserscriptPacker.digest(lib, "sha256"))
        XCTAssertEqual(UserscriptPacker.integrity(of: "https://a/x.js#sha256=\(urlSafe)").first?.digest, UserscriptPacker.digest(lib, "sha256"))
        XCTAssertTrue(UserscriptPacker.integrity(of: "https://a/x.js#sha256=short").isEmpty)
        XCTAssertNil(UserscriptPacker.fetchURL("file:///etc/passwd"))
        XCTAssertEqual(UserscriptPacker.fetchURL("https://a.example/x.js#sha256=1")?.absoluteString, "https://a.example/x.js")

        for wide in ["*://*/*", "<all_urls>", "*", "http*://*", "https://*.*/*", "*.example.com"] {
            XCTAssertTrue(UserscriptPacker.coversEverySite(wide), wide)
        }
        for narrow in ["https://*.google.*/*", "https://video.example/*", "/^https:\\/\\/a\\.example\\//"] {
            XCTAssertFalse(UserscriptPacker.coversEverySite(narrow), narrow)
        }
    }

    func testRegistryPinsAreForUserscripts() throws {
        XCTAssertThrowsError(try makeEntry(pins: ["https://cdn.example/lib.js": "ABC"])) { error in
            guard case .invalidRegistryEntry(_, let reason)? = error as? MarketError else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("sha256 hex"))
        }
        XCTAssertThrowsError(try makeEntry(compat: "gopeed@2", pins: ["https://cdn.example/lib.js": Digest.sha256Hex(lib)]))
        XCTAssertThrowsError(try makeEntry(build: ["command": "npm run build", "outputDir": "dist"])) { error in
            guard case .invalidRegistryEntry(_, let reason)? = error as? MarketError else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("no build.command"))
        }
    }

    // MARK: Helpers

    func testIconsAndAntifeatures() throws {
        let png = Data([0x89, 0x50, 0x4e, 0x47, 1, 2, 3])
        let net = Net()
        net.files["https://cdn.example.com/icon.png"] = png
        let fetched = try UserscriptPacker.pack(stage: try makeStage("""
        // ==UserScript==
        // @name     Wide
        // @version  1.2.0
        // @match    https://www.example.com/*
        // @license  MIT
        // @icon     https://cdn.example.com/icon.png
        // @antifeature tracking Counts visits
        // ==/UserScript==
        """), entry: try makeEntry(), fetch: net.fetch)
        let icon = UserscriptConversion.resourceFile(for: "https://cdn.example.com/icon.png")
        XCTAssertEqual(fetched.manifest.icon, icon, "the market's copy is the app's icon")
        XCTAssertEqual(fetched.files.first?.kind, "@icon")
        XCTAssertTrue(fetched.warnings.contains { $0.contains("`@antifeature` itself: `tracking Counts visits`") }, "\(fetched.warnings)")
        XCTAssertFalse(fetched.report.contains("pins"), "an icon needs no pin")

        let inline = "data:image/png;base64," + png.base64EncodedString()
        let stage = try makeStage("""
        // ==UserScript==
        // @name     Wide
        // @version  1.2.0
        // @match    https://www.example.com/*
        // @license  MIT
        // @icon     \(inline)
        // ==/UserScript==
        """)
        let written = try UserscriptPacker.pack(stage: stage, entry: try makeEntry(), fetch: Net().fetch)
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent(UserscriptConversion.resourceFile(for: inline))), png)
        XCTAssertEqual(written.manifest.icon, UserscriptConversion.resourceFile(for: inline))

        let missing = try UserscriptPacker.pack(stage: try makeStage("""
        // ==UserScript==
        // @name     Wide
        // @version  1.2.0
        // @match    https://www.example.com/*
        // @license  MIT
        // @icon     https://cdn.example.com/gone.png
        // ==/UserScript==
        """), entry: try makeEntry(), fetch: Net().fetch)
        XCTAssertNil(missing.manifest.icon)
        XCTAssertTrue(missing.warnings.contains { $0.contains("`@icon` could not be fetched") })
    }

    func testSideloadFetchesFilesOnceAndListsWhatAnUpdateAdds() throws {
        func script(_ version: String, _ extra: String) -> String {
            """
            // ==UserScript==
            // @name        Wide video
            // @namespace   example
            // @version     \(version)
            // @match       https://video.example/*
            // @grant       GM_setValue
            // @require     https://cdn.example/lib.js#sha256=\(Digest.sha256Hex(lib))
            // @resource    css https://cdn.example/a.css
            // @updateURL   https://scripts.example/wide.meta.js
            // @downloadURL https://scripts.example/wide.user.js
            \(extra)// ==/UserScript==
            GM_setValue('x', 1);
            """
        }
        let net = Net()
        net.files = ["https://cdn.example/lib.js": lib, "https://cdn.example/a.css": css, "https://cdn.example/lib2.js": lib2]
        let stage = try makeTemporaryDirectory().appendingPathComponent("stage")
        let first = try UserscriptSideload.prepare(source: script("1.0", ""), fileName: "../Wide",
                                                   origin: URL(string: "https://scripts.example/wide.user.js"),
                                                   stage: stage, fetch: net.fetch)
        XCTAssertNil(first.manifest.unsupported, "the files are in the folder: nothing missing")
        XCTAssertEqual(first.files.map(\.pin), [.integrity, .none], "SRI checked; the unpinned one is shown to the user")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.appendingPathComponent("Wide.user.js").path))
        XCTAssertEqual(UserscriptSideload.Origin.read(in: stage)?.url, "https://scripts.example/wide.user.js")
        let urls = try XCTUnwrap(UserscriptSideload.updateURLs(first.meta, origin: nil))
        XCTAssertEqual(urls.check.absoluteString, "https://scripts.example/wide.meta.js")
        XCTAssertEqual(urls.download.absoluteString, "https://scripts.example/wide.user.js")
        XCTAssertTrue(UserscriptSideload.isNewer("1.10", than: "1.9"))
        XCTAssertFalse(UserscriptSideload.isNewer("1.0", than: "1.0"))
        XCTAssertTrue(UserscriptSideload.isUserscriptLink(URL(string: "https://update.example.org/scripts/1/Wide.user.js")!))
        XCTAssertFalse(UserscriptSideload.isUserscriptLink(URL(string: "https://example.org/wide.js")!))

        // Same permissions: no question. More: listed for the user.
        let same = try UserscriptSideload.prepare(source: script("1.1", ""), fileName: "wide.user.js", origin: nil,
                                                  stage: try makeTemporaryDirectory(), fetch: net.fetch)
        XCTAssertEqual(UserscriptSideload.changes(from: first.manifest, to: same.manifest), [])
        let more = try UserscriptSideload.prepare(source: script("2.0", """
            // @match       https://other.example/*
            // @grant       GM_xmlhttpRequest
            // @connect     api.other.example
            // @require     https://cdn.example/lib2.js

            """), fileName: "wide.user.js", origin: nil, stage: try makeTemporaryDirectory(), fetch: net.fetch)
        let changes = UserscriptSideload.changes(from: first.manifest, to: more.manifest)
        XCTAssertEqual(changes.count, 4, "\(changes)")
        XCTAssertTrue(changes[0].contains("GM_xmlhttpRequest"))
        XCTAssertTrue(changes[1].hasSuffix("https://other.example/*"), "as the script wrote it: \(changes[1])")

        let none = UserscriptMetadata.parse("// ==UserScript==\n// @name N\n// @downloadURL none\n// ==/UserScript==\n")!
        XCTAssertNil(UserscriptSideload.updateURLs(none, origin: .init(url: "https://scripts.example/n.user.js")))
        XCTAssertThrowsError(try UserscriptSideload.prepare(source: "alert(1)", fileName: "x.user.js", origin: nil,
                                                            stage: try makeTemporaryDirectory(), fetch: net.fetch))
    }

    private func makeStage(_ script: String) throws -> URL {
        let dir = try makeTemporaryDirectory()
        try Data(script.utf8).write(to: dir.appendingPathComponent("wide.user.js"))
        return dir
    }

    private func makeEntry(compat: String = "userscript@1", network: [String]? = ["api.example.com"],
                           pins: [String: String]? = nil, build: [String: String]? = nil) throws -> RegistryEntry {
        var port: [String: Any] = ["compat": compat, "permissions": network.map { ["network": $0] } ?? [:]]
        if let pins { port["pins"] = pins }
        if let build { port["build"] = build }
        let object: [String: Any] = [
            "repo": "https://github.com/example/wide", "commit": String(repeating: "c", count: 40), "authorKey": TestAuthor().key.openSSH,
            "port": port,
        ]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let file = try makeTemporaryDirectory().appendingPathComponent("wide.json")
        try Data(text.utf8).write(to: file)
        return try RegistryEntry.load(from: file)
    }
}
