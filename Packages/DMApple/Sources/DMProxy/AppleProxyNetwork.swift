// SPDX-License-Identifier: GPL-2.0-or-later

import DMSniff
import Foundation
import Network
import Security

extension WebProxyServer {
    /// The proxy on Apple's Network framework.
    public convenience init(key: WebProxyKey, credential: WebProxyCredential, handler: any WebProxyHandler, gate: (any WebProxyGate)? = nil) {
        self.init(network: AppleProxyNetwork(key), credential: credential, handler: handler, gate: gate)
    }

    /// The proxy configuration of the data store of Linux user `uid`: no
    /// direct connection when the proxy is gone.
    public func configuration(uid: Int) -> ProxyConfiguration {
        var configuration = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any))
        configuration.applyCredential(username: credential.user(uid: uid), password: credential.secret)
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

    /// Whether something listens on a loopback port.
    static func takesConnections(_ port: UInt16) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port), port != .any else { return false }
        let connection = NetworkConnection(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await connection.open(.global())) != nil }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            // Also ends an `open` that is still waiting.
            connection.close()
            return first
        }
    }
}

final class AppleProxyNetwork: WebProxyNetwork, @unchecked Sendable {
    /// Nil: it only connects.
    private let key: WebProxyKey?
    /// Ends TLS: it can only do so for connections it accepted itself, so a tunnel is led to it over loopback.
    private let secure: SecureListener

    init(_ key: WebProxyKey?) {
        self.key = key
        secure = SecureListener(key)
    }

    private final class Listener: WebProxyListener, @unchecked Sendable {
        let listener: NWListener, secure: SecureListener, port: UInt16
        init(_ listener: NWListener, _ secure: SecureListener, port: UInt16) { (self.listener, self.secure, self.port) = (listener, secure, port) }

        func isListening() async -> Bool {
            for port in [port, secure.port] where await !WebProxyServer.takesConnections(port) { return false }
            return true
        }

        func cancel() {
            listener.cancel()
            secure.cancel()
        }
    }

    func listen(_ queue: DispatchQueue, accept: @escaping @Sendable (any WebProxyConnection) -> Void, failed: @escaping @Sendable () -> Void) async throws -> any WebProxyListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { new in
            let connection = NetworkConnection(new)
            Task {
                guard (try? await connection.open(queue)) != nil else { return connection.close() }
                queue.async { accept(connection) }
            }
        }
        let port = try await WebProxyServer.ready(listener, queue)
        try await secure.start(queue)
        for started in [listener, secure.listener!] {
            started.stateUpdateHandler = { state in
                if case .failed = state { failed() }
            }
        }
        return Listener(listener, secure, port: port)
    }

    func serve(_ connection: any WebProxyConnection, beginning: Data) async throws -> any WebProxyConnection {
        try await secure.serve(connection, beginning: beginning)
    }

    func connect(_ host: String, port: UInt16, seconds: Int?, secure: (name: String, judge: WebProxyJudge)?) async throws -> any WebProxyConnection {
        let tcp = NWProtocolTCP.Options()
        if let seconds { tcp.connectionTimeout = seconds }
        let tls = secure.map { Self.client($0.name, $0.judge) }
        let connection = NetworkConnection(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any, using: NWParameters(tls: tls, tcp: tcp)))
        try await connection.open(DispatchQueue(label: "indium.web-proxy.server"))
        return connection
    }

    private static func client(_ name: String, _ judge: @escaping WebProxyJudge) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(options, name)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        sec_protocol_options_set_verify_block(options, { _, secTrust, complete in
            let answer = Completion(complete)
            let trust = Trust(sec_trust_copy_ref(secTrust).takeRetainedValue())
            // Evaluation may wait on the network (revocation): on a queue of its own.
            Trust.queue.async {
                SecTrustEvaluateAsyncWithError(trust.trust, Trust.queue) { trust, trusted, failure in
                    let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first.map { SecCertificateCopyData($0) as Data }
                    let why = trusted ? nil : WebProxyDistrust(OSStatus(truncatingIfNeeded: failure.map { CFErrorGetCode($0) } ?? 0))
                    Task { answer.call(await judge(leaf, why)) }
                }
            }
        }, Trust.queue)
        return tls
    }

    func isOwn(_ leaf: Data) -> Bool { key?.carries(leaf) ?? false }

    func failure(of error: any Error) -> URLError.Code {
        guard let error = error as? NWError else { return .cannotConnectToHost }
        switch error {
        case .dns: return .cannotFindHost
        case let .posix(code) where code == .ETIMEDOUT: return .timedOut
        case .tls: return .secureConnectionFailed
        default: return .cannotConnectToHost
        }
    }

    func decoder(_ coding: String) -> (any WebProxyDecoder)? { WebProxyContentDecoder(coding) }
}

/// The listener that ends TLS with the host's leaf.
private final class SecureListener: @unchecked Sendable {
    private let key: WebProxyKey?
    private var queue: DispatchQueue!
    private(set) var listener: NWListener?
    private(set) var port: UInt16 = 0
    /// On `queue`: those led here, by their loopback port, until it takes them.
    private var waiting: [UInt16: CheckedContinuation<NetworkConnection, any Error>] = [:]
    /// ... and those that came before anybody waited.
    private var early: [UInt16: NetworkConnection] = [:]

    init(_ key: WebProxyKey?) { self.key = key }

    func start(_ queue: DispatchQueue) async throws {
        self.queue = queue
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
        let parameters = NWParameters(tls: tls, tcp: .init())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] new in
            let connection = NetworkConnection(new)
            Task {
                guard let self, case let .hostPort(_, remote) = new.endpoint else { return connection.close() }
                let result: Result<NetworkConnection, any Error>
                do {
                    try await connection.open(queue)
                    result = .success(connection)
                } catch {
                    connection.close()
                    result = .failure(error)
                }
                queue.async {
                    if let waiting = self.waiting.removeValue(forKey: remote.rawValue) { waiting.resume(with: result) } else if case .success = result { self.early[remote.rawValue] = connection }
                }
            }
        }
        port = try await WebProxyServer.ready(listener, queue)
        self.listener = listener
    }

    /// Leads a tunnel here, and gives back what is inside of its TLS.
    func serve(_ outer: any WebProxyConnection, beginning: Data) async throws -> any WebProxyConnection {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp), inner = NetworkConnection(connection)
        try await inner.open(queue)
        guard case let .hostPort(_, local)? = connection.currentPath?.localEndpoint else {
            inner.close()
            throw URLError(.cannotConnectToHost)
        }
        // The tunnel ends before TLS was done: so does the waiting.
        inner.whenClosed { [weak self] in self?.queue.async { self?.waiting.removeValue(forKey: local.rawValue)?.resume(throwing: URLError(.networkConnectionLost)) } }
        return try await withCheckedThrowingContinuation { (done: CheckedContinuation<NetworkConnection, any Error>) in
            queue.async {
                if let here = self.early.removeValue(forKey: local.rawValue) { done.resume(returning: here) } else { self.waiting[local.rawValue] = done }
                let from = WebProxyStream(outer), to = WebProxyStream(inner)
                from.buffer = beginning
                WebProxyStream.pump(from, to)
                WebProxyStream.pump(to, from)
            }
        }
    }

    func cancel() {
        listener?.cancel()
        queue?.async {
            self.waiting.values.forEach { $0.resume(throwing: CancellationError()) }
            self.waiting.removeAll()
            self.early.values.forEach { $0.close() }
            self.early.removeAll()
        }
    }

    /// The server name the client sent, before iOS 18.5 (Indium runs on iOS 17).
    @available(iOS, deprecated: 18.5)
    @available(macOS, deprecated: 15.5)
    private static func serverName(_ metadata: sec_protocol_metadata_t) -> String? {
        sec_protocol_metadata_get_server_name(metadata).map { String(cString: $0) }
    }
}

/// An NWConnection as the proxy uses it.
final class NetworkConnection: WebProxyConnection, @unchecked Sendable {
    let connection: NWConnection
    private let lock = NSLock()
    private var isClosed = false
    private var hears: [@Sendable () -> Void] = []

    init(_ connection: NWConnection) { self.connection = connection }

    /// Starts the connection and waits until it is ready.
    func open(_ queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.stateUpdateHandler = { [weak self, connection] state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = { [weak self, weak connection] state in
                        switch state {
                        case .failed, .cancelled:
                            connection?.stateUpdateHandler = nil
                            self?.ended()
                        default: break
                        }
                    }
                    done.resume()
                case let .failed(error), let .waiting(error):
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    self?.ended()
                    done.resume(throwing: error)
                case .cancelled:
                    connection.stateUpdateHandler = nil
                    self?.ended()
                    done.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func ended() {
        let all = lock.withLock { () -> [@Sendable () -> Void] in
            isClosed = true
            defer { hears = [] }
            return hears
        }
        all.forEach { $0() }
    }

    func whenClosed(_ heard: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in
            if !isClosed { hears.append(heard) }
            return isClosed
        }
        if now { heard() }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, _, error in
                if let data, !data.isEmpty { return done.resume(returning: data) }
                if let error { done.resume(throwing: error) } else { done.resume(returning: Data()) }
            }
        }
    }

    func write(_ data: Data) { connection.send(content: data, completion: .idempotent) }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    func finish() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [connection] _ in connection.cancel() })
    }

    func close() { connection.cancel() }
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
