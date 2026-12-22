import Foundation

/// Everything that can go wrong while fetching, verifying or unpacking market data.
public enum MarketError: Error, Equatable, Sendable {
    // Keys and signatures
    case invalidPublicKey
    case invalidPrivateKey
    case malformedSignature
    case signatureMismatch

    // Index content and freshness
    case invalidIndex(String)
    case unsupportedSchema(Int)
    case marketMismatch(expected: String, found: String)
    case expired(expiresAt: Date)
    case rollback(lastSeen: Int, received: Int)

    // Network
    case httpStatus(url: String, status: Int)
    case network(url: String, message: String)
    case responseTooLarge(url: String, limit: Int64)

    // Bundles
    case invalidURL(String)
    case noBundleURLs
    /// The market no longer allows this version (below its minimum version, or delisted).
    case revoked(id: String, version: String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case hashMismatch(expected: String, actual: String)
    /// Every mirror failed; one error per URL, in the order they were tried.
    case allMirrorsFailed([MarketError])

    // Tar archives
    case unsafePath(String)
    case unsupportedEntry(path: String, type: String)
    case duplicateEntry(String)
    case archiveTooLarge(limit: Int64)
    case tooManyEntries(limit: Int)
    case malformedArchive(String)

    // Publishing side (market-tool)
    case invalidRegistryEntry(file: String, reason: String)
    case fileSystem(String)
}

extension MarketError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey: return "The directory's public key is not a base64 32-byte Ed25519 key."
        case .invalidPrivateKey: return "The signing key is not a base64 32-byte Ed25519 private key."
        case .malformedSignature: return "The index signature is not valid base64 Ed25519 signature data."
        case .signatureMismatch: return "The index signature does not match the directory's public key."
        case .invalidIndex(let reason): return "The plug-in directory's index is invalid: \(reason)"
        case .unsupportedSchema(let schema): return "The plug-in directory's index uses unsupported schema \(schema)."
        case .marketMismatch(let expected, let found):
            return "Expected plug-in directory \"\(expected)\" but the index belongs to \"\(found)\"."
        case .expired(let date): return "The plug-in directory's index expired at \(MarketDate.format(date))."
        case .rollback(let lastSeen, let received):
            return "The plug-in directory's index serial \(received) is older than the last seen serial \(lastSeen)."
        case .httpStatus(let url, let status): return "HTTP \(status) from \(url)."
        case .network(let url, let message): return "Could not fetch \(url): \(message)"
        case .responseTooLarge(let url, let limit): return "\(url) is larger than \(limit) bytes."
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .noBundleURLs: return "The plugin has no download URLs."
        case .revoked(let id, let version): return "The plug-in directory has pulled \(id) \(version)."
        case .sizeMismatch(let expected, let actual):
            return "Bundle size is \(actual) bytes, expected \(expected)."
        case .hashMismatch(let expected, let actual):
            return "Bundle SHA-256 is \(actual), expected \(expected)."
        case .allMirrorsFailed(let errors):
            let reasons = errors.map { $0.errorDescription ?? "\($0)" }.joined(separator: "; ")
            return "All download mirrors failed: \(reasons)"
        case .unsafePath(let path): return "Archive path is not allowed: \(path)"
        case .unsupportedEntry(let path, let type): return "Archive entry \(path) has unsupported type \(type)."
        case .duplicateEntry(let path): return "Archive contains \(path) twice."
        case .archiveTooLarge(let limit): return "Archive is larger than \(limit) bytes."
        case .tooManyEntries(let limit): return "Archive has more than \(limit) entries."
        case .malformedArchive(let reason): return "Malformed archive: \(reason)"
        case .invalidRegistryEntry(let file, let reason): return "\(file): \(reason)"
        case .fileSystem(let message): return message
        }
    }
}
