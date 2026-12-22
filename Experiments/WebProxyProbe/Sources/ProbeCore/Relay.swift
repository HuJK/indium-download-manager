import Foundation
import Network

/// One connection a client made to the proxy, as seen from in front of it.
public struct TunnelRecord: Codable, Sendable {
    /// The target of the client's CONNECT.
    public var authority: String
    /// Seconds since the case began.
    public var opened: Double
    public var closed: Double?
    /// Which end closed first: "client" or "proxy".
    public var closedBy: String?
    /// How often the proxy asked for its credential.
    public var refusals: Int
    public var established: Bool
    /// Bytes inside the tunnel (TLS records), client to proxy and back.
    public var up: Int
    public var down: Int
}

/// The time since the current case began.
final class CaseClock: @unchecked Sendable {
    private let lock = NSLock()
    private var origin = Date()

    func restart() { lock.withLock { origin = Date() } }
    var now: Double { lock.withLock { (Date().timeIntervalSince(origin) * 100).rounded() / 100 } }
}

/// A plain TCP relay in front of the proxy that counts what goes through each connection. It reads
/// only the CONNECT exchange, which is in the clear; the proxy's own code stays as it is.
final class Relay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "probe.relay")
    private let listener: NWListener
    private let target: UInt16
    private let clock: CaseClock
    private var records: [Int: TunnelRecord] = [:]
    private var next = 0
    private(set) var port: UInt16 = 0

    init(target: UInt16, clock: CaseClock) throws {
        self.target = target
        self.clock = clock
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    self?.port = self?.listener.port?.rawValue ?? 0
                    done.resume()
                case let .failed(error):
                    resumed = true
                    done.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    func configuration(user: String, secret: String) -> ProxyConfiguration {
        var configuration = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any))
        configuration.applyCredential(username: user, password: secret)
        configuration.allowFailover = false
        return configuration
    }

    /// The connections since the last call, oldest first.
    func take() -> [TunnelRecord] {
        queue.sync {
            defer { records.removeAll() }
            return records.sorted { $0.key < $1.key }.map(\.value)
        }
    }

    private func accept(_ client: NWConnection) {
        let id = next
        next += 1
        records[id] = TunnelRecord(authority: "?", opened: clock.now, closed: nil, closedBy: nil, refusals: 0,
                                   established: false, up: 0, down: 0)
        let proxy = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: target) ?? .any, using: .tcp)
        client.start(queue: queue)
        proxy.start(queue: queue)
        pump(from: client, to: proxy, id: id, upward: true)
        pump(from: proxy, to: client, id: id, upward: false)
    }

    private func pump(from source: NWConnection, to sink: NWConnection, id: Int, upward: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.note(data, id: id, upward: upward)
                sink.send(content: data, completion: .contentProcessed { _ in })
            }
            if complete || error != nil {
                if self.records[id]?.closed == nil {
                    self.records[id]?.closed = self.clock.now
                    self.records[id]?.closedBy = upward ? "client" : "proxy"
                }
                sink.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    sink.cancel()
                })
                source.cancel()
                return
            }
            self.pump(from: source, to: sink, id: id, upward: upward)
        }
    }

    private func note(_ data: Data, id: Int, upward: Bool) {
        guard var record = records[id] else { return }
        defer { records[id] = record }
        if record.established {
            if upward { record.up += data.count } else { record.down += data.count }
            return
        }
        let text = String(decoding: data.prefix(256), as: UTF8.self)
        if upward {
            if text.hasPrefix("CONNECT "), let target = text.split(separator: " ").dropFirst().first {
                record.authority = String(target)
            }
        } else if text.hasPrefix("HTTP/1.1 407") {
            record.refusals += 1
        } else if text.hasPrefix("HTTP/1.1 200") {
            record.established = true
        }
    }
}
