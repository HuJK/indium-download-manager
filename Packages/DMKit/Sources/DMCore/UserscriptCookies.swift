import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `GM_cookie` (Tampermonkey's `list`, `set`, `delete`) on the cookies of the browser a script is
/// attached to: the web views' own store, nothing else. Where the local proxy keeps a plugin's
/// HttpOnly cookies (plan section 9), they are not in that store, so a script never sees them; this
/// file does not need to know (plan section 14, low coupling).
///
/// A script reaches the cookies of the site it runs on: the page's host, its parent domains and
/// its subdomains, and any URL its own `@match`/`@include` rules cover.
public enum UserscriptCookies {
    /// What a call names (`details`).
    public struct Details: Sendable {
        public var url: URL?
        public var domain: String?
        public var name: String?
        public var path: String?

        public init(_ object: [String: Any]) {
            url = (object["url"] as? String).flatMap(URL.init(string:))
            domain = (object["domain"] as? String).map { $0.lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
            name = object["name"] as? String
            path = object["path"] as? String
        }
    }

    /// Whether a script on `page` may reach cookies of `host`.
    public static func allows(host: String, page: URL?, applies: (URL) -> Bool) -> Bool {
        let host = bare(host)
        guard !host.isEmpty else { return false }
        if let pageHost = page?.host?.lowercased(),
           host == pageHost || pageHost.hasSuffix("." + host) || host.hasSuffix("." + pageHost) { return true }
        return ["https", "http"].contains { scheme in URL(string: "\(scheme)://\(host)/").map(applies) ?? false }
    }

    /// The cookies `list` returns: those that go to `details.url` (else the page), or those of
    /// `details.domain` and its subdomains; by name and path when given; only ones the script reaches.
    public static func list(_ cookies: [HTTPCookie], details: Details, page: URL?, applies: (URL) -> Bool,
                            now: Date = Date()) -> [HTTPCookie] {
        let target = details.url ?? (details.domain == nil ? page : nil)
        return cookies.filter { cookie in
            guard (cookie.expiresDate ?? .distantFuture) > now,
                  allows(host: cookie.domain, page: page, applies: applies) else { return false }
            if let name = details.name, cookie.name != name { return false }
            if let path = details.path, cookie.path != path { return false }
            if let target { return BrowserRequest.cookieHeader(for: target, from: [cookie], now: now) != nil }
            if let domain = details.domain {
                let own = bare(cookie.domain)
                return own == bare(domain) || own.hasSuffix("." + bare(domain))
            }
            return true
        }
    }

    /// The cookie `set` makes, or why not.
    public static func make(_ object: [String: Any], page: URL?, applies: (URL) -> Bool) -> Result<HTTPCookie, CookieError> {
        guard let url = (object["url"] as? String).flatMap(URL.init(string:)) ?? page, let host = url.host?.lowercased(),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return .failure(.init(L("GM_cookie.set: bad URL")))
        }
        guard let name = object["name"] as? String, !name.isEmpty, !name.contains(where: { ";=\r\n".contains($0) }) else {
            return .failure(.init(L("GM_cookie.set: bad name")))
        }
        let value = (object["value"] as? String) ?? ""
        guard !value.contains(where: { ";\r\n".contains($0) }) else { return .failure(.init(L("GM_cookie.set: bad value"))) }
        var domain = host
        if let given = (object["domain"] as? String)?.lowercased(), !given.isEmpty {
            // A domain cookie: the host or one of its parents.
            guard host == bare(given) || host.hasSuffix("." + bare(given)) else {
                return .failure(.init(L("GM_cookie.set: \(given) isn't a domain of \(host)")))
            }
            domain = "." + bare(given)
        }
        guard allows(host: domain, page: page, applies: applies) else {
            return .failure(.init(L("GM_cookie.set: the script can't set cookies for \(bare(domain))")))
        }
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain,
                                                        .path: (object["path"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/"]
        if object["secure"] as? Bool == true { properties[.secure] = "TRUE" }
        if object["httpOnly"] as? Bool == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let seconds = object["expirationDate"] as? Double { properties[.expires] = Date(timeIntervalSince1970: seconds) }
        #if canImport(Darwin)
        switch (object["sameSite"] as? String)?.lowercased() {
        case "lax": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
        case "strict": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
        default: break
        }
        #endif
        guard let cookie = HTTPCookie(properties: properties) else { return .failure(.init(L("GM_cookie.set: this cookie can't be made"))) }
        return .success(cookie)
    }

    /// The cookies `delete` removes: those of that name that go to `details.url` (else the page).
    public static func deleting(_ cookies: [HTTPCookie], details: Details, page: URL?, applies: (URL) -> Bool) -> [HTTPCookie] {
        guard let name = details.name else { return [] }
        var exact = details
        exact.domain = nil
        exact.path = nil
        exact.url = details.url ?? page
        return list(cookies, details: exact, page: page, applies: applies).filter { $0.name == name }
    }

    /// A cookie as Tampermonkey gives it (Chrome's `cookies.Cookie`).
    public static func object(_ cookie: HTTPCookie) -> [String: Any] {
        var out: [String: Any] = [
            "name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path,
            "hostOnly": !cookie.domain.hasPrefix("."), "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly,
            "session": cookie.expiresDate == nil, "sameSite": "no_restriction",
        ]
        #if canImport(Darwin) // Foundation elsewhere does not keep it.
        if cookie.sameSitePolicy == .sameSiteLax { out["sameSite"] = "lax" }
        if cookie.sameSitePolicy == .sameSiteStrict { out["sameSite"] = "strict" }
        #endif
        if let expires = cookie.expiresDate { out["expirationDate"] = expires.timeIntervalSince1970 }
        return out
    }

    public struct CookieError: Error, Equatable, Sendable {
        public let message: String
        init(_ message: String) { self.message = message }
    }

    private static func bare(_ domain: String) -> String {
        domain.lowercased().hasPrefix(".") ? String(domain.lowercased().dropFirst()) : domain.lowercased()
    }
}
