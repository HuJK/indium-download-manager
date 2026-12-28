import DMCore
@testable import DMMarket
import XCTest

final class EndToEndTests: XCTestCase {
    override func tearDown() {
        StubTransport.reset()
        super.tearDown()
    }

    /// Client against a stubbed market: fetch + verify the index, then download + extract a bundle.
    func testClientFetchesIndexAndDownloadsBundle() async throws {
        let fixture = MarketFixture(host: "e2e.test")
        let bundle = try TarArchive.write([.file("manifest.json", Data("{}".utf8)), .directory("assets")])
        let entry = fixture.entry(bundle: bundle, urls: ["https://cdn.e2e.test/\(Digest.sha256Hex(bundle)).tar"])
        StubTransport.serve(entry.bundle!.urls[0], body: bundle)
        try fixture.publish(fixture.index(serial: 42, plugins: [entry]))

        let client = MarketClient(transport: StubTransport(), stateStore: MemoryKeyValueStore())
        let index = try await client.fetchIndex(fixture.source)
        XCTAssertEqual(index.serial, 42)
        XCTAssertEqual(index.plugins, [entry])

        let directory = try makeTemporaryDirectory()
        let extracted = try await client.downloadBundle(try XCTUnwrap(index.entry(id: "demo")), into: directory)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("assets").path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("manifest.json")), Data("{}".utf8))
    }

    private let author = TestAuthor()

    private func bundle(id: String, version: String, api: String = #""1.0.0""#, permissions: String = #"{"network":["api.example.com"]}"#) throws -> Data {
        let manifest = #"{"id":"\#(id)","name":"Demo","version":"\#(version)","author":"tester","summary":"Demo plugin","minAppVersion":"0.4","apiVersion":\#(api),"type":"task","operation":{"env":"js","entry":"a.js","permissions":\#(permissions)}}"#
        return try TarArchive.write([.file("a.js", Data("1".utf8)), .file("plugin.json", Data(manifest.utf8))])
    }

    /// What CI leaves for build-index: the bundle, the release commit and the registry file.
    private func put(_ id: String, _ data: Data?, in root: URL, extra: [String: Any] = [:]) throws {
        let commit = try author.commit(for: data ?? Data())
        for folder in ["registry/plugins", "bundles"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try data?.write(to: root.appendingPathComponent("bundles/\(id).tar"))
        try commit.raw.write(to: root.appendingPathComponent("bundles/\(id).commit"))
        let entry = ["repo": "https://github.com/example/\(id)", "commit": commit.id, "authorKey": author.key.openSSH].merging(extra) { $1 }
        try JSONSerialization.data(withJSONObject: entry).write(to: root.appendingPathComponent("registry/plugins/\(id).json"))
    }

    private func build(_ root: URL, serial: Int, previous: MarketIndex? = nil, urls: [String] = ["https://m.test/bundles"]) throws -> MarketIndex {
        try IndexBuilder.build(registry: root.appendingPathComponent("registry"), bundles: root.appendingPathComponent("bundles"),
                               output: root.appendingPathComponent("site"),
                               options: .init(market: MarketInfo(id: "tool-market", name: "Tool Market"), serial: serial, bundleURLs: urls, previous: previous))
    }

    func testNobodyIsMadeForAnAPIToCome() throws {
        let root = try makeTemporaryDirectory()
        let now = PluginAPI.version, next = PluginAPIVersion(now.major, now.minor + 1, 0)
        try put("demo", try bundle(id: "demo", version: "1.0.0", api: #"{"min":"1.0.0","max":"\#(next)"}"#), in: root)
        XCTAssertThrowsError(try build(root, serial: 1)) { XCTAssertTrue($0.localizedDescription.contains("apiVersion is 1.0.0-\(next)"), $0.localizedDescription) }
    }

    /// The store's pipeline (what build-index and sign do) feeding the client.
    func testToolPipelineProducesIndexTheClientAccepts() async throws {
        let root = try makeTemporaryDirectory()
        let packed = try bundle(id: "demo", version: "1.0.0")
        try put("demo", packed, in: root)
        try put("bad", nil, in: root, extra: ["minimumVersion": "inf", "revocationReason": "malicious script found"])
        let built = try build(root, serial: 7, urls: ["https://pages.tool.test/{id}-{version}/{sha256}.tar", "https://cdn.tool.test/m/"])
        XCTAssertEqual(built.plugins.map(\.id), ["bad", "demo"])
        XCTAssertEqual(built.installablePlugins.map(\.id), ["demo"])
        XCTAssertNil(built.entry(id: "bad")?.bundle)
        XCTAssertEqual(built.entry(id: "bad")?.revocationReason, "malicious script found")

        // Everything people see comes from the plugin's own plugin.json.
        let listed = try XCTUnwrap(built.entry(id: "demo"))
        XCTAssertEqual([listed.name, listed.version, listed.summary, listed.author, listed.minAppVersion], ["Demo", "1.0.0", "Demo plugin", "tester", "0.4"])
        XCTAssertEqual(listed.apiVersion?.description, "1.0.0")
        XCTAssertEqual(listed.envs, ["js"])
        XCTAssertEqual(try listed.reviewedPermissions().network.map(\.raw), ["api.example.com"])
        let sha = Digest.sha256Hex(packed)
        XCTAssertEqual(listed.bundle?.urls, ["https://pages.tool.test/demo-1.0.0/\(sha).tar", "https://cdn.tool.test/m/\(sha).tar"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("site/bundles/\(sha).tar")), packed)

        // Sign the exact bytes on disk, as `market-tool sign` does.
        let keys = MarketSigner.generateKeyPair()
        let indexData = try Data(contentsOf: root.appendingPathComponent("site/index.json"))
        let signature = try MarketSigner.sign(indexData: indexData, privateKey: keys.privateKey)

        // The first mirror is down, so the client must fall back to the CDN.
        let indexURL = URL(string: "https://pages.tool.test/index.json")!
        StubTransport.serve(indexURL.absoluteString, body: indexData)
        StubTransport.serve(indexURL.absoluteString + ".sig", body: Data(signature.utf8))
        StubTransport.serve("https://cdn.tool.test/m/\(sha).tar", body: packed)

        let client = MarketClient(transport: StubTransport(), stateStore: MemoryKeyValueStore())
        let source = MarketSource(id: "tool-market", name: "Tool Market", indexURL: indexURL, publicKey: keys.publicKey, builtin: true)
        let index = try await client.fetchIndex(source)
        XCTAssertEqual(index, built)
        XCTAssertTrue(index.isRevoked(id: "bad", version: "2.0.0"))
        let demo = try XCTUnwrap(index.entry(id: "demo"))
        XCTAssertEqual(try demo.verifiedAuthorKey(), author.key)
        let refused = await asyncError {
            try await client.downloadBundle(XCTUnwrap(index.entry(id: "bad")), into: root.appendingPathComponent("installed"))
        }
        XCTAssertEqual(refused as? MarketError, .revoked(id: "bad", version: "0"))
        let extracted = try await client.downloadBundle(demo, into: root.appendingPathComponent("installed"))
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("a.js")), Data("1".utf8))
        XCTAssertEqual(StubTransport.requestedURLs().filter { $0.hasSuffix(".tar") },
                       ["https://pages.tool.test/demo-1.0.0/\(sha).tar", "https://cdn.tool.test/m/\(sha).tar"])
    }

    /// A plugin that has been published stays in the index; it leaves by `minimumVersion: "inf"`.
    func testPreviousIndexKeepsEveryPluginAndTheSerialGrows() throws {
        let root = try makeTemporaryDirectory()
        for id in ["one", "two"] { try put(id, try bundle(id: id, version: "1.0.0"), in: root) }
        let first = try build(root, serial: 1)

        // Deleting a registry file is refused once the plugin has been published.
        let file = root.appendingPathComponent("registry/plugins/two.json"), kept = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try build(root, serial: 2, previous: first)) { error in
            guard case .invalidRegistryEntry(let file, let reason)? = error as? MarketError else { return XCTFail("\(error)") }
            XCTAssertEqual(file, "plugins/two.json")
            XCTAssertTrue(reason.contains("inf"))
        }
        // Delisting instead: listed without a bundle, still called what it was.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: kept) as? [String: Any])
        object["minimumVersion"] = "inf"
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        try FileManager.default.removeItem(at: root.appendingPathComponent("bundles/two.tar"))
        let second = try build(root, serial: 2, previous: first)
        XCTAssertEqual(second.plugins.map(\.id), ["one", "two"])
        XCTAssertEqual(second.entry(id: "two")?.name, "Demo")
        XCTAssertTrue(second.isRevoked(id: "two", version: "1.0.0"))
        // The fix: version 1.0.1 is listed and everything older is revoked.
        try put("two", try bundle(id: "two", version: "1.0.1"), in: root, extra: ["minimumVersion": "1.0.1"])
        let third = try build(root, serial: 3, previous: second)
        XCTAssertTrue(third.isRevoked(id: "two", version: "1.0.0"))
        XCTAssertFalse(third.isRevoked(id: "two", version: "1.0.1"))
        XCTAssertTrue(third.entry(id: "two")?.isInstallable ?? false)
        XCTAssertThrowsError(try build(root, serial: 3, previous: third), "the serial must grow")
    }

    func testRegistryFileValidation() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("demo.json")
        func load(_ change: [String: Any?]) throws -> RegistryEntry {
            var object: [String: Any] = ["repo": "https://github.com/example/demo", "commit": String(repeating: "b", count: 40), "authorKey": author.key.openSSH]
            for (key, value) in change { object[key] = value }
            try JSONSerialization.data(withJSONObject: object).write(to: file)
            return try RegistryEntry.load(from: file)
        }
        let entry = try load([:])
        XCTAssertEqual(entry.id, "demo", "the file's name")
        try entry.encoded().write(to: file)
        XCTAssertEqual(try RegistryEntry.load(from: file), entry)
        XCTAssertEqual(try load(["minimumVersion": "1.0.0", "revocationReason": "0.9 uploads cookies"]).revocationReason, "0.9 uploads cookies")
        let bad: [([String: Any?], String)] = [
            (["commit": "v1.0.0"], "40-hex"), (["repo": "http://a.test"], "https"), (["authorKey": nil], "authorKey"),
            (["authorKey": "ssh-rsa AAAA"], "authorKey"), (["revocationReason": "x"], "needs minimumVersion"), (["path": "../x"], "relative"),
            (["closedSource": true], "prebuilt"), (["prebuilt": "http://a.test/x.tar"], "https"), (["name": "Demo"], "unknown key"),
            (["port": ["compat": "other", "permissions": [:]] as [String: Any]], "port.compat"),
            (["prebuilt": "https://a.test/x.tar", "port": ["compat": "gopeed@2", "permissions": [:]] as [String: Any]], "port"),
            (["verified": ["sha256": String(repeating: "a", count: 64), "by": "x"]], "verified"),
        ]
        for (change, text) in bad {
            XCTAssertThrowsError(try load(change), text) { error in
                guard case .invalidRegistryEntry(_, let reason)? = error as? MarketError else { return XCTFail("\(error)") }
                XCTAssertTrue(reason.contains(text), reason)
            }
        }
    }

    /// The entry and the plugin have to be about the same thing.
    func testTheBundleHasToBeThatPlugin() throws {
        let root = try makeTemporaryDirectory()
        try put("demo", try bundle(id: "other", version: "1.0.0"), in: root)
        XCTAssertThrowsError(try build(root, serial: 1))
        try put("demo", try TarArchive.write([.file("readme.txt", Data())]), in: root)
        XCTAssertThrowsError(try build(root, serial: 1))
    }

    /// Someone else's Gopeed extension: its own files as they are, next to the record the store adds. The id
    /// is the store's, also when the author's name could not be one ("monkeyWie").
    func testAPortKeepsTheExtensionsOwnFilesAndTheStoresId() throws {
        let root = try makeTemporaryDirectory(), stage = root.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let theirs = Data(#"{"name":"twitter","title":"Twitter","author":"monkeyWie","version":"2.0.1","scripts":[{"event":"onResolve","match":{"urls":["*://x.com/*"]},"entry":"index.js"}]}"#.utf8)
        try theirs.write(to: stage.appendingPathComponent("manifest.json"))
        try Data("1".utf8).write(to: stage.appendingPathComponent("index.js"))
        let port = RegistryEntry.Port(compat: "gopeed@2", permissions: .object(["network": .array([.string("x.com")])]), summary: "Videos from posts")
        try GopeedPacker.pack(stage: stage, entry: RegistryEntry(id: "gopeed-twitter", repo: "https://github.com/a/b", commit: "", authorKey: nil, port: port))
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent("manifest.json")), theirs)

        // What the app reads when it is installed.
        let manifest = try PluginManifest.load(from: stage)
        XCTAssertEqual([manifest.id, manifest.name, manifest.version, manifest.author, manifest.summary], ["gopeed-twitter", "Twitter", "2.0.1", "monkeyWie", "Videos from posts"])
        XCTAssertEqual(manifest.operation?.permissions.network.map(\.raw), ["x.com"])

        let extra = ["port": ["compat": "gopeed@2", "summary": "Videos from posts", "permissions": ["network": ["x.com"]]] as [String: Any]]
        try put("gopeed-twitter", try TarArchive.pack(directory: stage), in: root, extra: extra)
        let entry = try XCTUnwrap(try build(root, serial: 1).entry(id: "gopeed-twitter"))
        XCTAssertEqual([entry.name, entry.version, entry.author, entry.summary, entry.compat], ["Twitter", "2.0.1", "monkeyWie", "Videos from posts", "gopeed@2"])
        XCTAssertEqual(try entry.reviewedPermissions().network.map(\.raw), ["x.com"])

        // Gopeed has no languages: whoever ports it says which one it is, and may add more.
        let texts = ["language": "en", "locales": ["zh-Hant": ["name": "\u{63A8}\u{7279}", "settings": ["x": ["title": "Settings"]]] as [String: Any]]] as [String: Any]
        let spoken = ["port": (extra["port"] as! [String: Any]).merging(texts) { _, new in new }]
        var chinesePort = port
        chinesePort.language = "en"
        chinesePort.locales = ["zh-Hant": PluginTexts(name: "\u{63A8}\u{7279}")]
        try GopeedPacker.pack(stage: stage, entry: RegistryEntry(id: "gopeed-twitter", repo: "https://github.com/a/b", commit: "", authorKey: nil, port: chinesePort))
        try put("gopeed-twitter", try TarArchive.pack(directory: stage), in: root, extra: spoken)
        let chinese = try XCTUnwrap(try build(root, serial: 2).entry(id: "gopeed-twitter"))
        XCTAssertEqual([chinese.language, chinese.localized(for: ["zh-Hant-TW"]).name, chinese.localized(for: ["en"]).name], ["en", "\u{63A8}\u{7279}", "Twitter"])

        // Without the record the app would not know it by the store's id.
        try put("gopeed-twitter", try TarArchive.write([.file("manifest.json", theirs)]), in: root, extra: extra)
        XCTAssertThrowsError(try build(root, serial: 1))
    }
}
