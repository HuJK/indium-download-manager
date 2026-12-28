import Foundation

/// A file on the ed2k network: `ed2k://|file|name|size|hash|...|/`. The bars, and names in any script where a host would
/// be, are not what URLs are made of: the app carries such a link whole, as the text after `ed2k:`.
public struct Ed2kLink: Hashable, Sendable {
    public static let scheme = "ed2k"
    /// As it was given.
    public let text: String
    public let name: String
    public let size: Int64
    /// 32 hex digits.
    public let hash: String

    public init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("ed2k://") else { return nil }
        // A browser hands the bars on in its own way.
        if !text.contains("|") { text = text.replacingOccurrences(of: "%7C", with: "|", options: .caseInsensitive) }
        let parts = text.dropFirst(7).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 5, parts[0].isEmpty, parts[1].lowercased() == "file", let size = Int64(parts[3]), size > 0,
              parts[4].count == 32, parts[4].allSatisfy(\.isHexDigit) else { return nil }
        let name = parts[2].removingPercentEncoding ?? parts[2]
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        self.text = text
        self.name = FileNames.sanitize(name, fallback: "download")
        self.size = size
        hash = parts[4].lowercased()
    }

    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        self.init(LinkText.text(of: url))
    }

    public var url: URL { URL(string: "ed2k:" + (text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))! }
}

/// Links as people write them, and as URLs: the same thing, but for those that are not made as URLs are. Such a link is
/// carried whole, as the text after its scheme. What a link is good for is not known here: engines say what they take.
public enum LinkText {
    private static let web: Set<String> = ["http", "https"]

    public static func url(_ text: String, relativeTo base: URL? = nil) -> URL? {
        if let link = Ed2kLink(text) { return link.url }
        // What stands where a host would be and is none: each system's URL makes something else of it, or nothing.
        guard let scheme = scheme(of: text), !web.contains(scheme), let start = text.range(of: "://"),
              text[start.upperBound...].prefix(while: { !"/?#".contains($0) }).contains(where: { " |<>\"\\^`{}".contains($0) })
        else { return URL(string: text, relativeTo: base)?.absoluteURL }
        return text.addingPercentEncoding(withAllowedCharacters: .alphanumerics).flatMap { URL(string: scheme + ":" + $0) }
    }

    /// Of a text that begins as an address does, with `scheme://` or `scheme:?`; in small letters.
    public static func scheme(of text: String) -> String? {
        text.range(of: #"^[a-z][a-z0-9+.-]*(?=://|:\?)"#, options: [.regularExpression, .caseInsensitive]).map { text[$0].lowercased() }
    }

    /// How it begins, as the user sees it: `ed2k://`, `magnet:`.
    public static func beginning(of url: URL) -> String {
        let scheme = url.scheme ?? ""
        return scheme + (text(of: url).dropFirst(scheme.count).hasPrefix("://") ? "://" : ":")
    }

    /// The addresses in what someone pasted: one a line, and several on a line when each starts like a link.
    public static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: #"[ \t]+(?=[a-z][a-z0-9+.-]*:(?://|\?))"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The link as the app has it, whatever a page made of it on the way.
    public static func plain(_ url: URL) -> URL { self.url(text(of: url)) ?? url }

    public static func text(of url: URL) -> String {
        var text = url.absoluteString
        if let scheme = url.scheme, !web.contains(scheme.lowercased()),
           let whole = String(text.dropFirst(scheme.count + 1)).removingPercentEncoding, Self.scheme(of: whole) == scheme.lowercased() { text = whole }
        return Ed2kLink(text)?.text ?? text
    }
}
