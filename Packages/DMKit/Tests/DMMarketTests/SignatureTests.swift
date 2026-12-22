@testable import DMMarket
import XCTest

final class SignatureTests: XCTestCase {
    private let fixture = MarketFixture()
    private let indexData = Data(#"{"schema":1}"#.utf8)

    func testGoodSignatureVerifies() throws {
        let signature = try MarketSigner.sign(indexData: indexData, privateKey: fixture.privateKey)
        XCTAssertNoThrow(try MarketVerifier.verify(indexData: indexData, signature: signature, publicKey: fixture.publicKey))
        // Trailing newline in the .sig file is fine.
        XCTAssertNoThrow(try MarketVerifier.verify(indexData: indexData, signature: signature + "\n", publicKey: fixture.publicKey))
    }

    func testTamperedDataFails() throws {
        let signature = try MarketSigner.sign(indexData: indexData, privateKey: fixture.privateKey)
        var tampered = indexData
        tampered[tampered.count - 2] = UInt8(ascii: "2")
        assertMarketError(.signatureMismatch) {
            try MarketVerifier.verify(indexData: tampered, signature: signature, publicKey: fixture.publicKey)
        }
    }

    func testWrongKeyFails() throws {
        let signature = try MarketSigner.sign(indexData: indexData, privateKey: fixture.privateKey)
        let other = MarketFixture()
        assertMarketError(.signatureMismatch) {
            try MarketVerifier.verify(indexData: indexData, signature: signature, publicKey: other.publicKey)
        }
    }

    func testMalformedInputs() {
        assertMarketError(.malformedSignature) {
            try MarketVerifier.verify(indexData: indexData, signature: "not base64!", publicKey: fixture.publicKey)
        }
        assertMarketError(.malformedSignature) {
            try MarketVerifier.verify(indexData: indexData, signature: Data(count: 10).base64EncodedString(), publicKey: fixture.publicKey)
        }
        assertMarketError(.invalidPublicKey) {
            try MarketVerifier.verify(indexData: indexData, signature: "", publicKey: Data(count: 31).base64EncodedString())
        }
        assertMarketError(.invalidPrivateKey) {
            try MarketSigner.sign(indexData: indexData, privateKey: "short")
        }
    }

    func testFingerprintAndSignatureURL() throws {
        let fingerprint = try XCTUnwrap(fixture.source.keyFingerprint)
        XCTAssertEqual(fingerprint.count, 19)
        XCTAssertEqual(fingerprint.split(separator: " ").count, 4)
        XCTAssertNil(MarketSource.fingerprint(ofPublicKey: "nope"))
        XCTAssertEqual(try MarketSigner.publicKey(forPrivateKey: fixture.privateKey), fixture.publicKey)

        let source = MarketSource(id: "m", name: "M", indexURL: URL(string: "https://x.test/m/index.json?v=2")!, publicKey: "")
        XCTAssertEqual(source.signatureURL.absoluteString, "https://x.test/m/index.json.sig?v=2")
    }
}
