#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Key generation and index signing for market maintainers (used by market-tool).
public enum MarketSigner {
    /// A fresh Ed25519 key pair, both halves as base64 of the raw 32-byte representation.
    public static func generateKeyPair() -> (privateKey: String, publicKey: String) {
        let key = Curve25519.Signing.PrivateKey()
        return (key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())
    }

    public static func publicKey(forPrivateKey base64: String) throws -> String {
        try privateKey(base64).publicKey.rawRepresentation.base64EncodedString()
    }

    /// Returns the base64 signature to store in index.json.sig. CryptoKit adds randomness to
    /// Ed25519 signatures, so signing the same bytes twice gives different (equally valid) results.
    public static func sign(indexData: Data, privateKey base64: String) throws -> String {
        try privateKey(base64).signature(for: indexData).base64EncodedString()
    }

    private static func privateKey(_ base64: String) throws -> Curve25519.Signing.PrivateKey {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)), raw.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        else { throw MarketError.invalidPrivateKey }
        return key
    }
}
