import Foundation
import Network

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
    var page: Data {
        let text = message.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        return Data("""
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">\
        <meta name="color-scheme" content="light dark"><title>403</title>\
        <body style="font:-apple-system-body;margin:3em 1.5em;text-align:center">\(text)</body>
        """.utf8)
    }
}

enum WebProxyDial {
    /// Opens a connection to `host`, or to the addresses the gate gives for it, one after another.
    /// `track` keeps the connection for the owner to end; false when the owner has stopped.
    static func open(_ host: String, port: UInt16, parameters: NWParameters, gate: (any WebProxyGate)?, uid: Int = 0,
                     name: String? = nil, queue: DispatchQueue, track: (NWConnection) -> Bool) async throws -> WebProxyStream {
        // `name`: what the client asked, when `host` stands in for it (tests).
        let addresses = try await gate?.addresses(for: name ?? host, port: port, uid: uid)
        let targets = name != nil && name != host ? [host] : addresses ?? [host]
        if targets.count > 1, let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = 8
        }
        var failure: any Error = URLError(.cannotFindHost)
        for target in targets {
            let connection = NWConnection(host: NWEndpoint.Host(target), port: NWEndpoint.Port(rawValue: port) ?? .any, using: parameters)
            guard track(connection) else { throw CancellationError() }
            let stream = WebProxyStream(connection)
            do {
                try await stream.open(queue)
                return stream
            } catch {
                if error is CancellationError { throw error }
                failure = error
            }
        }
        throw failure
    }
}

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
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    public init(gate: any WebProxyGate) { self.gate = gate }

    deinit {
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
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

    private func track(_ connection: NWConnection) -> Bool {
        let id = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.queue.async { self?.connections[id] = nil }
            default: break
            }
        }
        connections[id] = connection
        return true
    }

    private func accept(_ connection: NWConnection) {
        _ = track(connection)
        let client = WebProxyStream(connection)
        Task { [weak self] in
            do {
                guard let self else { return client.close() }
                try await client.open(self.queue)
                try await self.serve(client)
            } catch {
                client.close()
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
                let upstream = try await WebProxyDial.open(authority.host, port: port, parameters: .tcp, gate: gate, queue: queue) { connection in
                    queue.sync { track(connection) }
                }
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
