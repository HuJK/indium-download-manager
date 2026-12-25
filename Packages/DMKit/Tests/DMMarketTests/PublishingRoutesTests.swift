import DMCore
@testable import DMMarket
import XCTest

/// The two ways a plugin gets into a store (plan section 15, the two ways to publish).
final class PublishingRoutesTests: XCTestCase {
    private var root: URL!
    private let author = TestAuthor()
    private let both = ListPolicy(accepts: [.build, .prebuilt])

    override func setUpWithError() throws { root = try makeTemporaryDirectory() }

    private func bundle(_ content: String, version: String = "1.0.0", network: [String] = ["example.com"], env: String = "js", daemon: Bool = false) throws -> Data {
        var manifest: [String: Any] = ["id": "demo", "name": "Demo", "version": version, "type": "task",
                                       "operation": ["env": env, "entry": "a.js", "permissions": ["network": network]] as [String: Any]]
        if daemon {
            manifest["type"] = "daemon"
            manifest["runtime"] = ["env": env, "entry": "a.js", "parameters": ["firewall"], "permissions": ["network": network]] as [String: Any]
            manifest["operation"] = nil
        }
        return try TarArchive.write([.file("a.js", Data(content.utf8)), .file("plugin.json", try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys))])
    }

    private func entry(_ data: Data, by signer: TestAuthor? = nil, key: TestAuthor? = nil, commit: ReleaseCommit? = nil,
                       _ change: (inout RegistryEntry) -> Void = { _ in }) throws -> (RegistryEntry, ReleaseCommit) {
        let commit = try commit ?? (signer ?? author).commit(for: data)
        var entry = RegistryEntry(id: "demo", repo: "https://github.com/example/demo", commit: commit.id, authorKey: (key ?? signer ?? author).key.openSSH)
        change(&entry)
        return (entry, commit)
    }

    private func prebuilt(_ entry: inout RegistryEntry) { entry.prebuilt = "https://github.com/example/demo/releases/download/v1/demo.tar" }

    /// One plugin through build-index and back, as the app reads it.
    private func publish(_ data: Data, _ pair: (RegistryEntry, ReleaseCommit), after previous: MarketEntry? = nil, policy: ListPolicy = ListPolicy()) throws -> MarketEntry {
        for folder in ["registry/plugins", "bundles"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try pair.0.encoded().write(to: root.appendingPathComponent("registry/plugins/demo.json"))
        try data.write(to: root.appendingPathComponent("bundles/demo.tar"))
        try pair.1.raw.write(to: root.appendingPathComponent("bundles/demo.commit"))
        let info = MarketInfo(id: "m", name: "M")
        let index = try IndexBuilder.build(
            registry: root.appendingPathComponent("registry"), bundles: root.appendingPathComponent("bundles"), output: root.appendingPathComponent("site"),
            options: .init(market: info, serial: 2, bundleURLs: ["https://m.test"], previous: previous.map {
                MarketIndex(market: info, serial: 1, generatedAt: Date(), expiresAt: Date(), plugins: [$0])
            }, policy: policy))
        return try XCTUnwrap(MarketIndex.decode(try index.encoded()).entry(id: "demo"))
    }

    private func assertRefused(_ text: String, line: UInt = #line, _ work: () throws -> MarketEntry) {
        XCTAssertThrowsError(try work(), line: line) { error in
            guard case .invalidRegistryEntry(_, let reason)? = error as? MarketError else { return XCTFail("\(error)", line: line) }
            XCTAssertTrue(reason.contains(text), reason, line: line)
        }
    }

    func testEveryPluginIsSignedByItsAuthor() throws {
        let data = try bundle("one"), other = TestAuthor()
        let listed = try publish(data, try entry(data))
        XCTAssertEqual(listed.release.origin, .build)
        XCTAssertTrue(listed.release.matchesSource)
        XCTAssertEqual(try listed.verifiedAuthorKey(), author.key)
        assertRefused("The author signed the bundle") { try publish(try bundle("two"), try entry(data)) } // CI built something else
        assertRefused("is signed by") { try publish(data, try entry(data, by: other, key: author)) }
        assertRefused("Bundle-Digest") { try publish(data, try entry(data, commit: try author.commit("Release"))) }

        // The app checks again: another file under the author's name does not pass.
        var swapped = listed
        swapped.bundle?.sha256 = String(repeating: "0", count: 64)
        XCTAssertThrowsError(try swapped.verifiedAuthorKey())
        swapped = listed
        swapped.release.commit = nil
        XCTAssertThrowsError(try swapped.verifiedAuthorKey())
        XCTAssertThrowsError(try MarketIndex(market: MarketInfo(id: "m", name: "M"), serial: 1, generatedAt: Date(), expiresAt: Date(), plugins: [swapped]).validate())
    }

    /// The names in every language are in the signed list: people see and find them before installing.
    func testTheListHasThePluginsLanguages() throws {
        func bundle(_ texts: [String: String], _ more: [String: Any] = [:]) throws -> Data {
            let manifest = ["id": "demo", "name": "\u{793A}\u{7BC4}", "summary": "\u{4E00}\u{884C}", "version": "1.0.0", "language": "zh-Hant", "type": "task",
                            "operation": ["env": "js", "entry": "a.js", "permissions": [:]] as [String: Any]].merging(more) { _, new in new }
            return try TarArchive.write([.file("a.js", Data()), .file("plugin.json", try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys))]
                + texts.sorted { $0.key < $1.key }.map { .file("locales/\($0.key)", Data($0.value.utf8)) })
        }
        let data = try bundle(["en.json": #"{ "name": "Demo", "summary": "One line", "description": "Long", "settings": {} }"#, "ja.json": #"{ "name": "\#u{30C7}\#u{30E2}" }"#],
                              ["defaultLanguage": "en"])
        let listed = try publish(data, try entry(data))
        XCTAssertEqual([listed.name, listed.language, listed.defaultLanguage], ["\u{793A}\u{7BC4}", "zh-Hant", "en"])
        XCTAssertEqual(listed.locales, ["en": .init(name: "Demo", summary: "One line", description: "Long"), "ja": .init(name: "\u{30C7}\u{30E2}")])
        let japanese = listed.localized(for: ["ja-JP"]), french = listed.localized(for: ["fr"]), chinese = listed.localized(for: ["zh-Hant-TW"])
        XCTAssertEqual([japanese.name, japanese.summary, french.name, french.description, chinese.name, chinese.summary], ["\u{30C7}\u{30E2}", "\u{4E00}\u{884C}", "Demo", "Long", "\u{793A}\u{7BC4}", "\u{4E00}\u{884C}"])
        for one in [chinese, japanese, french] { XCTAssertTrue(Set(one.allNames).isSuperset(of: ["\u{793A}\u{7BC4}", "Demo", "\u{30C7}\u{30E2}"])) }
        XCTAssertEqual(try japanese.verifiedAuthorKey(), author.key, "still the same plugin")

        let bad = try bundle(["en.json": "["]), unknown = try bundle([:], ["defaultLanguage": "ko"])
        assertRefused("locales/en.json") { try publish(bad, try entry(bad)) }
        assertRefused("defaultLanguage") { try publish(unknown, try entry(unknown)) }
        XCTAssertNil(try publish(try self.bundle("one"), try entry(try self.bundle("one"))).locales)
    }

    /// The list has the plugin's picture too: a file next to it, which its signature covers by the file's name.
    func testTheListHasThePluginsIcon() async throws {
        let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3]), drawing = Data("<svg/>".utf8)
        func bundle(_ manifest: [String: Any], _ files: [TarArchive.Entry]) throws -> Data {
            let manifest = ["id": "demo", "name": "Demo", "version": "1.0.0", "type": "task", "operation": ["env": "js", "entry": "a.js", "permissions": [:]] as [String: Any]]
                .merging(manifest) { _, new in new }
            return try TarArchive.write([.file("a.js", Data()), .file("plugin.json", try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys))] + files)
        }
        let data = try bundle(["icon": "img/a.png"], [.file("img/a.png", picture)])
        let listed = try publish(data, try entry(data)), name = try XCTUnwrap(listed.icon)
        XCTAssertEqual(name, "icons/\(Digest.sha256Hex(picture)).png")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("site/\(name)")), picture)

        let client = MarketClient(transport: StubTransport(), stateStore: MemoryKeyValueStore()), list = URL(string: "https://m.test/lists/store.json")!
        defer { StubTransport.reset() }
        StubTransport.serve("https://m.test/lists/\(name)", body: picture)
        let fetched = try await client.icon(listed, list: list)
        XCTAssertEqual(fetched, picture)
        StubTransport.serve("https://m.test/lists/\(name)", body: drawing)
        let error = await asyncError { try await client.icon(listed, list: list) }
        XCTAssertEqual(error as? MarketError, .hashMismatch(expected: name, actual: Digest.sha256Hex(drawing)))

        // None, one that is not there, one the app can't show, and one from elsewhere.
        for (manifest, files) in [([:], []), (["icon": "a.png"], []), (["icon": "a.svg"], [.file("a.svg", drawing)]), (["icon": "../a.png"], [])] as [([String: Any], [TarArchive.Entry])] {
            let data = try bundle(manifest, files)
            XCTAssertNil(try publish(data, try entry(data)).icon)
        }
        for bad in ["https://else.test/a.png", "icons/../a.png", "icons/\(Digest.sha256Hex(picture)).svg"] {
            var other = listed
            other.icon = bad
            let nothing = try await client.icon(other, list: list)
            XCTAssertNil(nothing, bad)
        }
    }

    func testPrebuiltAndClosedSourceAreForListsThatTakeThem() throws {
        let data = try bundle("one"), open = try entry(data, prebuilt), closed = try entry(data) { prebuilt(&$0); $0.closedSource = true }
        assertRefused("only takes plugins it can build from source") { try publish(data, open) }
        let listed = try publish(data, open, policy: both)
        XCTAssertEqual(listed.release.origin, .prebuilt)
        XCTAssertFalse(listed.release.matchesSource)
        XCTAssertTrue(try publish(data, closed, policy: both).release.closedSource)
        assertRefused("closed source") { try publish(data, closed, policy: ListPolicy(accepts: [.prebuilt], prebuiltNeedsSource: true)) }
    }

    func testSomeoneElseCanRebuildAPrebuiltPlugin() throws {
        let data = try bundle("one")
        func verified(_ sha256: String) throws -> (RegistryEntry, ReleaseCommit) {
            try entry(data) { prebuilt(&$0); $0.verified = .init(sha256: sha256, by: "someone") }
        }
        let listed = try publish(data, try verified(Digest.sha256Hex(data)), policy: both)
        XCTAssertEqual(listed.release.verified?.by, "someone")
        XCTAssertTrue(listed.release.matchesSource)
        assertRefused("about another file") { try publish(data, try verified(String(repeating: "0", count: 64)), policy: both) }
    }

    func testAPublishedVersionNeverChanges() throws {
        let data = try bundle("one"), pair = try entry(data), first = try publish(data, pair)
        XCTAssertTrue(IndexBuilder.canReuse(first, for: pair.0), "the weekly signing takes the published file")
        XCTAssertEqual(try publish(data, pair, after: first), first)

        let changed = try bundle("changed")
        XCTAssertFalse(IndexBuilder.canReuse(first, for: try entry(changed).0))
        assertRefused("a version never changes") { try publish(changed, try entry(changed), after: first) }
        let old = try bundle("old", version: "0.9"), next = try bundle("next", version: "1.1.0")
        assertRefused("older than the published") { try publish(old, try entry(old), after: first) }
        XCTAssertEqual(try publish(next, try entry(next), after: first).version, "1.1.0")
        assertRefused("another author key") { try publish(next, try entry(next, by: TestAuthor()), after: first) }
    }

    func testWhichUpdatesNeedNobody() throws {
        let data = try bundle("one"), old = try entry(data, prebuilt), published = try publish(data, old, policy: both)
        func reasons(_ next: Data, _ change: (inout RegistryEntry) -> Void = { _ in }) throws -> [String] {
            let pair = try entry(next) { prebuilt(&$0); change(&$0) }
            return UpdateCheck.reasons(old: old.0, new: pair.0, published: published, candidate: try publish(next, pair, policy: both))
        }
        XCTAssertEqual(try reasons(try bundle("two", version: "1.1.0")), [])
        XCTAssertEqual(try reasons(try bundle("two", version: "1.1.0", network: [])), [], "less is fine")
        XCTAssertEqual(try reasons(try bundle("two", version: "1.1.0", network: ["example.com", "evil.test"])), ["it asks for more: network: evil.test"])
        XCTAssertEqual(try reasons(try bundle("two", version: "1.1.0", env: "linux")), ["new environments: linux"])
        XCTAssertEqual(try reasons(try bundle("two")), ["the version is not newer"])
        XCTAssertEqual(try reasons(try bundle("two", version: "1.1.0")) { $0.closedSource = true }, ["more than the commit and the file's address changed"])
        XCTAssertEqual(try reasons(try bundle("two", version: "1.1.0")) { $0.repo = "https://github.com/other/demo" }, ["more than the commit and the file's address changed"])

        let next = try bundle("two", version: "1.1.0"), built = try entry(data), after = try entry(next, prebuilt)
        XCTAssertEqual(UpdateCheck.reasons(old: built.0, new: after.0, published: try publish(data, built), candidate: try publish(next, after, policy: both)),
                       ["it was built from source and is prebuilt now"])
        XCTAssertEqual(UpdateCheck.reasons(old: old.0, new: after.0, published: nil, candidate: try publish(next, after, policy: both)),
                       ["the plugin is not published yet"])
    }

    /// Whether a daemon keeps to each task's firewall can only be read in its code.
    func testADaemonsUpdateIsAlwaysLookedAt() throws {
        let data = try bundle("one", daemon: true), old = try entry(data, prebuilt), published = try publish(data, old, policy: both)
        XCTAssertEqual(published.type, "daemon")
        let next = try bundle("two", version: "1.1.0", daemon: true), new = try entry(next, prebuilt)
        XCTAssertEqual(UpdateCheck.reasons(old: old.0, new: new.0, published: published, candidate: try publish(next, new, policy: both)).count, 1)
        XCTAssertNil(try publish(try bundle("task"), try entry(try bundle("task"), prebuilt), policy: both).type)
    }

    func testAnIndexThatDoesNotSayCountsAsTheWeakerClaim() throws {
        func release(_ json: String) throws -> MarketEntry.Release { try JSONDecoder().decode(MarketEntry.Release.self, from: Data(json.utf8)) }
        XCTAssertEqual(try release("{}").origin, .prebuilt)
        XCTAssertEqual(try release(#"{"origin":"magic"}"#).origin, .prebuilt)
        XCTAssertEqual(try release(#"{"origin":"build"}"#).origin, .build)
    }

    func testListPolicies() throws {
        let file = root.appendingPathComponent("market.json")
        func policy(_ list: String) throws -> ListPolicy {
            try Data(#"{"lists":[{"name":"store"\#(list)}]}"#.utf8).write(to: file)
            return try ListPolicy.load(from: file, list: "store")
        }
        XCTAssertEqual(try policy(""), ListPolicy(accepts: [.build], prebuiltNeedsSource: false, maxBundleSize: 64 << 20))
        XCTAssertEqual(try policy(#","accepts":["build","prebuilt"],"prebuiltNeedsSource":true,"autoApprove":true,"maxBundleMiB":200"#),
                       ListPolicy(accepts: [.build, .prebuilt], prebuiltNeedsSource: true, autoApprove: true, maxBundleSize: 200 << 20))
        for bad in [#","accepts":[]"#, #","accepts":["binary"]"#, #","maxBundleMiB":300"#] { XCTAssertThrowsError(try policy(bad), bad) }
        XCTAssertThrowsError(try ListPolicy.load(from: file, list: "full"))
    }

    func testRecipes() throws {
        let image = "docker.io/library/node@sha256:" + String(repeating: "a", count: 64)
        func recipe(_ json: String) throws -> BuildRecipe? {
            try Data(json.utf8).write(to: root.appendingPathComponent(BuildRecipe.fileName))
            return try BuildRecipe.load(from: root)
        }
        XCTAssertNil(try BuildRecipe.load(from: root.appendingPathComponent("bundles")))
        XCTAssertEqual(try recipe(#"{"image":"\#(image)","command":"npm run build","outputDir":"dist"}"#)?.effectiveClean, ["dist"])
        XCTAssertEqual(try recipe(#"{"include":["plugin.json"]}"#)?.effectiveClean, [], "nothing is built")
        for bad in [#"{"command":"make","outputDir":"dist"}"#, #"{"image":"node:22","command":"make","outputDir":"dist"}"#,
                    #"{"image":"\#(image)","command":"make"}"#, #"{"outputDir":"../x"}"#, #"{"include":["/etc/passwd"]}"#,
                    #"{"image":"--privileged@sha256:\#(String(repeating: "a", count: 64))","command":"make","outputDir":"dist"}"#,
                    #"{"comand":"make"}"#, #"{"platform":"windows"}"#] {
            XCTAssertThrowsError(try recipe(bad), bad)
        }
    }

    /// A build may leave links to files of the machine it ran on.
    func testStagingDoesNotFollowLinks() throws {
        let fm = FileManager.default
        let plugin = root.appendingPathComponent("plugin"), outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: plugin.appendingPathComponent("dist"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("file"))
        try Data("a".utf8).write(to: plugin.appendingPathComponent("dist/a.js"))
        try Data("{}".utf8).write(to: plugin.appendingPathComponent(BuildRecipe.fileName))
        try SourceStage.collect(BuildRecipe(), from: plugin, to: root.appendingPathComponent("s1"))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("s1").path), ["dist"], "the recipe stays out")

        try fm.createSymbolicLink(at: plugin.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertThrowsError(try SourceStage.collect(BuildRecipe(outputDir: "link"), from: plugin, to: root.appendingPathComponent("s2")))
        XCTAssertThrowsError(try SourceStage.collect(BuildRecipe(include: ["link/file"]), from: plugin, to: root.appendingPathComponent("s3")))
        XCTAssertThrowsError(try SourceStage.clean(BuildRecipe(command: "x", clean: ["link/file"]), in: plugin))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("file").path))
        // A whole folder with a link in it: copied as a link, which packing refuses.
        try SourceStage.collect(BuildRecipe(), from: plugin, to: root.appendingPathComponent("s4"))
        XCTAssertThrowsError(try TarArchive.pack(directory: root.appendingPathComponent("s4")))
        XCTAssertThrowsError(try SourceStage.collect(BuildRecipe(include: ["missing"]), from: plugin, to: root.appendingPathComponent("s5")))
    }
}
