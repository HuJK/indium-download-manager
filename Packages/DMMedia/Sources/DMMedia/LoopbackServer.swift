import Foundation
import Network

/// Gives files to the system's player over loopback: it takes the pieces of a stream from an address only. Nobody else
/// knows the word every path begins with.
final class LoopbackServer: @unchecked Sendable {
    struct Answer: Sendable {
        var status = 200
        var type = "application/octet-stream"
        var body = Data()
        /// The body of a segment that is not there yet (nil: it does not come).
        var later: (@Sendable () async -> Data?)?
    }

    /// Sent every second until a segment is there: the system's player gives one up that is silent for a few seconds.
    /// An empty box; nobody reads it.
    private static let patience = Data([0, 0, 0, 8]) + Data("free".utf8)

    let word = (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 36) }.joined()
    private let answer: @Sendable (String) async -> Answer
    private let queue = DispatchQueue(label: "indium.player-server")
    // On `queue`.
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    /// - Parameter answer: asked with the path after the word.
    init(_ answer: @escaping @Sendable (String) async -> Answer) { self.answer = answer }

    /// The address everything is under.
    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        let port: UInt16 = try await withCheckedThrowingContinuation { done in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: done.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): done.resume(throwing: error)
                case .cancelled: done.resume(throwing: CancellationError())
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: queue)
        }
        queue.sync { self.listener = listener }
        return URL(string: "http://127.0.0.1:\(port)/\(word)/")!
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            connections.values.forEach { $0.cancel() }
            connections = [:]
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections[id] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ before: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { [weak self] data, _, ended, error in
            guard let self else { return connection.cancel() }
            let text = before + (data ?? Data())
            if let end = text.range(of: Data("\r\n\r\n".utf8)) {
                return self.respond(to: String(decoding: text[..<end.lowerBound], as: UTF8.self), connection, Data(text[end.upperBound...]))
            }
            if ended || error != nil || text.count > 32 << 10 { return connection.cancel() }
            self.read(connection, text)
        }
    }

    private func respond(to head: String, _ connection: NWConnection, _ rest: Data) {
        let words = head.prefix { $0 != "\r\n" && $0 != "\r" }.split(separator: " "), prefix = "/" + word + "/"
        guard words.count == 3, ["GET", "HEAD"].contains(words[0]), words[1].hasPrefix(prefix) else { return connection.cancel() }
        let path = String(words[1].dropFirst(prefix.count).prefix { $0 != "?" }), withBody = words[0] == "GET"
        Task { [weak self, answer] in
            let answer = await answer(path)
            if let later = answer.later {
                guard withBody, let self else { return connection.cancel() }
                return await self.send(later, of: answer.type, connection, rest)
            }
            let head = "HTTP/1.1 \(answer.status) \(answer.status == 200 ? "OK" : "Error")\r\nContent-Type: \(answer.type)\r\nContent-Length: \(answer.body.count)\r\nCache-Control: no-store\r\n\r\n"
            connection.send(content: Data(head.utf8) + (withBody ? answer.body : Data()), completion: .contentProcessed { error in
                guard error == nil, let self else { return connection.cancel() }
                self.read(connection, rest)
            })
        }
    }

    private func send(_ later: @escaping @Sendable () async -> Data?, of type: String, _ connection: NWConnection, _ rest: Data) async {
        func give(_ data: Data) async -> Bool {
            await withCheckedContinuation { done in connection.send(content: data, completion: .contentProcessed { done.resume(returning: $0 == nil) }) }
        }
        func chunk(_ data: Data) -> Data { Data((String(data.count, radix: 16) + "\r\n").utf8) + data + Data("\r\n".utf8) }
        guard await give(Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nTransfer-Encoding: chunked\r\nCache-Control: no-store\r\n\r\n".utf8) + chunk(Self.patience)) else { return connection.cancel() }
        let coming = Task { await later() }
        let waiting = Task {
            while true {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                // The player went elsewhere.
                guard await give(chunk(Self.patience)) else { return coming.cancel() }
            }
        }
        let body = await coming.value
        waiting.cancel()
        _ = await waiting.result
        guard let body, await give(chunk(body) + Data("0\r\n\r\n".utf8)) else { return connection.cancel() }
        read(connection, rest)
    }
}
