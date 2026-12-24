import Foundation

/// A userscript `@match` / `@exclude-match` read the way Tampermonkey reads it (plan section 14,
/// matching the official Tampermonkey). Tampermonkey is looser than Chrome's match patterns (`MatchPattern`):
///   - scheme `http*` (http or https), like `*`;
///   - `*` anywhere in the host (`*.google.*`), and `.tld` at its end (any top-level domain);
///   - a port (`localhost:8080`, `localhost:*`); without one, any port.
/// A pattern `MatchPattern` reads the same way stays a match pattern; any other becomes a
/// `/regular expression/` over the whole URL (a `URLGlob`), which the page script's rules already have.
public enum UserscriptMatch {
    /// Where a pattern goes in `PluginPageScript`.
    public enum Rule: Equatable, Sendable {
        /// A match pattern (`matches`, `excludeMatches`).
        case pattern(String)
        /// A `/regular expression/` (`includes`, `excludes`).
        case regex(String)
    }

    public static func rule(_ raw: String) -> Rule? {
        let raw = raw.trimmingCharacters(in: .whitespaces)
        if isStrict(raw) { return .pattern(raw) }
        return regex(raw).map { .regex("/" + $0 + "/") }
    }

    /// Whether `MatchPattern` reads the pattern as Tampermonkey does.
    static func isStrict(_ raw: String) -> Bool {
        guard MatchPattern(raw, query: true) != nil else { return false }
        if raw == "<all_urls>" || raw.lowercased().hasPrefix("magnet:") { return true }
        guard let separator = raw.range(of: "://") else { return false }
        let scheme = raw[..<separator.lowerBound]
        if scheme != "*", scheme.contains("*") { return false }
        let rest = raw[separator.upperBound...]
        let host = rest.prefix { $0 != "/" }.lowercased()
        // `MatchPattern` compares the host only, so a port would never match; `.tld` is Tampermonkey's.
        return !host.contains(":") && !host.hasSuffix(".tld")
    }

    /// The pattern as a regular expression over the whole URL (JavaScript and ICU syntax), or nil
    /// when it is not a pattern at all.
    static func regex(_ raw: String) -> String? {
        guard let separator = raw.range(of: "://") else { return nil }
        let scheme = raw[..<separator.lowerBound].lowercased()
        let schemeRegex: String
        if scheme == "*" || scheme == "http*" {
            schemeRegex = "https?"
        } else if !scheme.isEmpty, scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }) {
            schemeRegex = NSRegularExpression.escapedPattern(for: scheme)
        } else {
            return nil
        }
        let rest = raw[separator.upperBound...]
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var host = String(rest[..<slash]).lowercased()
        let path = slash == rest.endIndex ? "/*" : String(rest[slash...])
        guard !host.isEmpty else { return nil }

        var port = #"(?::\d+)?"#
        if !host.hasPrefix("["), let colon = host.lastIndex(of: ":") {
            let value = host[host.index(after: colon)...]
            if value == "*" {
                port = #"(?::\d+)?"#
            } else if !value.isEmpty, value.allSatisfy(\.isNumber) {
                port = ":" + value
            } else {
                return nil
            }
            host = String(host[..<colon])
            guard !host.isEmpty else { return nil }
        }

        var hostRegex = ""
        var remaining = Substring(host)
        if remaining == "*" {
            hostRegex = "[^/:]*"
            remaining = ""
        } else if remaining.hasPrefix("*.") {
            hostRegex = #"(?:[^/:]*\.)?"#
            remaining = remaining.dropFirst(2)
        }
        while let first = remaining.first {
            if remaining == ".tld" {
                hostRegex += URLGlob.tld
                remaining = ""
            } else if first == "*" {
                hostRegex += "[^/:]*"
                remaining = remaining.dropFirst()
            } else {
                hostRegex += NSRegularExpression.escapedPattern(for: String(first))
                remaining = remaining.dropFirst()
            }
        }

        var pathRegex = path.map { $0 == "*" ? ".*" : NSRegularExpression.escapedPattern(for: String($0)) }.joined()
        // As `MatchPattern`: a missing trailing slash is ignored, and the query only counts when the
        // pattern has one.
        if !path.hasSuffix("*"), !path.hasSuffix("/") { pathRegex += "/?" }
        let query = path.contains("?") ? "" : #"(?:\?[^#]*)?"#
        return "^" + schemeRegex + "://" + hostRegex + port + pathRegex + query + "(?:#.*)?$"
    }
}
