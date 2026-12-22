// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Network

/// Which of an Android application's WebViews a request through the proxy
/// belongs to. The proxy knows the application (its data store's
/// credential) but not the view: a document request goes to the view that
/// is navigating to it, a request with a referrer to the view showing that
/// origin, and any other to the view that navigated last.
public enum WebProxyRoute {
    public struct View: Equatable, Sendable {
        public var id: Int
        /// The URL the view shows.
        public var page: String?
        /// The URL the view is navigating to.
        public var pending: String?
        /// When the view last navigated: a later one has a larger number.
        public var used: Int

        public init(id: Int, page: String?, pending: String?, used: Int) {
            self.id = id
            self.page = page
            self.pending = pending
            self.used = used
        }
    }

    public static func view(url: String, document: Bool, referrer: String?, among views: [View]) -> Int? {
        let latest = views.sorted { $0.used > $1.used }
        if document, let view = latest.first(where: { $0.pending == url || $0.page == url }) { return view.id }
        if let origin = referrer.flatMap(origin), let view = latest.first(where: { $0.page.flatMap(Self.origin) == origin }) {
            return view.id
        }
        return latest.first?.id
    }

    /// A URL's scheme, host and port.
    static func origin(_ url: String) -> String? {
        guard let components = URLComponents(string: url), let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased() else { return nil }
        return "\(scheme)://\(host):\(components.port ?? (scheme == "https" ? 443 : 80))"
    }
}

/// The HTTP Strict Transport Security a server's responses through the
/// proxy declare. WebKit ignores the header on a connection whose
/// certificate a delegate accepted, as the proxy's are, so the proxy keeps
/// it itself and sends a plain-HTTP request for such a host to its HTTPS
/// URL (RFC 6797). The device's preloaded list still applies in WebKit.
public struct WebProxyHSTS: Sendable {
    private struct Entry: Sendable {
        var expires: Date
        var subdomains: Bool
    }

    private var hosts: [String: Entry] = [:]

    public init() {}

    /// Takes note of a Strict-Transport-Security `value` from `host` over HTTPS.
    public mutating func note(host: String, value: String, now: Date = Date()) {
        let host = host.lowercased()
        guard !Self.isAddress(host) else { return }
        var age: Double?
        var subdomains = false
        for directive in value.split(separator: ";") {
            let parts = directive.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            guard let name = parts.first?.lowercased() else { continue }
            if name == "max-age", parts.count == 2, let seconds = Double(parts[1]), seconds >= 0 { age = seconds }
            if name == "includesubdomains" { subdomains = true }
        }
        guard let age else { return }
        if age == 0 {
            hosts[host] = nil
        } else {
            hosts[host] = Entry(expires: now.addingTimeInterval(age), subdomains: subdomains)
        }
    }

    /// Whether a plain-HTTP request for `host` goes to HTTPS instead.
    public func upgrades(host: String, now: Date = Date()) -> Bool {
        let host = host.lowercased()
        if let entry = hosts[host], entry.expires > now { return true }
        var parent = Substring(host)
        while let dot = parent.firstIndex(of: ".") {
            parent = parent[parent.index(after: dot)...]
            if let entry = hosts[String(parent)], entry.subdomains, entry.expires > now { return true }
        }
        return false
    }

    static func isAddress(_ host: String) -> Bool {
        IPv4Address(host) != nil || IPv6Address(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) != nil
    }
}
