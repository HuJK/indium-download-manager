import Foundation

/// Links as people write them, and as URLs: the same thing, but for those that are not made as URLs are. Such a link is
/// carried whole, as the text after its scheme. What a link is good for is not known here: engines say what they take.
public enum LinkText {
    private static let web: Set<String> = ["http", "https"]

    public static func url(_ text: String, relativeTo base: URL? = nil) -> URL? {
        guard let scheme = scheme(of: text), !web.contains(scheme), let whole = whole(text) else { return URL(string: text, relativeTo: base)?.absoluteURL }
        return whole.addingPercentEncoding(withAllowedCharacters: .alphanumerics).flatMap { URL(string: scheme + ":" + $0) }
    }

    /// What stands where a host would be and is none: each system's URL makes something else of such a link, or nothing.
    /// Nil: it is a URL.
    private static func whole(_ text: String) -> String? {
        guard let start = text.range(of: "://") else { return nil }
        let place = text[start.upperBound...].prefix { !"/?#".contains($0) }
        if place.contains(where: { " |<>\"\\^`{}".contains($0) }) { return text }
        // Bars, as a browser hands them on.
        return place.range(of: "%7C", options: .caseInsensitive) == nil ? nil : text.replacingOccurrences(of: "%7C", with: "|", options: .caseInsensitive)
    }

    /// Of a text that begins as an address does, with `scheme://` or `scheme:?`; in small letters.
    public static func scheme(of text: String) -> String? {
        text.range(of: #"^[a-z][a-z0-9+.-]*(?=://|:\?)"#, options: [.regularExpression, .caseInsensitive]).map { text[$0].lowercased() }
    }

    /// How it begins, as the user sees it: `demo://`, `demo:`.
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
        let text = url.absoluteString
        guard let scheme = url.scheme?.lowercased(), !web.contains(scheme) else { return text }
        if let carried = String(text.dropFirst(scheme.count + 1)).removingPercentEncoding, Self.scheme(of: carried) == scheme { return carried }
        return whole(text) ?? text
    }

    // MARK: What a link says itself

    private final class Readers: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String: LinkReader] = [:]
        subscript(scheme: String) -> LinkReader? {
            get { lock.withLock { all[scheme] } }
            set { lock.withLock { all[scheme] = newValue } }
        }
    }
    private static let readers = Readers()

    /// From now on names and sizes are read out of such links. (The coordinator does it for the engines it is given.)
    static func learn(_ reader: LinkReader) { readers[reader.scheme] = reader }

    /// Nil: such links say nothing, or nobody can read them.
    public static func file(of url: URL) -> LinkReader.File? { url.scheme.flatMap { readers[$0.lowercased()] }?.read(url) }
}

/// Reads what a link says of the file it leads to. The engine that takes such links brings it.
public struct LinkReader: Hashable, Sendable {
    public struct File: Hashable, Sendable {
        public var name: String?
        public var size: Int64?

        public init(name: String? = nil, size: Int64? = nil) { (self.name, self.size) = (name, size) }
    }

    public let scheme: String
    let read: @Sendable (URL) -> File?

    /// - Parameter scheme: in small letters.
    public init(_ scheme: String, read: @escaping @Sendable (URL) -> File?) { (self.scheme, self.read) = (scheme, read) }

    public static func == (a: LinkReader, b: LinkReader) -> Bool { a.scheme == b.scheme }
    public func hash(into hasher: inout Hasher) { hasher.combine(scheme) }
}
