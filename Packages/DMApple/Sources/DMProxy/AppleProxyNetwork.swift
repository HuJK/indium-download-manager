// SPDX-License-Identifier: GPL-2.0-or-later

import DMSniff
import Foundation
import Network
import Security

/// The proxy's connections and TLS with Network and Security.
public final class AppleProxyNetwork: WebProxyNetwork, @unchecked Sendable {
    /// Nil: it ends no TLS.
    public let key: WebProxyKey?
    private let queue = DispatchQueue(label: "andarium.web-proxy.network")
    // On `queue`.
    private var secureListener: NWListener?
    /// Connections to the TLS listener, by their loopback port, until it takes them.
    private var awaited: [UInt16: CheckedContinuation<any WebProxyLink, any Error>] = [:]

    public init(key: WebProxyKey?) { self.key = key }

    // MARK: Clients

    private final class Listener: WebProxyListener, @unchecked Sendable {
        let port: UInt16, ports: [UInt16]
        private let listeners: [NWListener]

        init(_ listeners: [NWListener], _ ports: [UInt16]) { (self.listeners, self.port, self.ports) = (listeners, ports[0], ports) }
        func stop() { listeners.forEach { $0.cancel() } }
    }

    public func listen(_ accept: @escaping @Sendable (any WebProxyLink) -> Void, failed: @escaping @Sendable () -> Void) async throws -> any WebProxyListener {
        let plain = NWParameters.tcp
        plain.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: plain)
        listener.newConnectionHandler = { [queue] in accept(AppleProxyLink($0, queue)) }

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        // The leaf for the host the client names.
        sec_protocol_options_set_challenge_block(options, { [key] metadata, complete in
            var host = "localhost"
            if #available(iOS 18.5, macOS 15.5, *) {
                if let name = sec_protocol_metadata_copy_server_name(metadata) {
                    host = String(cString: name)
                    free(UnsafeMutableRawPointer(mutating: name))
                }
            } else if let name = Self.serverName(metadata) {
                host = name
            }
            complete(key?.identity(host: host).flatMap { sec_identity_create($0) })
        }, queue)
        let secure = NWParameters(tls: tls, tcp: .init())
        secure.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let secureListener = try NWListener(using: secure)
        secureListener.newConnectionHandler = { [weak self] in self?.acceptSecure($0) }

        let ports = [try await WebProxyServer.ready(listener, queue), try await WebProxyServer.ready(secureListener, queue)]
        for started in [listener, secureListener] {
            started.stateUpdateHandler = { state in if case .failed = state { failed() } }
        }
        queue.sync { self.secureListener = secureListener }
        return Listener([listener, secureListener], ports)
    }

    /// The connection goes to the TLS listener, which ends TLS with the host's leaf.
    public func endTLS(of outer: WebProxyStream, host: String) async throws -> any WebProxyLink {
        guard let port = queue.sync(execute: { secureListener?.port }) else { throw URLError(.cannotConnectToHost) }
        let link = AppleProxyLink(NWConnection(host: "127.0.0.1", port: port, using: .tcp), queue)
        let inner = WebProxyStream(link: link)
        try await inner.open()
        guard case let .hostPort(_, local)? = link.connection.currentPath?.localEndpoint else {
            inner.close()
            throw URLError(.cannotConnectToHost)
        }
        return try await withCheckedThrowingContinuation { taken in
            queue.sync { awaited[local.rawValue] = taken }
            // It ended before the listener took it.
            link.ended = { [weak self] in self?.awaited.removeValue(forKey: local.rawValue)?.resume(throwing: URLError(.networkConnectionLost)) }
            WebProxyStream.pump(outer, inner)
            WebProxyStream.pump(inner, outer)
        }
    }

    private func acceptSecure(_ connection: NWConnection) {
        let link = AppleProxyLink(connection, queue)
        guard case let .hostPort(_, remote) = connection.endpoint else { return link.cancel() }
        Task {
            let result: Result<any WebProxyLink, any Error>
            do {
                try await link.open()
                result = .success(link)
            } catch { result = .failure(error) }
            guard let taken = self.queue.sync(execute: { self.awaited.removeValue(forKey: remote.rawValue) }) else { return link.cancel() }
            taken.resume(with: result)
        }
    }

    public func isOwn(_ leaf: Data) -> Bool { key?.carries(leaf) == true }

    // MARK: Servers

    public func link(to host: String, port: UInt16, tls: WebProxyTLS?, patience: Int?) -> any WebProxyLink {
        let parameters: NWParameters
        if let tls {
            let secure = NWProtocolTLS.Options()
            let options = secure.securityProtocolOptions
            sec_protocol_options_set_tls_server_name(options, tls.host)
            sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
            sec_protocol_options_set_verify_block(options, { _, secTrust, complete in
                let answer = Completion(complete)
                let trust = Trust(sec_trust_copy_ref(secTrust).takeRetainedValue())
                // Evaluation may wait on the network (revocation): off the proxy's queue.
                Trust.queue.async {
                    SecTrustEvaluateAsyncWithError(trust.trust, Trust.queue) { trust, trusted, failure in
                        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
                            return answer.call(trusted)
                        }
                        let der = SecCertificateCopyData(leaf) as Data
                        let problem = trusted ? nil : WebProxyDistrust(OSStatus(truncatingIfNeeded: failure.map { CFErrorGetCode($0) } ?? 0))
                        Task { answer.call(await tls.goesOn(der, problem)) }
                    }
                }
            }, queue)
            parameters = NWParameters(tls: secure, tcp: .init())
        } else {
            parameters = .tcp
        }
        if let patience, let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options { tcp.connectionTimeout = patience }
        return AppleProxyLink(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any, using: parameters), queue)
    }

    public func decoder(_ coding: String) -> (any WebProxyContentDecoding)? { WebProxyContentDecoder(coding) }

    public func failure(of error: any Error) -> URLError.Code {
        if let error = error as? URLError { return error.code }
        guard let error = error as? NWError else { return .cannotConnectToHost }
        switch error {
        case .dns: return .cannotFindHost
        case let .posix(code) where code == .ETIMEDOUT: return .timedOut
        case .tls: return .secureConnectionFailed
        default: return .cannotConnectToHost
        }
    }

    /// The server name the client sent, before iOS 18.5 (Indium runs on iOS 17).
    @available(iOS, deprecated: 18.5)
    @available(macOS, deprecated: 15.5)
    private static func serverName(_ metadata: sec_protocol_metadata_t) -> String? {
        sec_protocol_metadata_get_server_name(metadata).map { String(cString: $0) }
    }
}

final class AppleProxyLink: WebProxyLink, @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    /// Everything was read. For the one task that reads.
    private var isOver = false
    /// A connection that is cancelled before it starts never says anything: it is one or the other first.
    private let lock = NSLock()
    private var isCancelled = false
    /// Called on the queue once it is over.
    var ended: (() -> Void)? {
        didSet {
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.ended?()
                default: break
                }
            }
        }
    }

    init(_ connection: NWConnection, _ queue: DispatchQueue) { (self.connection, self.queue) = (connection, queue) }

    /// Starts the connection and waits until it is ready.
    func open() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            lock.lock()
            defer { lock.unlock() }
            if isCancelled { return done.resume(throwing: CancellationError()) }
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    done.resume()
                case let .failed(error), let .waiting(error):
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    done.resume(throwing: error)
                case .cancelled:
                    connection.stateUpdateHandler = nil
                    done.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            if connection.state == .setup { connection.start(queue: queue) }
        }
    }

    func receive() async throws -> Data? {
        if isOver { return nil }
        return try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data?, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, complete, error in
                // Its end can come with the last bytes; asked again after that, the connection may say it broke off.
                if complete, error == nil { self.isOver = true }
                if let data, !data.isEmpty { return done.resume(returning: data) }
                if let error { done.resume(throwing: error) } else { done.resume(returning: nil) }
            }
        }
    }

    func send(_ data: Data, _ taken: (@Sendable ((any Error)?) -> Void)?) {
        connection.send(content: data, completion: taken.map { taken in .contentProcessed { taken($0) } } ?? .idempotent)
    }

    func finish() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
    }

    func cancel() {
        lock.withLock {
            isCancelled = true
            connection.cancel()
        }
    }
}

extension WebProxyStream {
    convenience init(_ connection: NWConnection, _ queue: DispatchQueue = .global()) { self.init(link: AppleProxyLink(connection, queue)) }
}

extension WebProxyServer {
    public convenience init(key: WebProxyKey, credential: WebProxyCredential, handler: any WebProxyHandler, gate: (any WebProxyGate)? = nil) {
        self.init(network: AppleProxyNetwork(key: key), credential: credential, handler: handler, gate: gate)
    }

    /// The proxy configuration of the data store of Linux user `uid`: no
    /// direct connection when the proxy is gone.
    public func configuration(uid: Int) -> ProxyConfiguration {
        let (port, user, password) = address(uid: uid)
        var configuration = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any))
        configuration.applyCredential(username: user, password: password)
        configuration.allowFailover = false
        return configuration
    }

    static func ready(_ listener: NWListener, _ queue: DispatchQueue) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<UInt16, any Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    done.resume(returning: listener.port?.rawValue ?? 0)
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    done.resume(throwing: error)
                case .cancelled:
                    listener.stateUpdateHandler = nil
                    done.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }
}

/// A server's trust on its way to evaluation, which runs on `queue`.
private struct Trust: @unchecked Sendable {
    static let queue = DispatchQueue(label: "andarium.web-proxy.trust", attributes: .concurrent)
    let trust: SecTrust

    init(_ trust: SecTrust) {
        self.trust = trust
    }
}

/// A TLS verify block's completion, called once from a task.
private final class Completion: @unchecked Sendable {
    private let complete: sec_protocol_verify_complete_t

    init(_ complete: @escaping sec_protocol_verify_complete_t) {
        self.complete = complete
    }

    func call(_ trusted: Bool) { complete(trusted) }
}

extension WebProxyDistrust {
    /// From a trust evaluation (`SecTrustEvaluateWithError`).
    init(_ status: OSStatus) {
        switch status {
        case errSecCertificateExpired: self = .expired
        case errSecCertificateNotValidYet: self = .notYetValid
        case errSecHostNameMismatch: self = .wrongHost
        case errSecCertificateRevoked: self = .revoked
        default: self = .untrusted
        }
    }
}
