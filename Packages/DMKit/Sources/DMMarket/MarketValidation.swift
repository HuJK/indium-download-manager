import Foundation

/// Syntax checks shared by the client (index validation) and market-tool (registry validation).
enum MarketValidation {
    /// Longest `revocationReason` (characters): a sentence or two for the warning.
    static let maxRevocationReason = 300

    /// Market and plugin ids: 1-64 chars of [a-z0-9._-], starting with a letter or digit.
    /// They end up in file names and in "<market>/<plugin>" ids, so "/" is never allowed.
    static func isValidID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard (1...64).contains(bytes.count), isLowerAlnum(bytes[0]) else { return false }
        return bytes.allSatisfy { isLowerAlnum($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: ".") }
    }

    /// Lowercase hex of an exact length (commit SHAs: 40, SHA-256: 64).
    static func isLowerHex(_ value: String, length: Int) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == length && bytes.allSatisfy { isDigit($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) }
    }

    /// Runtime environments such as "js", "python@3.13" or "linux".
    static func isValidEnv(_ env: String) -> Bool {
        let parts = env.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let name = parts.first?.utf8, let first = name.first,
              isLowerAlpha(first),
              name.allSatisfy({ isLowerAlnum($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") })
        else { return false }
        if parts.count == 2 {
            let version = parts[1].utf8
            return !version.isEmpty && version.allSatisfy { isDigit($0) || $0 == UInt8(ascii: ".") }
        }
        return true
    }

    /// A relative path with "/" separators and no empty, "." or ".." components.
    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 1024, !path.hasPrefix("/"), !path.contains("\0") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    static func isHTTPS(_ string: String) -> Bool {
        guard let url = URL(string: string), url.scheme?.lowercased() == "https", url.host != nil else { return false }
        return true
    }

    private static func isDigit(_ b: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b) }
    private static func isLowerAlpha(_ b: UInt8) -> Bool { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(b) }
    private static func isLowerAlnum(_ b: UInt8) -> Bool { isDigit(b) || isLowerAlpha(b) }
}
