#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A market the app trusts: where its index lives and the Ed25519 key that must have signed it.
public struct MarketSource: Codable, Hashable, Identifiable, Sendable {
    /// Must equal `market.id` inside the index.
    public var id: String
    public var name: String
    public var indexURL: URL
    /// Base64 of the raw 32-byte Ed25519 public key.
    public var publicKey: String
    /// True for the market compiled into the app; such markets cannot be removed.
    public var builtin: Bool

    public init(id: String, name: String, indexURL: URL, publicKey: String, builtin: Bool = false) {
        self.id = id
        self.name = name
        self.indexURL = indexURL
        self.publicKey = publicKey
        self.builtin = builtin
    }

    /// index.json.sig next to index.json (".sig" is appended to the path, keeping any query).
    public var signatureURL: URL { Self.signatureURL(for: indexURL) }

    /// Short, human-comparable key id, e.g. "3f2a 9c41 07be d5e8".
    public var keyFingerprint: String? { Self.fingerprint(ofPublicKey: publicKey) }

    public static func signatureURL(for indexURL: URL) -> URL {
        guard var components = URLComponents(url: indexURL, resolvingAgainstBaseURL: true) else {
            return URL(string: indexURL.absoluteString + ".sig") ?? indexURL
        }
        components.percentEncodedPath += ".sig"
        return components.url ?? indexURL
    }

    /// First 16 hex chars of SHA-256 over the raw key bytes, in groups of four. Nil for a malformed key.
    public static func fingerprint(ofPublicKey base64: String) -> String? {
        guard let key = try? MarketVerifier.publicKey(base64: base64) else { return nil }
        let hex = Array(Digest.hex(SHA256.hash(data: key.rawRepresentation)).prefix(16))
        return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0..<$0 + 4]) }.joined(separator: " ")
    }
}
