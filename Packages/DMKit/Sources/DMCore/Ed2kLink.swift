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

/// Links as people write them, and as URLs: the same thing, but for ed2k's.
public enum LinkText {
    public static func url(_ text: String, relativeTo base: URL? = nil) -> URL? {
        if text.lowercased().hasPrefix("ed2k:") { return Ed2kLink(text)?.url }
        return URL(string: text, relativeTo: base)?.absoluteURL
    }

    /// The addresses in what someone pasted: one a line, and several on a line when each starts like a link.
    public static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: #"[ \t]+(?=(?:https?|ed2k)://|magnet:\?)"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func text(of url: URL) -> String {
        let text = url.absoluteString
        guard url.scheme?.lowercased() == Ed2kLink.scheme, !text.lowercased().hasPrefix("ed2k://") else { return text }
        return String(text.dropFirst(5)).removingPercentEncoding ?? text
    }
}
