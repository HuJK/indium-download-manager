import Foundation
import Network

/// A local HTTP server standing in for a download site: one slow file, with and without support
/// for resuming, and a record of every request it got.
final class Origin: @unchecked Sendable {
    struct Hit: Codable, Sendable {
        var method: String
        var path: String
        var range: String?
        var ifRange: String?
        var bodyBytes: Int
        var body: String
    }

    static let size = 6 * 1024 * 1024
    static let content = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 % 251) })

    private let queue = DispatchQueue(label: "probe.origin")
    private var listener: NWListener?
    private var hits: [Hit] = []
    private(set) var port: UInt16 = 0

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, buffer: Data())
        }
        self.listener = listener
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready: resumed = true; ready.resume()
                case .failed(let error): resumed = true; ready.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        port = listener.port?.rawValue ?? 0
    }

    func stop() { listener?.cancel() }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    /// The requests since the last call.
    func take() -> [Hit] {
        queue.sync {
            defer { hits.removeAll() }
            return hits
        }
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || error != nil { connection.cancel() } else { self.read(connection, buffer: buffer) }
                return
            }
            let lines = (String(data: buffer[..<end.lowerBound], encoding: .utf8) ?? "").components(separatedBy: "\r\n")
            var fields: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let length = Int(fields["content-length"] ?? "") ?? 0
            let body = buffer[end.upperBound...]
            if body.count < length, !complete, error == nil {
                self.read(connection, buffer: buffer)
                return
            }
            let parts = (lines.first ?? "").split(separator: " ").map(String.init)
            let method = parts.first ?? "", target = parts.count > 1 ? parts[1] : "/"
            let path = String(target.split(separator: "?").first ?? "/")
            self.hits.append(Hit(method: method, path: path, range: fields["range"], ifRange: fields["if-range"],
                                 bodyBytes: body.count, body: String(data: body.prefix(80), encoding: .utf8) ?? ""))
            self.answer(connection, method: method, path: path, range: fields["range"])
        }
    }

    private func answer(_ connection: NWConnection, method: String, path: String, range: String?) {
        var head: [String]
        var slice = Self.content[...]
        switch path {
        case "/file.bin":
            // Resumable: validators and ranges.
            head = ["Content-Disposition: attachment; filename=\"file.bin\"", "Accept-Ranges: bytes",
                    "ETag: \"probe-1\"", "Last-Modified: Sat, 19 Dec 2026 00:00:00 GMT"]
            if let range, range.hasPrefix("bytes="), let first = Int(range.dropFirst(6).split(separator: "-").first ?? ""),
               first < Self.size {
                slice = Self.content[first...]
                head.insert("HTTP/1.1 206 Partial Content", at: 0)
                head.append("Content-Range: bytes \(first)-\(Self.size - 1)/\(Self.size)")
            } else {
                head.insert("HTTP/1.1 200 OK", at: 0)
            }
        case "/export":
            // What a form's answer usually is: no validators, no ranges.
            head = ["HTTP/1.1 200 OK", "Content-Disposition: attachment; filename=\"export.bin\""]
        case "/hello.txt":
            let text = Data("hello through the proxy".utf8)
            let lines = ["HTTP/1.1 200 OK", "Content-Type: text/plain; charset=utf-8", "Content-Length: \(text.count)",
                         "Connection: close", "", ""]
            connection.send(content: Data(lines.joined(separator: "\r\n").utf8) + text,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        default:
            connection.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        head += ["Content-Type: application/octet-stream", "Content-Length: \(slice.count)", "Connection: close", "", ""]
        connection.send(content: Data(head.joined(separator: "\r\n").utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil else { return connection.cancel() }
            self?.send(slice, on: connection)
        })
    }

    /// 64 KB every 12 ms, so a transfer lasts long enough to be interrupted.
    private func send(_ rest: Data.SubSequence, on connection: NWConnection) {
        guard !rest.isEmpty else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let piece = rest.prefix(64 * 1024)
        connection.send(content: Data(piece), completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else { return connection.cancel() }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(12)) { self.send(rest.dropFirst(piece.count), on: connection) }
        })
    }
}
