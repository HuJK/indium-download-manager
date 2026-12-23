import DMCore
import DMSniff
import Foundation

/// The firewall as the local proxies ask it: names first (L4), then the addresses a name has (L3).
/// With no rule about addresses the system connects by name, as before.
public struct FirewallGate: WebProxyGate {
    private let firewall: Firewall
    public init(_ firewall: Firewall = .shared) { self.firewall = firewall }

    public func addresses(for host: String, port: UInt16) async throws -> [String]? {
        do {
            switch firewall.screen(host: host, port: port) {
            case .allow: return nil
            case .refuse(let error): throw error
            case .byAddress: return try await firewall.resolve(host, port: port).map(\.description)
            }
        } catch let error as FirewallError {
            throw WebProxyRefused(error.localizedDescription)
        }
    }
}

/// `HTTPTransport` through the tunnel, which connects only to addresses the firewall allows.
public final class FirewallTunnelTransport: HTTPTransport, @unchecked Sendable {
    private let tunnel: WebProxyTunnel
    private let firewall: Firewall
    private let lock = NSLock()
    private var current: (key: String, transport: URLSessionTransport)?

    public init(firewall: Firewall = .shared) {
        self.firewall = firewall
        tunnel = WebProxyTunnel(gate: FirewallGate(firewall))
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        // A session does not send loopback names to a proxy.
        if let host = request.url.host?.lowercased(), host == "localhost" || host.hasSuffix(".localhost") {
            try await firewall.check(request.url)
        }
        let proxy = try await tunnel.configuration()
        let key = proxy.debugDescription
        let transport: URLSessionTransport = lock.withLock {
            if let current, current.key == key { return current.transport }
            let transport = URLSessionTransport { $0.proxyConfigurations = [proxy] }
            current = (key, transport)
            return transport
        }
        do {
            return try await transport.send(request)
        } catch {
            // The session only says that the proxy refused; the rules say why.
            try await firewall.check(request.url)
            throw error
        }
    }
}

extension Firewall {
    /// Before the system makes a connection by itself (a background download): runs `go` when the rules
    /// allow the URL, else `refuse` with the reason. At once, unless a name has to be resolved for it.
    @MainActor
    func beforeStart(_ url: URL, go: @escaping @MainActor () -> Void, wait: @MainActor () -> Void = {},
                     refuse: @escaping @MainActor (String) -> Void) {
        switch screen(url) {
        case .allow: go()
        case .refuse(let error): refuse(error.localizedDescription)
        case .byAddress:
            wait()
            Task { @MainActor in
                do { try await check(url) } catch { return refuse(error.localizedDescription) }
                go()
            }
        }
    }
}
