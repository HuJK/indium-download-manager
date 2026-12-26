#if !canImport(Network)
import DMCore
import DMSniff
import Foundation

/// The sockets films are given out with, where there is no Network of Apple's: the same as the local proxy's. Set before the
/// first one plays.
public enum PlayerNetwork {
    public nonisolated(unsafe) static var sockets: (any WebProxyNetwork)?
}

/// A file as it is, or as far as it is there yet, for a player that asks for any part of it.
public actor FileStream: PlayedStream {
    private let server: LoopbackServer
    public init(_ file: ArrivingFile) { server = LoopbackServer(file) { _ in .init(status: 404) } }

    public func open() async throws -> URL { try await server.start().appendingPathComponent("file") }
    public func stop() { server.stop() }
}

/// `LoopbackServer` on the app's own sockets; what it says is the same.
final class LoopbackServer: @unchecked Sendable {
    typealias Answer = LoopbackAnswer

    let word = LoopbackAnswer.word()
    private let answer: @Sendable (String) async -> Answer
    private let file: ArrivingFile?
    private let queue = DispatchQueue(label: "indium.player-server")
    private let lock = NSLock()
    private var listener: (any WebProxyListener)?
    private var isOver = false
    private var clients: [ObjectIdentifier: WebProxyStream] = [:]

    /// - Parameters:
    ///   - file: at the path `file`, whole or any part of it.
    ///   - answer: asked with every other path after the word.
    init(_ file: ArrivingFile? = nil, _ answer: @escaping @Sendable (String) async -> Answer) { (self.file, self.answer) = (file, answer) }

    /// The address everything is under.
    func start() async throws -> URL {
        guard let network = PlayerNetwork.sockets else { throw URLError(.cannotConnectToHost) }
        let listener = try await network.listen(queue, accept: { [weak self] in self?.accept(WebProxyStream($0)) }, failed: {})
        let goesOn = lock.withLock {
            if !isOver { self.listener = listener }
            return !isOver
        }
        guard goesOn else { listener.cancel(); throw CancellationError() }
        return URL(string: "http://127.0.0.1:\(listener.port)/\(word)/")!
    }

    func stop() {
        let (listener, clients) = lock.withLock {
            isOver = true
            defer { (self.listener, self.clients) = (nil, [:]) }
            return (self.listener, self.clients.values)
        }
        listener?.cancel()
        clients.forEach { $0.close() }
    }

    private func accept(_ client: WebProxyStream) {
        let id = ObjectIdentifier(client)
        guard lock.withLock({ if !isOver { clients[id] = client }; return !isOver }) else { return client.close() }
        Task { [weak self] in
            do {
                while let self, let head = try await client.head(), try await self.respond(to: head, client) {}
            } catch { client.close() }
            client.finish()
            self?.lock.withLock { self?.clients[id] = nil }
        }
    }

    /// The page that asks is under another address than a stream's; whoever knows the word may read it.
    private static func head(_ status: Int, _ type: String, _ more: String) -> Data {
        Data("HTTP/1.1 \(status) \(status < 300 ? "OK" : "Error")\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\n\(more)\r\n\r\n".utf8)
    }

    /// False: the connection has done its work.
    private func respond(to head: WebProxyHead, _ client: WebProxyStream) async throws -> Bool {
        let prefix = "/" + word + "/"
        guard ["GET", "HEAD"].contains(head.method), head.target.hasPrefix(prefix) else { return false }
        let path = String(head.target.dropFirst(prefix.count).prefix { $0 != "?" }), withBody = head.method == "GET"
        if let file, path == "file" {
            try await give(file, head.field("Range"), client, withBody: withBody)
            return false
        }
        let answer = await answer(path)
        if let later = answer.later {
            guard withBody else { return false }
            return try await send(later, of: answer.type, client)
        }
        try await client.send(Self.head(answer.status, answer.type, "Content-Length: \(answer.body.count)") + (withBody ? answer.body : Data()))
        return true
    }

    private func send(_ later: @escaping @Sendable () async -> Data?, of type: String, _ client: WebProxyStream) async throws -> Bool {
        @Sendable func chunk(_ data: Data) -> Data { Data((String(data.count, radix: 16) + "\r\n").utf8) + data + Data("\r\n".utf8) }
        try await client.send(Self.head(200, type, "Transfer-Encoding: chunked") + chunk(Answer.patience))
        let coming = Task { await later() }
        let waiting = Task {
            while true {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                // The player went elsewhere.
                do { try await client.send(chunk(Answer.patience)) } catch { return coming.cancel() }
            }
        }
        let body = await coming.value
        waiting.cancel()
        _ = await waiting.result
        guard let body else { client.close(); return false }
        try await client.send(chunk(body) + Data("0\r\n\r\n".utf8))
        return true
    }

    /// - Parameter range: `bytes=100-` or `bytes=100-199`; nil: all of it.
    private func give(_ file: ArrivingFile, _ range: String?, _ client: WebProxyStream, withBody: Bool) async throws {
        let size = try await file.size(), type = "application/octet-stream"
        var from: Int64 = 0, end = size
        if let ends = range?.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false).map({ Int64($0) }), ends.count == 2 {
            if let first = ends[0] { (from, end) = (first, min(size, (ends[1] ?? size) &+ 1)) } else if let last = ends[1] { from = max(0, size - last) }
            guard from < end else { return try await client.send(Self.head(416, type, "Content-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close")) }
        }
        let part = range == nil ? "" : "Content-Range: bytes \(from)-\(end - 1)/\(size)\r\n"
        try await client.send(Self.head(range == nil ? 200 : 206, type, "\(part)Accept-Ranges: bytes\r\nContent-Length: \(end - from)\r\nConnection: close"))
        guard withBody else { return }
        let giving = Task { [from, end] in
            let reader = file.reader(from: from, to: end)
            var left = end - from
            defer { reader.close(finished: left <= 0) }
            while left > 0, let data = try await reader.next(Int(clamping: left)) {
                try Task.checkCancellation()
                try await client.send(data)
                left -= Int64(data.count)
            }
        }
        // The player goes elsewhere while this waits for what is not there yet.
        let watching = Task {
            while (try? await client.fill()) == true {}
            giving.cancel()
        }
        defer { watching.cancel() }
        try await giving.value
    }
}
#endif
