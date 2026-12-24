import Foundation

/// How a connection is made, beyond what every HTTP client does (user decision 2026-12-23): `builtin/libcurl` can do
/// these, and it is what takes a request that asks for one. Whoever cannot do them refuses the request: going out
/// without the proxy that was asked for would be worse than failing.
public struct ConnectionOptions: Codable, Hashable, Sendable {
    /// An address like `socks5h://127.0.0.1:9050`, or `none`: straight, whatever the system's proxy is. Nil: as the system says.
    public var proxy: String?
    /// The browser whose TLS and HTTP/2 habits to take on: one of `fingerprints`, or a version of one (`chrome136`).
    public var fingerprint: String?
    /// Takes any certificate.
    public var skipVerify: Bool

    public init(proxy: String? = nil, fingerprint: String? = nil, skipVerify: Bool = false) {
        self.proxy = proxy
        self.fingerprint = fingerprint
        self.skipVerify = skipVerify
    }

    /// As a plugin writes them. Throws when the proxy is not one.
    public init(readingProxy proxy: String?, fingerprint: String?, skipVerify: Bool?) throws {
        self.init(proxy: try proxy.flatMap { $0.isEmpty ? nil : $0 }.map { text in
            guard let whole = Self.proxy(text) else { throw UserFacingError(L("\"\(text)\" isn't a proxy address")) }
            return whole
        }, fingerprint: fingerprint.flatMap { $0.isEmpty ? nil : $0 }, skipVerify: skipVerify ?? false)
    }

    public static let noProxy = "none"
    public static let fingerprints = ["chrome", "safari", "firefox", "edge"]

    public var isEmpty: Bool { proxy == nil && fingerprint == nil && !skipVerify }

    /// A proxy as it is kept: `none`, or a whole address. `host:port` is an HTTP proxy. SOCKS proxies look names up
    /// themselves (`socks5h`, `socks4a`): a name looked up here would tell everybody on the way what is being visited,
    /// and `.onion` names only exist there. Nil: not a proxy's address.
    public static func proxy(_ text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.lowercased() == noProxy { return noProxy }
        let schemes = ["http": "http", "https": "https", "socks4": "socks4a", "socks4a": "socks4a", "socks5": "socks5h", "socks5h": "socks5h"]
        guard var parts = URLComponents(string: line.contains("://") ? line : "http://" + line), let scheme = parts.scheme.flatMap({ schemes[$0.lowercased()] }),
              let host = parts.host, !host.isEmpty, ["", "/"].contains(parts.path), parts.query == nil, parts.fragment == nil else { return nil }
        parts.scheme = scheme
        parts.path = ""
        return parts.string
    }

    /// The host and port connections go to, when they go through a proxy.
    public var proxyEndpoint: (host: String, port: UInt16)? {
        guard let proxy, let url = URL(string: proxy), let host = url.host(percentEncoded: false) else { return nil }
        return (host, url.port.flatMap { UInt16(exactly: $0) } ?? 1080)
    }
}

/// `plain` for what every client does, `special` for requests with `ConnectionOptions`; without one those fail.
public struct ConnectionTransport: HTTPTransport {
    private let plain: any HTTPTransport
    private let special: (any HTTPTransport)?

    public init(plain: any HTTPTransport, special: (any HTTPTransport)?) {
        self.plain = plain
        self.special = special
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let connection = request.connection, !connection.isEmpty else { return try await plain.send(request) }
        guard let special else { throw HTTPTransportError(.other, L("This version has no libcurl, so it can't use a proxy, pose as a browser or skip certificate checks")) }
        return try await special.send(request)
    }
}
