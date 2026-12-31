// SPDX-License-Identifier: GPL-3.0-or-later
// Indium's addition to the proxy (not in iDroid's WebProxyServer).

import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Cookies the proxy keeps for one client instead of handing them to its web views (Indium, plan
/// section 9, cookie custody in the proxy): every HttpOnly cookie a response sets. The client's web views never
/// have them, so nothing that runs there (the page, the scripts a host lets in) or reads their
/// store can get them; the proxy adds them to the requests they belong to.
///
/// The rules are a browser's (RFC 6265 and WebKit's): domain, path, Secure, expiry, SameSite, and
/// no cookies on cross-site subresource requests, as WebKit blocks third-party cookies. Cookies with
/// an expiry are kept in `file`; session cookies only while the app runs, as WebKit does.
public final class WebProxyCookieVault: @unchecked Sendable {
    /// Where a request stands to the page that made it.
    public enum Site: Equatable, Sendable {
        /// The same site, a page the user opened, or the application itself.
        case same
        /// Another site's link or form to this one: a top-level navigation.
        case crossNavigation
        /// Another site's image, script, frame or fetch: no cookies (third-party).
        case crossSubresource
    }

    private let lock = NSLock()
    private var cookies: [HTTPCookie] = []
    private var file: URL?
    private var observers: [UUID: @Sendable () -> Void] = [:]

    public init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([Saved].self, from: data) {
            let now = Date()
            cookies = saved.compactMap(\.cookie).filter { ($0.expiresDate ?? .distantFuture) > now }
        }
    }

    // MARK: The application's side (its cookie layer)

    /// The cookies kept now (not expired).
    public func allCookies() -> [HTTPCookie] {
        let now = Date()
        return lock.withLock { cookies.filter { ($0.expiresDate ?? .distantFuture) > now } }
    }

    /// Keeps a cookie (one with the same name, domain and path is replaced); an expired one deletes it.
    public func set(_ cookie: HTTPCookie) {
        lock.withLock { put(cookie) }
        changed()
    }

    public func delete(_ cookie: HTTPCookie) {
        let removed = lock.withLock {
            let before = cookies.count
            cookies.removeAll { Self.same($0, cookie) }
            return cookies.count != before
        }
        if removed { changed() }
    }

    /// `changed` runs (on the queue that changed them) after the kept cookies changed.
    @discardableResult
    public func observe(_ changed: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = changed }
        return id
    }

    public func stopObserving(_ id: UUID) {
        lock.withLock { observers[id] = nil }
    }

    public func removeAll() {
        lock.withLock { cookies = [] }
        changed()
    }

    /// Its plug-in was removed, and the file with it: what still runs of it writes none anew.
    public func leaveFile() {
        lock.withLock {
            if let file { try? FileManager.default.removeItem(at: file) }
            (cookies, file) = ([], nil)
        }
        changed()
    }

    // MARK: The proxy's side

    /// The `Cookie` header to send: what the client sent, and the kept cookies for this request.
    /// A kept cookie replaces one of the same name the client sent.
    public func cookieHeader(sent: String?, url: URL, method: String, site: Site) -> String? {
        let kept = matching(url, method: method, site: site)
        guard !kept.isEmpty else { return sent }
        let names = Set(kept.map(\.name))
        let theirs = (sent ?? "").split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { pair in
            !pair.isEmpty && !names.contains(pair.split(separator: "=", maxSplits: 1).first.map(String.init) ?? pair)
        }
        return (theirs + kept.map { "\($0.name)=\($0.value)" }).joined(separator: "; ")
    }

    /// A response's `Set-Cookie` values: the HttpOnly ones are kept (and left out); the client gets
    /// the rest. A cross-site subresource's HttpOnly cookies are dropped, neither kept nor passed on:
    /// WebKit would block them as third-party, and a request taken for one by mistake (plain HTTP
    /// with no referrer) must not leave one in the web views.
    public func received(_ values: [String], url: URL, site: Site) -> [String] {
        guard !values.isEmpty else { return values }
        if site == .crossSubresource {
            return values.filter { value in
                HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: url).first?.isHTTPOnly != true
                    && !value.split(separator: ";").dropFirst().contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "httponly" }
            }
        }
        let secure = ["https", "wss"].contains(url.scheme?.lowercased() ?? "")
        var passed: [String] = []
        var touched = false
        lock.withLock {
            for value in values {
                guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: url).first,
                      secure || !cookie.isSecure else {
                    passed.append(value) // not a cookie this site may set: the client decides
                    continue
                }
                if cookie.isHTTPOnly {
                    put(cookie)
                    touched = true
                } else {
                    // A newer plain cookie of the same name wins over a kept one.
                    let before = cookies.count
                    cookies.removeAll { Self.same($0, cookie) }
                    touched = touched || cookies.count != before
                    passed.append(value)
                }
            }
        }
        if touched { changed() }
        return passed
    }

    /// The kept cookies a request carries, longer paths first (RFC 6265 5.4).
    func matching(_ url: URL, method: String, site: Site, now: Date = Date()) -> [HTTPCookie] {
        guard site != .crossSubresource, let host = url.host?.lowercased() else { return [] }
        let secure = ["https", "wss"].contains(url.scheme?.lowercased() ?? "")
        let path = url.path.isEmpty ? "/" : url.path
        let safe = ["GET", "HEAD", "OPTIONS"].contains(method.uppercased())
        return lock.withLock {
            cookies.filter { cookie in
                guard (cookie.expiresDate ?? .distantFuture) > now, !cookie.isSecure || secure,
                      Self.domainMatches(host: host, domain: cookie.domain), Self.pathMatches(path, cookie.path) else { return false }
                guard site == .crossNavigation else { return true }
                switch cookie.sameSite {
                case "strict": return false
                case "lax": return safe
                default: return true
                }
            }
            .sorted { $0.path.count > $1.path.count }
        }
    }

    /// Where a request stands, from what WebKit says (`Sec-Fetch-Site`, `-Mode`, `-Dest`), else from
    /// its Referer. `firstParty`: a client that is the application itself, not a page.
    public static func site(of request: WebProxyRequest, firstParty: Bool) -> Site {
        if firstParty { return .same }
        let topLevel = request.field("Sec-Fetch-Mode")?.lowercased() == "navigate"
            && request.field("Sec-Fetch-Dest")?.lowercased() == "document"
        switch request.field("Sec-Fetch-Site")?.lowercased() {
        case "same-origin", "same-site", "none": return .same
        case "cross-site": return topLevel ? .crossNavigation : .crossSubresource
        default: break
        }
        // No fetch metadata (WebKit sends it to secure origins only): compare the referrer's site,
        // or the origin's when there is no referrer (a WebSocket's handshake carries only that).
        let navigation = request.document || request.navigation
        guard let referrer = (request.referrer ?? request.field("Origin")).flatMap(URL.init(string:))?.host?.lowercased(),
              let host = URL(string: request.url)?.host?.lowercased() else {
            return navigation ? .crossNavigation : .crossSubresource
        }
        if registrableDomain(referrer) == registrableDomain(host) { return .same }
        return navigation ? .crossNavigation : .crossSubresource
    }

    /// The site a host belongs to, near enough without the public suffix list: its last two labels,
    /// or three under a two-letter country domain with a common second level (`example.co.uk`).
    static func registrableDomain(_ host: String) -> String {
        if host.allSatisfy({ $0.isNumber || $0 == "." }) || host.contains(":") { return host }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return host }
        let second: Set<String> = ["co", "com", "net", "org", "gov", "edu", "ac", "or", "ne", "go", "gr", "ad", "lg", "ed", "idv"]
        let take = labels.last!.count == 2 && second.contains(labels[labels.count - 2]) ? 3 : 2
        return labels.suffix(take).joined(separator: ".")
    }

    static func domainMatches(host: String, domain: String) -> Bool {
        let domain = domain.lowercased()
        if domain.hasPrefix(".") {
            let bare = String(domain.dropFirst())
            return host == bare || host.hasSuffix(domain)
        }
        return host == domain
    }

    static func pathMatches(_ path: String, _ cookiePath: String) -> Bool {
        if path == cookiePath { return true }
        guard path.hasPrefix(cookiePath) else { return false }
        return cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).first == "/"
    }

    static func same(_ a: HTTPCookie, _ b: HTTPCookie) -> Bool {
        a.name == b.name && a.domain.lowercased() == b.domain.lowercased() && a.path == b.path
    }

    /// Under `lock`.
    private func put(_ cookie: HTTPCookie) {
        cookies.removeAll { Self.same($0, cookie) }
        if (cookie.expiresDate ?? .distantFuture) > Date() { cookies.append(cookie) }
    }

    private func changed() {
        lock.withLock {
            guard let file, let data = try? JSONEncoder().encode(cookies.filter { $0.expiresDate != nil }.map(Saved.init)) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        for observer in lock.withLock({ Array(observers.values) }) { observer() }
    }

    /// A cookie as the file keeps it.
    struct Saved: Codable {
        var name: String
        var value: String
        var domain: String
        var path: String
        var secure: Bool
        var expires: Double?
        var sameSite: String?

        init(_ cookie: HTTPCookie) {
            name = cookie.name
            value = cookie.value
            domain = cookie.domain
            path = cookie.path
            secure = cookie.isSecure
            expires = cookie.expiresDate?.timeIntervalSince1970
            sameSite = cookie.sameSite
        }

        /// Every kept cookie is HttpOnly.
        var cookie: HTTPCookie? {
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name, .value: value, .domain: domain, .path: path,
                HTTPCookiePropertyKey("HttpOnly"): "TRUE",
            ]
            if secure { properties[.secure] = "TRUE" }
            if let expires { properties[.expires] = Date(timeIntervalSince1970: expires) }
            if let sameSite { properties[HTTPCookie.sameSiteKey] = sameSite }
            return HTTPCookie(properties: properties)
        }
    }
}
