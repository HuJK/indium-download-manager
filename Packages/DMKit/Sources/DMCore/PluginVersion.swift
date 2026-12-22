import Foundation

/// Plugin version strings as markets and manifests write them: dotted numbers ("1.10" > "1.9").
public enum PluginVersion {
    /// The minimum version a market writes to delist a plugin: every version is below it.
    public static let delisted = "inf"

    /// Compares dotted numeric versions; missing or non-numeric components count as 0.
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// True when a market's `minimumVersion` rules `version` out ("inf" rules out every version).
    public static func isBelow(_ version: String, minimum: String?) -> Bool {
        guard let minimum else { return false }
        if minimum == delisted { return true }
        return compare(version, minimum) == .orderedAscending
    }

    /// What a `minimumVersion` may be: "inf", or a version without spaces.
    public static func isValidMinimum(_ value: String) -> Bool {
        value == delisted || (!value.isEmpty && !value.contains(where: \.isWhitespace) && value.count <= 64)
    }
}
