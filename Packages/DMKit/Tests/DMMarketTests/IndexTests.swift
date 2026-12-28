import DMCore
@testable import DMMarket
import XCTest

final class IndexTests: XCTestCase {
    override func tearDown() {
        StubTransport.reset()
        super.tearDown()
    }

    private func client(store: KeyValueStore = MemoryKeyValueStore(), now: Date = Date()) -> MarketClient {
        MarketClient(transport: StubTransport(), stateStore: store, now: { now })
    }

    func testExpiredIndexIsRejected() async throws {

        let fixture = MarketFixture(host: "expired.test")
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        try fixture.publish(fixture.index(serial: 1, expiresAt: expiry))

        let error = await asyncError { try await self.client(now: expiry.addingTimeInterval(1)).fetchIndex(fixture.source) }
        XCTAssertEqual(error as? MarketError, .expired(expiresAt: expiry))

        let index = try await client(now: expiry.addingTimeInterval(-1)).fetchIndex(fixture.source)
        XCTAssertEqual(index.serial, 1)
    }

    func testSerialRollbackRejectedAndEqualAccepted() async throws {

        let fixture = MarketFixture(host: "serial.test")
        let store = MemoryKeyValueStore()
        let client = client(store: store)

        try fixture.publish(fixture.index(serial: 5))
        _ = try await client.fetchIndex(fixture.source)
        XCTAssertEqual(client.lastSeenSerial(marketID: fixture.marketID), 5)

        // Same serial again (e.g. a re-fetch) is fine.
        let again = try await client.fetchIndex(fixture.source)
        XCTAssertEqual(again.serial, 5)

        // An older, validly signed index is a replay/rollback.
        try fixture.publish(fixture.index(serial: 4))
        let error = await asyncError { try await client.fetchIndex(fixture.source) }
        XCTAssertEqual(error as? MarketError, .rollback(lastSeen: 5, received: 4))
        XCTAssertEqual(client.lastSeenSerial(marketID: fixture.marketID), 5)

        try fixture.publish(fixture.index(serial: 9))
        _ = try await client.fetchIndex(fixture.source)
        XCTAssertEqual(store.get("market.test-market.serial"), "9")

        client.forgetMarket(id: fixture.marketID)
        XCTAssertNil(client.lastSeenSerial(marketID: fixture.marketID))
    }

    func testBadSignatureThroughClient() async throws {

        let fixture = MarketFixture(host: "badsig.test")
        let data = try fixture.publish(fixture.index(serial: 1))
        let other = MarketFixture()
        StubTransport.serve(fixture.indexURL.absoluteString + ".sig",
                              body: Data(try MarketSigner.sign(indexData: data, privateKey: other.privateKey).utf8))
        let store = MemoryKeyValueStore()
        let error = await asyncError { try await self.client(store: store).fetchIndex(fixture.source) }
        XCTAssertEqual(error as? MarketError, .signatureMismatch)
        XCTAssertTrue(store.keys().isEmpty, "nothing is persisted for an unverified index")
    }

    func testMarketIDMustMatchSource() async throws {

        let fixture = MarketFixture(host: "mismatch.test")
        try fixture.publish(fixture.index(serial: 1))
        var source = fixture.source
        source.id = "someone-else"
        let error = await asyncError { try await self.client().fetchIndex(source) }
        XCTAssertEqual(error as? MarketError, .marketMismatch(expected: "someone-else", found: fixture.marketID))

        let preview = try await client().previewIndex(indexURL: fixture.indexURL, publicKey: fixture.publicKey)
        XCTAssertEqual(preview.market.id, fixture.marketID)
    }

    func testMissingSignatureIsANetworkError() async throws {

        let fixture = MarketFixture(host: "nosig.test")
        StubTransport.serve(fixture.indexURL.absoluteString, body: try fixture.index(serial: 1).encoded())
        StubTransport.serve(fixture.indexURL.absoluteString + ".sig", status: 404, body: Data())
        let error = await asyncError { try await self.client().fetchIndex(fixture.source) }
        XCTAssertEqual(error as? MarketError, .httpStatus(url: fixture.indexURL.absoluteString + ".sig", status: 404))
    }

    func testUnknownFieldsAreTolerated() throws {
        let json = """
        {"schema":1,"future":{"x":1},"market":{"id":"m","name":"M","extra":true},"serial":3,
         "generatedAt":"2026-12-01T00:00:00Z","expiresAt":"2026-12-31T00:00:00.500Z","revoked":[],
         "plugins":[{"id":"p","name":"P","version":"1","summary":"s","author":"a","newField":[1,2],
           "envs":["js"],"release":{"origin":"build","authorKey":"k","commit":"eA==","later":1},"permissions":{"n":1,"f":1.5,"b":false,"z":null},
           "source":{"repo":"https://github.com/a/b","commit":"\(String(repeating: "0", count: 40))"},
           "bundle":{"sha256":"\(String(repeating: "f", count: 64))","size":10,"urls":["https://x.test/a.tar"],"cdn":"y"}}]}
        """
        let index = try MarketIndex.decode(Data(json.utf8))
        XCTAssertEqual(index.plugins.first?.permissions["f"], .double(1.5))
        XCTAssertEqual(index.plugins.first?.permissions["n"], .int(1))
        XCTAssertEqual(index.fullID(of: index.plugins[0]), "m/p")
        XCTAssertEqual(MarketDate.format(index.generatedAt), "2026-12-01T00:00:00Z")
    }

    func testSchemaAndValidation() {
        assertMarketError(.unsupportedSchema(2)) {
            try MarketIndex.decode(Data(#"{"schema":2,"whatever":true}"#.utf8))
        }
        XCTAssertThrowsError(try MarketIndex.decode(Data("[]".utf8)))
        let fixture = MarketFixture()
        var entry = fixture.entry(bundle: Data("x".utf8), urls: ["https://x.test/a.tar"])
        entry.source.commit = "v1.0.0"
        XCTAssertThrowsError(try fixture.index(serial: 1, plugins: [entry]).validate())
    }

    func testMinimumVersionAndCompatibilityHelpers() throws {
        let fixture = MarketFixture()
        var fixed = fixture.entry(id: "a", bundle: Data("a".utf8), urls: ["https://x.test/a.tar"])
        fixed.version = "1.2.0"
        fixed.minimumVersion = "1.2.0"
        var pulled = fixture.entry(id: "b", bundle: Data(), urls: [])
        pulled.minimumVersion = PluginVersion.delisted
        pulled.bundle = nil
        let plain = fixture.entry(id: "c", bundle: Data("c".utf8), urls: ["https://x.test/c.tar"])
        let index = fixture.index(serial: 1, expiresAt: Date(timeIntervalSince1970: 1_900_000_000), plugins: [fixed, pulled, plain])
        XCTAssertNoThrow(try index.validate())
        XCTAssertTrue(index.isRevoked(id: "a", version: "1.1.9"))
        XCTAssertFalse(index.isRevoked(id: "a", version: "1.2.0"))
        XCTAssertFalse(index.isRevoked(id: "a", version: "1.10"))
        XCTAssertTrue(index.isRevoked(id: "b", version: "999"))
        XCTAssertFalse(index.isRevoked(id: "c", version: "0.1"))
        XCTAssertFalse(index.isRevoked(id: "unknown", version: "1"))
        XCTAssertEqual(index.minimumVersions, ["a": "1.2.0", "b": "inf"])
        XCTAssertEqual(index.revocationReasons, [:])
        XCTAssertEqual(index.installablePlugins.map(\.id), ["a", "c"])
        XCTAssertTrue(pulled.isDelisted)
        // Round trip: a delisted entry has no "bundle" key.
        let decoded = try MarketIndex.decode(try index.encoded())
        XCTAssertEqual(decoded, index)
        XCTAssertFalse(String(decoding: try index.encoded(), as: UTF8.self).contains("\"bundle\" : null"))

        // Only a delisted entry may lack a bundle, and the minimum must be "inf" or a version.
        var broken = plain
        broken.bundle = nil
        XCTAssertThrowsError(try fixture.index(serial: 1, plugins: [broken]).validate())
        broken = plain
        broken.minimumVersion = "1 2"
        XCTAssertThrowsError(try fixture.index(serial: 1, plugins: [broken]).validate())

        // The reason travels with the index and is only reported for revocations.
        var explained = pulled
        explained.revocationReason = "malicious script found"
        var stray = plain
        stray.revocationReason = "ignored without a minimum version"
        let withReason = fixture.index(serial: 2, plugins: [fixed, explained, stray])
        XCTAssertNoThrow(try withReason.validate())
        XCTAssertEqual(withReason.revocationReasons, ["b": "malicious script found"])
        XCTAssertEqual(try MarketIndex.decode(try withReason.encoded()).entry(id: "b")?.revocationReason, "malicious script found")
        explained.revocationReason = String(repeating: "x", count: 301)
        XCTAssertThrowsError(try fixture.index(serial: 2, plugins: [explained]).validate())
        XCTAssertTrue(PluginVersion.isBelow("2", minimum: "inf"))
        XCTAssertFalse(PluginVersion.isBelow("2", minimum: nil))

        var entry = fixture.entry(bundle: Data(), urls: ["https://x.test"])
        entry.envs = ["js", "python@3.13"]
        entry.minAppVersion = "1.10"
        XCTAssertFalse(entry.canRun(availableEnvs: ["js"]))
        XCTAssertTrue(entry.canRun(availableEnvs: ["js", "python@3.13"], appVersion: "1.10.0"))
        XCTAssertFalse(entry.canRun(availableEnvs: ["js", "python@3.13"], appVersion: "1.9"))

        entry.envs = ["js"]
        XCTAssertEqual(["1.0.0", "1.3.0", "2.0.0"].map { entry.canRun(availableEnvs: ["js"], apiVersion: PluginAPIVersion($0)!) }, [true, true, false], "one that does not say is for the first")
        entry.apiVersion = try JSONDecoder().decode(PluginAPIRange.self, from: Data(#"{ "min": "2.1.0", "max": "3.0.0" }"#.utf8))
        XCTAssertEqual(["1.0.0", "2.0.0", "2.1.0", "3.4.0", "4.0.0"].map { entry.canRun(availableEnvs: ["js"], apiVersion: PluginAPIVersion($0)!) }, [false, false, true, true, false])
        XCTAssertEqual(try JSONDecoder().decode(MarketEntry.self, from: JSONEncoder().encode(entry)).apiVersion, entry.apiVersion)
        entry.compat = "gopeed@2"
        XCTAssertTrue(entry.canRun(availableEnvs: ["js"], apiVersion: PluginAPIVersion(9, 0, 0)), "the app converts it for itself")
    }
}
