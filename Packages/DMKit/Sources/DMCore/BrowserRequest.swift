import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Builds a replayable request from what a browser saw: the page's cookies, User-Agent and Referer.
/// Used by the built-in browser plugin to hand logged-in downloads (e.g. Google Drive) to URLSession.
public enum BrowserRequest {
    /// Only plain GETs over http(s) can be replayed by URLSession; everything else stays in WebKit.
    public static func canReplay(_ request: URLRequest?) -> Bool {
        guard let request, let scheme = request.url?.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && (request.httpMethod ?? "GET").uppercased() == "GET"
    }

    public static func makeRequest(url: URL, referer: URL?, userAgent: String?, cookies: [HTTPCookie]) -> TaskRequest {
        var headers: [String: String] = [:]
        if let cookie = cookieHeader(for: url, from: cookies) { headers["Cookie"] = cookie }
        if let userAgent { headers["User-Agent"] = userAgent }
        if let referer = referer.flatMap(refererValue) { headers["Referer"] = referer }
        return TaskRequest(url: url, headers: headers)
    }

    /// What a browser sends as Referer for this page: http(s) only, without the fragment or a user
    /// name and password (Fetch, "strip url for use as a referrer").
    public static func refererValue(_ page: URL) -> String? {
        guard ["http", "https"].contains(page.scheme?.lowercased() ?? ""),
              var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return nil }
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.url?.absoluteString
    }

    /// RFC 6265 matching: domain, path, Secure and expiry. Longer paths first.
    public static func cookieHeader(for url: URL, from cookies: [HTTPCookie], now: Date = Date()) -> String? {
        let matching = Self.cookies(for: url, from: cookies, now: now)
        return matching.isEmpty ? nil : matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// Those a browser would send there.
    public static func cookies(for url: URL, from cookies: [HTTPCookie], now: Date = Date()) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let secure = url.scheme?.lowercased() == "https"
        return cookies.filter { cookie in
            let domainOK = domainMatches(host: host, cookieDomain: cookie.domain)
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathOK = path == cookiePath || cookiePath == "/" ||
                path.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
            let secureOK = !cookie.isSecure || secure
            let alive = cookie.expiresDate.map { $0 > now } ?? true
            return domainOK && pathOK && secureOK && alive
        }
        .sorted { $0.path.count > $1.path.count }
    }

    /// RFC 6265 domain matching: a host-only cookie ("example.com") goes to that host only; a domain
    /// cookie (".example.com") to it and its subdomains.
    public static func domainMatches(host: String, cookieDomain: String) -> Bool {
        let host = host.lowercased()
        var domain = cookieDomain.lowercased()
        let hostOnly = !domain.hasPrefix(".")
        if !hostOnly { domain.removeFirst() }
        return hostOnly ? host == domain : (host == domain || host.hasSuffix("." + domain))
    }
}
