import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where the proxies here may connect (Indium: the app's firewall). Asked before each connection to a
/// server, with the name the client gave.
public protocol WebProxyGate: Sendable {
    /// The addresses to connect to, in order; nil to connect by name, as without a gate. Throws
    /// `WebProxyRefused` when there is no way. `uid`: the proxy's client (0 for the tunnel's).
    func addresses(for host: String, port: UInt16, uid: Int) async throws -> [String]?
}

/// The gate's no. The client gets a 403 with the message.
public struct WebProxyRefused: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }

    /// The page a browser shows, readable in light and dark.
    public var page: Data {
        let text = message.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        return Data("""
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">\
        <meta name="color-scheme" content="light dark"><title>403</title>\
        <body style="font:-apple-system-body;margin:3em 1.5em;text-align:center">\(text)</body>
        """.utf8)
    }
}

/// Why the device does not trust a server's certificate.
public enum WebProxyDistrust: Sendable {
    /// Nobody the device trusts vouches for it; often made by the device itself.
    case untrusted
    case expired, notYetValid, wrongHost, revoked
}

/// The local proxy web pages go through: it reads their HTTPS with certificates of its own (`Key`), and asks its handler about
/// each request and response. How it connects and ends TLS is the platform's; what is asked and said is the same everywhere.
public protocol LocalProxy: AnyObject, Sendable {
    /// Called once, when it stopped listening by itself.
    var failed: (@Sendable () -> Void)? { get set }
    func start() async throws
    func stop()
    func isListening() async -> Bool
    /// Where client `uid` finds it, and who it says it is.
    func address(uid: Int) -> (port: UInt16, user: String, password: String)
    /// The HttpOnly cookies of client `uid` stay in `vault`; nil: its pages get them, as without a proxy.
    func keepCookies(_ vault: WebProxyCookieVault?, for uid: Int, firstParty: Bool)
    /// Whether a certificate (DER) is one of its own.
    func isOwn(_ leaf: Data) -> Bool
    /// What went wrong between it and a server; the page only saw its connection close.
    func failure(for url: String) -> URLError.Code?
    /// Whether the site asked to be reached over HTTPS only.
    func requiresSecure(host: String) -> Bool
    /// The next request makes a new connection.
    func dropConnections(host: String, port: Int)
}

extension LocalProxy {
    public func keepCookies(_ vault: WebProxyCookieVault?, for uid: Int) { keepCookies(vault, for: uid, firstParty: false) }
}
