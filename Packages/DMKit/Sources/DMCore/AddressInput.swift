import Foundation

/// What a browser's address bar opens for what was typed: a URL, a bare host, or (nil) a search.
public enum AddressInput {
    public static func url(for text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = URL(string: text), url.scheme != nil, url.host != nil || url.scheme == "about" { return url }
        guard !text.contains(where: \.isWhitespace) else { return nil }
        let end = text.firstIndex { "/?#".contains($0) } ?? text.endIndex
        var host = String(text[..<end])
        // A port, except in a bare IPv6 address.
        var hasPort = false
        if let colon = host.lastIndex(of: ":"), host.hasSuffix("]") == false, host.hasPrefix("[") || host.filter({ $0 == ":" }).count == 1 {
            guard UInt16(host[host.index(after: colon)...]) != nil else { return nil }
            host = String(host[..<colon])
            hasPort = true
        }
        if let address = IPAddress(host) {
            let bare = address.isIPv6 && !host.hasPrefix("[")
            return URL(string: "http://" + (bare ? "[\(host)]" + text[end...] : text))
        }
        let name = host.lowercased()
        if isLocal(name) || (!name.contains(".") && isLabel(name) && (hasPort || end != text.endIndex)) {
            return URL(string: "http://" + text)
        }
        return name.contains(".") ? URL(string: "https://" + text) : nil
    }

    /// Names of devices on the local network, routers and the like: few have a certificate a browser
    /// trusts, so they are asked over HTTP unless `https://` was typed.
    static func isLocal(_ host: String) -> Bool {
        host == "localhost" || [".local", ".lan", ".home.arpa", ".internal", ".localhost"].contains { host.hasSuffix($0) && host.count > $0.count }
    }

    private static func isLabel(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "-" || $0 == "_" }
    }
}
