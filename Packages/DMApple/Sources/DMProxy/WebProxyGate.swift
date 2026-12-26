import DMSniff
import Foundation
import Network

/// A CONNECT proxy on loopback that only carries connections (nothing is read: TLS stays between the
/// client and the server) and connects where the gate says. For the app's own URL sessions, which
/// resolve names themselves and do not say to which address they connect.
///
/// `localhost` and loopback addresses never go through a proxy: check those before asking.
public final class WebProxyTunnel: @unchecked Sendable {
    private let gate: any WebProxyGate
    private let credential = WebProxyCredential()
    private let queue = DispatchQueue(label: "indium.web-tunnel")
    // On `queue`.
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NetworkConnection] = [:]
    private let network: AppleProxyNetwork

    public init(gate: any WebProxyGate) {
        self.gate = gate
        network = AppleProxyNetwork(nil)
    }

    deinit {
        listener?.cancel()
        connections.values.forEach { $0.close() }
    }

    /// How a session reaches the tunnel, which listens from now on. The port changes when the system
    /// took a suspended app's sockets back: ask again before each use.
    public func configuration() async throws -> ProxyConfiguration {
        var configuration = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: try await port()))
        configuration.applyCredential(username: credential.user(uid: 0), password: credential.secret)
        configuration.allowFailover = false
        return configuration
    }

    private func port() async throws -> NWEndpoint.Port {
        if let current = queue.sync(execute: { listener }), let port = current.port {
            // Its socket can be gone without the listener noticing (see `WebProxyServer.isListening`).
            if await WebProxyServer.takesConnections(port.rawValue) { return port }
            current.cancel()
            queue.sync { if listener === current { listener = nil } }
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        let port = try await WebProxyServer.ready(listener, queue)
        return queue.sync {
            // Two at once: the first one stays.
            if let existing = self.listener?.port {
                listener.cancel()
                return existing
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard case .failed = state, let self, self.listener === listener else { return }
                self.listener = nil
            }
            self.listener = listener
            return NWEndpoint.Port(rawValue: port) ?? .any
        }
    }

    /// On `queue`.
    private func track(_ connection: NetworkConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.whenClosed { [weak self] in self?.queue.async { self?.connections[id] = nil } }
    }

    private func accept(_ new: NWConnection) {
        let connection = NetworkConnection(new)
        track(connection)
        Task { [weak self] in
            do {
                guard let self else { return connection.close() }
                try await connection.open(self.queue)
                try await self.serve(WebProxyStream(connection))
            } catch {
                connection.close()
            }
        }
    }

    private func serve(_ client: WebProxyStream) async throws {
        while let head = try await client.head() {
            guard credential.uid(authorization: head.field("Proxy-Authorization")) != nil else {
                client.write(WebProxyHead.response(status: 407, fields: [
                    .init("Proxy-Authenticate", "Basic realm=\"Indium\""), .init("Content-Length", "0"),
                ]).serialized)
                continue
            }
            guard head.method == "CONNECT", let authority = WebProxyAuthority(head.target, defaultPort: 443),
                  let port = UInt16(exactly: authority.port) else { break }
            do {
                let connection = try await WebProxyDial.open(authority.host, port: port, gate: gate, network: network)
                if let connection = connection as? NetworkConnection { queue.sync { track(connection) } }
                let upstream = WebProxyStream(connection)
                client.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
                WebProxyStream.pump(client, upstream)
                WebProxyStream.pump(upstream, client)
            } catch {
                client.writeThenClose(WebProxyHead.response(status: error is WebProxyRefused ? 403 : 502, fields: [
                    .init("Content-Length", "0"), .init("Connection", "close"),
                ]).serialized)
            }
            return
        }
        client.close()
    }
}
