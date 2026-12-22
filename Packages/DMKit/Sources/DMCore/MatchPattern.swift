import Foundation

/// Chrome-extension style URL match pattern, as used by Gopeed's `scripts[].match.urls`.
/// Grammar: `<all_urls>` | `<scheme>://<host><path>` | `magnet:<pattern>`
///   scheme: `*` (http or https), `http`, `https`, `ftp`, ...
///   host:   `*` | `*.<domain>` | `<domain>`   (`*.<domain>` also matches `<domain>` itself)
///   path:   starts with `/`, `*` matches any run of characters. Like Gopeed, only the path is
///           compared (not the query), and a missing trailing slash is ignored on both sides, so
///           `/watch/*` matches `/watch?v=1`. Page scripts (`PluginPageScript`, userscripts'
///           `@match`) are made with `query: true`: there, as in Chrome, a path with a `?` in it is
///           compared with the path and the query (`/search?q=*`).
///   magnet: `*` matches any run of the text after `magnet:` (`magnet:?xt=urn:btih:*`).
public struct MatchPattern: Hashable, Sendable, CustomStringConvertible {
    public let raw: String
    private let allURLs: Bool
    private let magnet: String?
    private let scheme: String
    private let host: String
    private let path: String
    private let comparesQuery: Bool

    public init?(_ raw: String, query: Bool = false) {
        self.raw = raw
        comparesQuery = query
        if raw == "<all_urls>" {
            allURLs = true
            magnet = nil
            scheme = "*"; host = "*"; path = "/*"
            return
        }
        allURLs = false
        if raw.lowercased().hasPrefix("magnet:"), !raw.hasPrefix("magnet://") {
            magnet = String(raw.dropFirst("magnet:".count))
            scheme = "magnet"; host = ""; path = ""
            return
        }
        magnet = nil
        guard let sep = raw.range(of: "://") else { return nil }
        let scheme = String(raw[..<sep.lowerBound]).lowercased()
        let rest = raw[sep.upperBound...]
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let host = String(rest[..<slash]).lowercased()
        let path = slash == rest.endIndex ? "/*" : String(rest[slash...])
        guard !scheme.isEmpty, !host.isEmpty else { return nil }
        if host != "*", host.contains("*"), !(host.hasPrefix("*.") && !host.dropFirst(2).contains("*")) {
            return nil
        }
        self.scheme = scheme
        self.host = host
        self.path = path
    }

    public var description: String { raw }

    public func matches(_ url: URL) -> Bool {
        guard let urlScheme = url.scheme?.lowercased() else { return false }
        if allURLs { return ["http", "https", "ftp", "file"].contains(urlScheme) }
        if let magnet {
            guard urlScheme == "magnet", let colon = url.absoluteString.firstIndex(of: ":") else { return false }
            return Self.glob(magnet, String(url.absoluteString[url.absoluteString.index(after: colon)...]))
        }

        if scheme == "*" {
            guard urlScheme == "http" || urlScheme == "https" else { return false }
        } else if scheme != urlScheme {
            return false
        }

        let urlHost = (url.host ?? "").lowercased()
        if host != "*" {
            if host.hasPrefix("*.") {
                let domain = String(host.dropFirst(2))
                guard urlHost == domain || urlHost.hasSuffix("." + domain) else { return false }
            } else if host != urlHost {
                return false
            }
        }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var target = components?.path ?? url.path
        if comparesQuery, path.contains("?") { target += "?" + (components?.percentEncodedQuery ?? "") }
        if !target.hasSuffix("/") { target += "/" }
        var pattern = path
        if !pattern.hasSuffix("*"), !pattern.hasSuffix("/") { pattern += "/" }
        return Self.glob(pattern, target)
    }

    /// `*` matches any run of characters; everything else is literal.
    static func glob(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] != "*", p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi; mark = ti; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

/// A userscript `@include` / `@exclude` rule, compared with the whole URL, ignoring case (as
/// Tampermonkey and Violentmonkey do):
///   - `/…/`: a regular expression;
///   - anything else: a glob where `*` matches any run of characters and `.tld` any top-level
///     domain (`.com`, `.co.uk`); everything else is literal.
public struct URLGlob: Hashable, Sendable, CustomStringConvertible {
    public let raw: String
    /// The rule as a regular expression (JavaScript syntax; also what `matches` uses).
    public let regex: String

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        self.raw = trimmed
        if trimmed.count > 2, trimmed.hasPrefix("/"), trimmed.hasSuffix("/") {
            regex = String(trimmed.dropFirst().dropLast())
        } else {
            regex = "^" + Self.globToRegex(trimmed) + "$"
        }
        guard (try? NSRegularExpression(pattern: regex, options: [.caseInsensitive])) != nil else { return nil }
    }

    public var description: String { raw }

    public func matches(_ url: URL) -> Bool { matches(url.absoluteString) }

    public func matches(_ text: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: regex, options: [.caseInsensitive]) else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static let tld = #"\.[a-z0-9-]{2,}(?:\.[a-z]{2,3})?"#

    static func globToRegex(_ glob: String) -> String {
        var out = ""
        var rest = Substring(glob)
        while let first = rest.first {
            if rest.lowercased().hasPrefix(".tld"), rest.dropFirst(4).first.map({ "/:?#".contains($0) }) ?? true {
                out += tld
                rest = rest.dropFirst(4)
            } else if first == "*" {
                out += ".*"
                rest = rest.dropFirst()
            } else {
                out += NSRegularExpression.escapedPattern(for: String(first))
                rest = rest.dropFirst()
            }
        }
        return out
    }
}

/// Host allow-list entry for a plugin's network permission: `*`, `example.com`, `*.example.com`.
public struct HostPattern: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: String

    public init(_ raw: String) { self.raw = raw.lowercased() }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(raw)
    }

    public var description: String { raw }

    public func matches(host: String) -> Bool {
        let host = host.lowercased()
        if raw == "*" { return true }
        if raw.hasPrefix("*.") {
            let domain = String(raw.dropFirst(2))
            return host == domain || host.hasSuffix("." + domain)
        }
        return host == raw
    }
}

/// Which hosts a plugin may reach over HTTP(S). Only http and https are ever allowed.
public struct NetworkPolicy: Hashable, Codable, Sendable {
    public var allowedHosts: [HostPattern]

    public init(allowedHosts: [HostPattern]) { self.allowedHosts = allowedHosts }

    public static let denyAll = NetworkPolicy(allowedHosts: [])
    public static let allowAll = NetworkPolicy(allowedHosts: [HostPattern("*")])

    public var allowsAll: Bool { allowedHosts.contains { $0.raw == "*" } }

    public func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return allowedHosts.contains { $0.matches(host: host) }
    }
}
