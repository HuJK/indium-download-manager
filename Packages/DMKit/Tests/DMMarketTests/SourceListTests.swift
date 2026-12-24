import DMCore
@testable import DMMarket
import Foundation
import XCTest

/// The user's update sources (user decision 2026-12-22): presets, removing, turning off, adding by address.
final class SourceListTests: XCTestCase {
    private let official = UpdateSource(id: "official", name: "Official", indexURL: URL(string: "https://o.test/store.json"), publicKey: "OK")
    private let extended = UpdateSource(id: "official-full", name: "Extended", indexURL: URL(string: "https://o.test/full.json"), publicKey: "EK")
    private let unsigned = UpdateSource(id: "local", name: "Unsigned", indexURL: nil, publicKey: nil)
    private var presets: [UpdateSource] { [official, extended, unsigned] }

    private func custom(_ id: String, key: String = "CK") -> UpdateSource {
        UpdateSource(id: id, name: id, indexURL: URL(string: "https://\(id).test/index.json"), publicKey: key)
    }

    func testEveryLineCanBeRemovedTurnedOffAndAddedBack() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("sources.json")
        var list = SourceList(presets: presets, file: file)
        XCTAssertEqual(list.sources.map(\.id), ["official", "official-full", "local"])
        list.remove("official")
        list.setEnabled("local", false)
        try list.add(custom("mine"), installed: [])
        XCTAssertThrowsError(try list.add(custom("mine"), installed: [])) { XCTAssertEqual($0 as? SourceList.Failure, .alreadyThere(name: "mine")) }

        // Read again, as after a restart.
        list = SourceList(presets: presets, file: file)
        XCTAssertEqual(list.sources.map(\.id), ["official-full", "local", "mine"])
        XCTAssertEqual(list.sources.map(\.isEnabled), [true, false, true])
        XCTAssertEqual(list.missingPresets.map(\.id), ["official"])
        try list.add(list.missingPresets[0], installed: [])
        XCTAssertEqual(list.sources.map(\.id), ["official-full", "local", "mine", "official"])

        // Nothing left is a list too, not a new installation.
        for id in list.sources.map(\.id) { list.remove(id) }
        XCTAssertEqual(SourceList(presets: presets, file: file).sources, [])
    }

    func testTheStoreBuildsListIsFixed() throws {
        var list = SourceList(presets: [official], file: nil)
        XCTAssertTrue(list.isFixed)
        list.remove("official")
        list.setEnabled("official", false)
        try list.add(custom("mine"), installed: [])
        XCTAssertEqual(list.sources, [official])
    }

    func testAnotherSourceCannotTakeOverAnID() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("sources.json")
        var list = SourceList(presets: presets, file: file)
        list.remove("official")
        list.remove("local")
        for id in ["official", "local", "builtin"] {
            XCTAssertThrowsError(try list.add(custom(id), installed: []), id) { XCTAssertEqual($0 as? SourceList.Failure, .reservedID(id)) }
        }
        // A removed source's plugins do not become someone else's, unless they are gone.
        try list.add(custom("mine"), installed: [])
        list.remove("mine")
        list = SourceList(presets: presets, file: file)
        XCTAssertThrowsError(try list.add(custom("mine", key: "other"), installed: ["mine"])) { XCTAssertEqual($0 as? SourceList.Failure, .otherKey(id: "mine")) }
        XCTAssertNoThrow(try list.add(custom("mine"), installed: ["mine"]))
        list.remove("mine")
        XCTAssertNoThrow(try list.add(custom("mine", key: "other"), installed: []))
    }

    func testTheOrderIsTheUsers() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("sources.json")
        var list = SourceList(presets: presets, file: file)
        list.setEnabled("official", false)
        list.reorder(["local", "official-full", "official"])
        list.reorder(["local", "official"]) // not all of them: ignored
        list = SourceList(presets: presets, file: file)
        XCTAssertEqual(list.sources.map(\.id), ["local", "official-full", "official"])
        XCTAssertEqual(list.source("official")?.isEnabled, false)
    }

    /// One list of every source's plugins: of the same name (or id), the earlier source's.
    func testPluginsWithTheSameNameComeFromTheEarlierSource() {
        let fixture = MarketFixture()
        func offer(_ source: String, _ id: String, _ name: String) -> PluginOffer {
            var entry = fixture.entry(id: id, bundle: Data(), urls: [])
            entry.name = name
            return PluginOffer(entry: entry, source: MarketSource(id: source, name: source, indexURL: fixture.indexURL, publicKey: ""))
        }
        let offers = [offer("a", "video", "Video"), offer("a", "zip", "Zip"),
                      offer("b", "video", "Other name"), offer("b", "clip", "\u{FF56}\u{FF49}\u{FF44}\u{FF45}\u{FF4F} "), offer("b", "books", "Books")]
        XCTAssertEqual(PluginOffer.merged(offers).map(\.id), ["b/books", "a/video", "a/zip"])
        XCTAssertEqual(PluginOffer.merged(Array(offers.reversed())).map(\.id), ["b/books", "b/clip", "b/video", "a/zip"].sorted { x, y in
            let names = ["b/books": "Books", "b/clip": "\u{FF56}\u{FF49}\u{FF44}\u{FF45}\u{FF4F} ", "b/video": "Other name", "a/zip": "Zip"]
            return names[x]!.localizedStandardCompare(names[y]!) == .orderedAscending
        })
        XCTAssertEqual(PluginOffer.merged(offers, installed: [("zip", "My zip"), ("x", "books")]).map(\.id), ["a/video"])
    }

    func testANewAppVersionMayMoveAPreset() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("sources.json")
        var list = SourceList(presets: presets, file: file)
        list.setEnabled("official", false)
        let moved = UpdateSource(id: "official", name: "New name", indexURL: URL(string: "https://new.test/store.json"), publicKey: "OK2")
        list = SourceList(presets: [moved, extended, unsigned], file: file)
        XCTAssertEqual(list.source("official")?.indexURL, moved.indexURL)
        XCTAssertEqual(list.source("official")?.publicKey, "OK2")
        XCTAssertEqual(list.source("official")?.isEnabled, false)
    }

    func testAddresses() throws {
        let key = MarketSigner.generateKeyPair().publicKey
        func lists(_ text: String) -> String? { SourceAddress(text)?.listsURL.absoluteString }
        XCTAssertEqual(lists("https://a.github.io/repo/index.json"), "https://a.github.io/repo/lists.json")
        XCTAssertEqual(lists("https://a.github.io/repo/"), "https://a.github.io/repo/lists.json")
        XCTAssertEqual(lists(" a.github.io/repo "), "https://a.github.io/repo/lists.json")
        XCTAssertEqual(lists("https://a.github.io"), "https://a.github.io/lists.json")
        XCTAssertEqual(lists("https://a.github.io/repo/index.html"), "https://a.github.io/repo/lists.json")
        XCTAssertEqual(SourceAddress("https://a.test/x.json#key=\(key)")?.publicKey, key)
        var link = URLComponents(string: "indium://source")!
        link.queryItems = [URLQueryItem(name: "url", value: "https://a.test/x.json#key=\(key)")]
        XCTAssertEqual(SourceAddress(link.url!.absoluteString)?.url.absoluteString, "https://a.test/x.json")
        XCTAssertEqual(SourceAddress(link.url!.absoluteString)?.text, "https://a.test/x.json#key=\(key)")
        for bad in ["", "hello", "ftp://a.test/x.json", "https://a.test/x.json#key=nonsense", "javascript:alert(1)"] {
            XCTAssertNil(SourceAddress(bad), bad)
        }
    }

    func testAddingByAddress() async throws {
        StubTransport.reset()
        let one = MarketFixture(marketID: "one", host: "site.test"), key = one.publicKey
        try one.publish(one.index(serial: 3))
        let list = one.indexURL.absoluteString, page = one.indexURL.deletingLastPathComponent().absoluteString
        // The key comes with the address.
        let direct = try await client().sources(at: try XCTUnwrap(SourceAddress("\(list)#key=\(key)")))
        XCTAssertEqual(direct.map(\.source.id), ["one"])
        XCTAssertEqual(direct.first?.source.publicKey, key)
        // Nothing says the key.
        let missing = await error(at: list)
        XCTAssertEqual(missing as? SourceAddressError, .keyNeeded)
        let empty = await error(at: page)
        XCTAssertEqual(empty as? MarketError, .network(url: page + "lists.json", message: "could not connect to \(page)lists.json"))
        // The site's own page says it.
        StubTransport.serve(page + "lists.json", body: Data(#"{"lists":[{"file":"\#(one.indexURL.lastPathComponent)","publicKey":"\#(key)","name":"x"}]}"#.utf8))
        for text in [page, list] {
            let found = try await client().sources(at: try XCTUnwrap(SourceAddress(text)))
            XCTAssertEqual(found.map(\.source.indexURL), [one.indexURL], text)
        }
        // A key that did not sign the list.
        let other = MarketSigner.generateKeyPair().publicKey
        let wrong = await error(at: "\(list)#key=\(other)")
        XCTAssertEqual(wrong as? MarketError, .signatureMismatch)
        StubTransport.serve(page + "lists.json", body: Data("<html>".utf8))
        let html = await error(at: page)
        XCTAssertEqual(html as? SourceAddressError, .notADirectory)
    }

    private func client() -> MarketClient { MarketClient(transport: StubTransport(), stateStore: MemoryKeyValueStore()) }

    private func error(at text: String) async -> Error? {
        do {
            _ = try await client().sources(at: XCTUnwrap(SourceAddress(text)))
            return nil
        } catch { return error }
    }
}
