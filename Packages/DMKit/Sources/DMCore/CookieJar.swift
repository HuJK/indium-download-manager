import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A plugin's login data (plan section 9): its website data's cookies. The app's jar is the plugin's
/// WebKit cookie store; tests use `MemoryCookieJar`. Plugin code never sees the values in `managed`
/// mode: the app attaches them to requests and keeps what responses set.
public protocol CookieJar: AnyObject, Sendable {
    func allCookies() async -> [HTTPCookie]
    func setCookie(_ cookie: HTTPCookie) async
    func deleteCookie(_ cookie: HTTPCookie) async
}

extension CookieJar {
    /// The `Cookie` header a browser would send to this URL, if any.
    public func cookieHeader(for url: URL) async -> String? {
        BrowserRequest.cookieHeader(for: url, from: await allCookies())
    }

    /// Keeps the cookies a response set.
    public func store(responseHeaders: [(String, String)], from url: URL) async {
        var fields: [String: String] = [:]
        for (name, value) in responseHeaders where name.lowercased() == "set-cookie" {
            // HTTPCookie reads several Set-Cookie headers joined by commas.
            fields["Set-Cookie"] = fields["Set-Cookie"].map { $0 + ", " + value } ?? value
        }
        guard !fields.isEmpty else { return }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            await setCookie(cookie)
        }
    }

    /// `jar.has(host, name)`: whether a cookie of that name is sent to the host (not expired, not empty).
    public func has(host: String, name: String, now: Date = Date()) async -> Bool {
        guard let url = URL(string: "https://\(host)/") else { return false }
        return await allCookies().contains { cookie in
            guard cookie.name == name, !cookie.value.isEmpty, BrowserRequest.domainMatches(host: url.host ?? host, cookieDomain: cookie.domain)
            else { return false }
            return cookie.expiresDate.map { $0 > now } ?? true
        }
    }

    public func removeAll() async {
        for cookie in await allCookies() { await deleteCookie(cookie) }
    }
}

/// An in-memory jar (tests, and platforms without a WebKit store).
public final class MemoryCookieJar: CookieJar, @unchecked Sendable {
    private let lock = NSLock()
    private var cookies: [HTTPCookie] = []

    public init(_ cookies: [HTTPCookie] = []) { self.cookies = cookies }

    public func allCookies() async -> [HTTPCookie] { lock.withLock { cookies } }

    public func setCookie(_ cookie: HTTPCookie) async {
        lock.withLock {
            cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            cookies.append(cookie)
        }
    }

    public func deleteCookie(_ cookie: HTTPCookie) async {
        lock.withLock { cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path } }
    }
}

/// `jar.save(name)` / `load` / `list`: whole sign-in states kept by the app (switching accounts).
/// Saved in the plugin's state folder; the plugin only ever gets the names.
public struct CookieSnapshots: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    struct Stored: Codable {
        var name: String
        var value: String
        var domain: String
        var path: String
        var expires: Date?
        var secure: Bool
        var httpOnly: Bool
        var sameSite: String?

        init(_ cookie: HTTPCookie) {
            name = cookie.name
            value = cookie.value
            domain = cookie.domain
            path = cookie.path
            expires = cookie.expiresDate
            secure = cookie.isSecure
            httpOnly = cookie.isHTTPOnly
            sameSite = cookie.sameSite
        }

        var cookie: HTTPCookie? {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
            if let expires { properties[.expires] = expires }
            if secure { properties[.secure] = "TRUE" }
            if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let sameSite { properties[HTTPCookie.sameSiteKey] = sameSite }
            return HTTPCookie(properties: properties)
        }
    }

    private func file(_ name: String) throws -> URL {
        let safe = FileNames.sanitize(name, fallback: "")
        guard !safe.isEmpty, safe == name, name.count <= 64 else { throw UserFacingError(L("This login name can't be used: \(name)")) }
        return directory.appendingPathComponent(safe + ".json")
    }

    public func save(_ name: String, from jar: CookieJar) async throws {
        let stored = await jar.allCookies().map(Stored.init)
        // (The folder it is in is the plug-in's: gone with it, it stays gone.)
        if !FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        try JSONEncoder().encode(stored).write(whole: try file(name))
    }

    /// Replaces every cookie in the jar with the saved ones.
    public func load(_ name: String, into jar: CookieJar) async throws {
        let url = try file(name)
        guard let data = try? Data(contentsOf: url) else { throw UserFacingError(L("There is no login called \"\(name)\"")) }
        let stored = try JSONDecoder().decode([Stored].self, from: data)
        await jar.removeAll()
        for cookie in stored.compactMap(\.cookie) { await jar.setCookie(cookie) }
    }

    public func list() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }

    public func remove(_ name: String) throws {
        try? FileManager.default.removeItem(at: try file(name))
    }
}

extension HTTPCookie {
    static let sameSiteName = "SameSite"
    public static var sameSiteKey: HTTPCookiePropertyKey { HTTPCookiePropertyKey(sameSiteName) }

    /// `strict` or `lax`, or nil. Foundation outside Apple's systems does not keep it.
    public var sameSite: String? { (properties?[Self.sameSiteKey] as? String)?.lowercased() }
}
