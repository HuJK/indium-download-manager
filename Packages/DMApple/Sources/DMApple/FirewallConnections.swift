import DMCore
import DMProxy
import DMSniff
import Foundation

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

/// `HTTPTransport` through a tunnel, which connects only to addresses the firewall and the request's own
/// rules allow. The tunnel only hears where to: requests under different rules get different tunnels.
public final class FirewallTunnelTransport: HTTPTransport, @unchecked Sendable {
    private final class Way: @unchecked Sendable {
        let tunnel: WebProxyTunnel
        var used = Date()
        var current: (key: String, transport: URLSessionTransport)?
        init(_ tunnel: WebProxyTunnel) { self.tunnel = tunnel }
    }

    private let firewall: Firewall
    private let lock = NSLock()
    private var ways: [NetworkPolicy?: Way] = [:]

    public init(firewall: Firewall = .shared) { self.firewall = firewall }

    private func way(_ policy: NetworkPolicy?) -> Way {
        lock.withLock {
            if let way = ways[policy] { way.used = Date(); return way }
            // One a plugin, or a task: the one not used for longest makes room.
            if ways.count >= 16, let oldest = ways.min(by: { $0.value.used < $1.value.used })?.key { ways[oldest] = nil }
            let way = Way(WebProxyTunnel(gate: FirewallGate(firewall) { _ in policy }))
            ways[policy] = way
            return way
        }
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        // A session does not send loopback names to a proxy.
        if let host = request.url.host?.lowercased(), host == "localhost" || host.hasSuffix(".localhost") {
            try await firewall.check(request.url, within: request.policy)
        }
        let way = way(request.policy)
        let proxy = try await way.tunnel.configuration()
        let key = proxy.debugDescription
        let transport: URLSessionTransport = lock.withLock {
            if let current = way.current, current.key == key { return current.transport }
            let transport = URLSessionTransport { $0.proxyConfigurations = [proxy] }
            way.current = (key, transport)
            return transport
        }
        do {
            return try await transport.send(request)
        } catch {
            // The session only says that the proxy refused; the rules say why.
            try await firewall.check(request.url, within: request.policy)
            throw error
        }
    }
}

extension Firewall {
    /// Before the system makes a connection by itself (a background download): runs `go` when the rules
    /// allow the URL, else `refuse` with the reason. At once, unless a name has to be resolved for it.
    @MainActor
    func beforeStart(_ url: URL, within policy: NetworkPolicy? = nil, go: @escaping @MainActor () -> Void, wait: @MainActor () -> Void = {},
                     refuse: @escaping @MainActor (String) -> Void) {
        switch screen(url, within: policy) {
        case .allow: go()
        case .refuse(let error): refuse(error.localizedDescription)
        case .byAddress:
            wait()
            Task { @MainActor in
                do { try await check(url, within: policy) } catch { return refuse(error.localizedDescription) }
                go()
            }
        }
    }
}
