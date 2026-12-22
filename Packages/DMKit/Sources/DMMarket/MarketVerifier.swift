#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Checks that index.json was signed by the market's Ed25519 key.
public enum MarketVerifier {
    /// - Parameters:
    ///   - indexData: the exact bytes of index.json as downloaded.
    ///   - signature: the contents of index.json.sig (base64; surrounding whitespace is ignored).
    ///   - publicKey: base64 of the raw 32-byte public key.
    public static func verify(indexData: Data, signature: String, publicKey: String) throws {
        let key = try self.publicKey(base64: publicKey)
        guard let signatureBytes = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              signatureBytes.count == 64
        else { throw MarketError.malformedSignature }
        guard key.isValidSignature(signatureBytes, for: indexData) else { throw MarketError.signatureMismatch }
    }

    public static func publicKey(base64: String) throws -> Curve25519.Signing.PublicKey {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)), raw.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
        else { throw MarketError.invalidPublicKey }
        return key
    }
}
