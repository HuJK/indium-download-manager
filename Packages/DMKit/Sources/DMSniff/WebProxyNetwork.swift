import DMCore
import Foundation

// What the local proxy needs of a platform: connections, TLS on both sides of itself, and the codings of a body.

/// A connection that is open: bytes in order, both ways.
public protocol WebProxyConnection: AnyObject, Sendable {
    /// What arrives next, once something does; empty: the other side has ended it. One caller at a time.
    func receive() async throws -> Data
    /// Sends it after what was written before, and does not wait.
    func write(_ data: Data)
    /// Sends it, and waits until the connection took it.
    func send(_ data: Data) async throws
    /// Closes it once all that was written is out.
    func finish()
    func close()
    /// Told once, when it is closed or broken; at once, if it is.
    func whenClosed(_ heard: @escaping @Sendable () -> Void)
}

public protocol WebProxyListener: AnyObject, Sendable {
    var port: UInt16 { get }
    /// Whether it still takes connections: a system may take its socket back without a word.
    func isListening() async -> Bool
    func cancel()
}

/// Whether to go on with a server: its certificate (DER), and why the device does not trust it; nil: it does.
public typealias WebProxyJudge = @Sendable (_ leaf: Data?, _ distrust: WebProxyDistrust?) async -> Bool

public protocol WebProxyNetwork: Sendable {
    /// Listens on loopback, on a port the system picks.
    /// - Parameters:
    ///   - accept: on `queue`, for each connection.
    ///   - failed: on `queue`, when it stopped by itself.
    func listen(_ queue: DispatchQueue, accept: @escaping @Sendable (any WebProxyConnection) -> Void, failed: @escaping @Sendable () -> Void) async throws -> any WebProxyListener
    /// Ends the TLS a client begins on a connection, with a certificate of the proxy's own for the host it names.
    /// - Parameter beginning: what was read of it already.
    func serve(_ connection: any WebProxyConnection, beginning: Data) async throws -> any WebProxyConnection
    /// - Parameters:
    ///   - host: a name or an address.
    ///   - seconds: how long to try; nil: as long as the system does.
    ///   - secure: TLS with this name; the judge is asked before anything is sent.
    func connect(_ host: String, port: UInt16, seconds: Int?, secure: (name: String, judge: WebProxyJudge)?) async throws -> any WebProxyConnection
    /// Whether a certificate (DER) is one of its own (`serve`).
    func isOwn(_ leaf: Data) -> Bool
    /// What an error of `connect` is to a browser.
    func failure(of error: any Error) -> URLError.Code
    /// Undoes one content coding (`WebProxyContentCoding.decodable`).
    func decoder(_ coding: String) -> (any WebProxyDecoder)?
}

/// Undoes a content coding as the body arrives.
public protocol WebProxyDecoder: AnyObject {
    /// The decoded bytes of the next part of the body. Throws `WebProxyCorrupt`.
    func feed(_ data: Data) throws -> Data
    /// The rest, once the body ended.
    func finish() throws -> Data
}

/// The body is not what its coding says.
public struct WebProxyCorrupt: Error { public init() {} }

public enum WebProxyDial {
    /// Opens a connection to `host`, or to the addresses the gate gives for it, one after another.
    /// - Parameter name: what the client asked, when `host` stands in for it (tests).
    public static func open(_ host: String, port: UInt16, name: String? = nil, uid: Int = 0, gate: (any WebProxyGate)?, network: any WebProxyNetwork,
                            judge: WebProxyJudge? = nil) async throws -> any WebProxyConnection {
        let name = name ?? host, addresses = try await gate?.addresses(for: name, port: port, uid: uid)
        let targets = name != host ? [host] : addresses ?? [host]
        var failure: any Error = URLError(.cannotFindHost)
        for target in targets {
            do {
                return try await network.connect(target, port: port, seconds: targets.count > 1 ? 8 : nil, secure: judge.map { (name, $0) })
            } catch {
                if error is CancellationError { throw error }
                failure = error
            }
        }
        throw failure
    }
}

/// The firewall as the local proxies ask it: names first (L4), then the addresses a name has (L3).
/// With no rule about addresses the system connects by name, as before.
public struct FirewallGate: WebProxyGate {
    private let firewall: Firewall
    private let policy: @Sendable (Int) -> NetworkPolicy?

    /// - Parameter policy: the rules of whoever a client of the proxy (its uid) is, besides the app's own.
    public init(_ firewall: Firewall = .shared, policy: @escaping @Sendable (Int) -> NetworkPolicy? = { _ in nil }) {
        self.firewall = firewall
        self.policy = policy
    }

    public func addresses(for host: String, port: UInt16, uid: Int) async throws -> [String]? {
        let policy = policy(uid)
        do {
            switch firewall.screen(host: host, port: port, within: policy) {
            case .allow: return nil
            case .refuse(let error): throw error
            case .byAddress: return try await firewall.resolve(host, port: port, within: policy).map(\.description)
            }
        } catch let error as FirewallError {
            throw WebProxyRefused(error.localizedDescription)
        }
    }
}
