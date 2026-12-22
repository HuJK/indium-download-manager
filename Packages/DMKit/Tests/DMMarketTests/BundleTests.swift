import DMCore
@testable import DMMarket
import XCTest

final class BundleTests: XCTestCase {
    private let fixture = MarketFixture(host: "bundles.test")

    override func tearDown() {
        StubTransport.reset()
        super.tearDown()
    }

    private func makeBundle() throws -> Data {
        try TarArchive.write([.file("manifest.json", Data(#"{"id":"demo"}"#.utf8)), .file("index.js", Data("export {}".utf8))])
    }

    func testVerifyBundleSizeAndHash() throws {
        let data = try makeBundle()
        let good = try XCTUnwrap(fixture.entry(bundle: data, urls: ["https://a.test/x.tar"]).bundle)
        XCTAssertNoThrow(try MarketClient.verifyBundle(data, against: good))

        assertMarketError(.sizeMismatch(expected: good.size, actual: good.size + 1)) {
            try MarketClient.verifyBundle(data + Data([0]), against: good)
        }
        var flipped = data
        flipped[600] ^= 0xFF
        assertMarketError(.hashMismatch(expected: good.sha256, actual: Digest.sha256Hex(flipped))) {
            try MarketClient.verifyBundle(flipped, against: good)
        }
    }

    func testBadMirrorsAreSkippedAndReported() async throws {

        let data = try makeBundle()
        var tampered = data
        tampered[600] ^= 0xFF
        let urls = ["https://down.test/b.tar", "https://short.test/b.tar", "https://evil.test/b.tar", "https://good.test/b.tar"]
        StubTransport.serve(urls[0], status: 503, body: Data())
        StubTransport.serve(urls[1], body: data.prefix(100))
        StubTransport.serve(urls[2], body: tampered)
        StubTransport.serve(urls[3], body: data)
        let client = MarketClient(transport: StubTransport(), stateStore: MemoryKeyValueStore())
        let directory = try makeTemporaryDirectory()

        let entry = fixture.entry(bundle: data, urls: urls)
        let extracted = try await client.downloadBundle(entry, into: directory)
        XCTAssertEqual(extracted.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("index.js")), Data("export {}".utf8))

        // Without the good mirror every failure is reported, in order.
        let failing = fixture.entry(bundle: data, urls: Array(urls.prefix(3)))
        let error = await asyncError { try await client.downloadBundle(failing, into: directory) }
        XCTAssertEqual(error as? MarketError, .allMirrorsFailed([
            .httpStatus(url: urls[0], status: 503),
            .sizeMismatch(expected: Int64(data.count), actual: 100),
            .hashMismatch(expected: entry.bundle!.sha256, actual: Digest.sha256Hex(tampered)),
        ]))
        // Only the one successful extraction exists.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testVerifiedButUnsafeBundleIsNotExtracted() async throws {

        // A market that signed a malicious tar still cannot escape the target directory.
        var evil = Data()
        evil.append(contentsOf: try TarHeader(name: "../escape.js", mode: 0o644, size: 0, typeflag: TarHeader.typeFile).encode())
        evil.append(Data(count: 1024))
        StubTransport.serve("https://evil-signed.test/e.tar", body: evil)
        let client = MarketClient(transport: StubTransport(), stateStore: MemoryKeyValueStore())
        let directory = try makeTemporaryDirectory()

        let error = await asyncError {
            try await client.downloadBundle(self.fixture.entry(bundle: evil, urls: ["https://evil-signed.test/e.tar"]), into: directory)
        }
        XCTAssertEqual(error as? MarketError, .unsafePath("../escape.js"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }
}
