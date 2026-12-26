import Foundation

/// A tiny HTTP/1.1 server on 127.0.0.1 for tests of real transports (one thread per connection,
/// `Connection: close`). Port 0 is used, so it never collides with other servers on the machine.
public final class TestHTTPServer: @unchecked Sendable {
    public struct Request {
        public var method: String
        public var path: String
        /// Lowercased names.
        public var headers: [String: String]
        public var body: Data
    }

    public struct Reply {
        public var status: Int = 200
        public var headers: [(String, String)] = []
        public var body: Data = Data()
        /// Sends this many body bytes, then waits `stallSeconds` before the rest.
        public var stallAfter: Int?
        public var stallSeconds: Double = 0
        /// Bytes a second; nil: as fast as it goes.
        public var rate: Int?
        /// The connection ends after so many body bytes.
        public var cutAfter: Int?

        public init(status: Int = 200, headers: [(String, String)] = [], body: Data = Data(),
             stallAfter: Int? = nil, stallSeconds: Double = 0, rate: Int? = nil, cutAfter: Int? = nil) {
            self.status = status
            self.headers = headers
            self.body = body
            self.stallAfter = stallAfter
            self.stallSeconds = stallSeconds
            self.rate = rate
            self.cutAfter = cutAfter
        }
    }

    public let port: UInt16
    private let listener: TestSocket
    private let handler: @Sendable (Request) -> Reply
    private let lock = NSLock()
    private var stopped = false
    private let ended = DispatchSemaphore(value: 0)
    private var seen: [Request] = []
    private var sent = 0

    public var requests: [Request] { lock.withLock { seen } }
    /// Bytes the clients' connections took so far, heads included.
    public var bytesSent: Int { lock.withLock { sent } }
    public var baseURL: String { "http://127.0.0.1:\(port)" }

    public init(handler: @escaping @Sendable (Request) -> Reply) throws {
        self.handler = handler
        (listener, port) = try TestSocket.listening()
        // (It keeps the server until `stop`, which waits for its end: it has to begin in any case.)
        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    public func stop() {
        let first = lock.withLock { () -> Bool in
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        // The loop closes its socket itself. Closed here, the number could be another server's by the time the loop looks at it again, and
        // it would take that one's clients.
        let knock = TestSocket.calling(port)
        ended.wait()
        knock.close()
    }

    private func acceptLoop() {
        defer {
            listener.close()
            ended.signal()
        }
        while true {
            let next = listener.accepted()
            if lock.withLock({ stopped }) {
                next?.close()
                return
            }
            guard let client = next else { continue }
            let thread = Thread { [weak self] in
                self?.serve(client)
                client.close()
            }
            thread.start()
        }
    }

    private func serve(_ client: TestSocket) {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            guard let data = client.read() else { return }
            buffer.append(data)
            headerEnd = buffer.range(of: separator)
        }
        guard let end = headerEnd, let head = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Data(buffer[end.upperBound...])
        let length = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < length {
            guard let data = client.read() else { break }
            body.append(data)
        }
        let request = Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: body)
        lock.withLock { seen.append(request) }
        let reply = handler(request)

        var out = "HTTP/1.1 \(reply.status) Test\r\n"
        var names = Set<String>()
        for (name, value) in reply.headers {
            out += "\(name): \(value)\r\n"
            names.insert(name.lowercased())
        }
        if !names.contains("content-length") { out += "Content-Length: \(reply.body.count)\r\n" }
        out += "Connection: close\r\n\r\n"
        guard send(client, Data(out.utf8)) else { return }
        if request.method == "HEAD" { return }
        if let cutAfter = reply.cutAfter {
            _ = send(client, reply.body.prefix(cutAfter))
            // What has just come is lost with the connection where the system's own HTTP is the client.
            Thread.sleep(forTimeInterval: 0.2)
        } else if let stallAfter = reply.stallAfter, stallAfter < reply.body.count {
            guard send(client, reply.body.prefix(stallAfter)) else { return }
            Thread.sleep(forTimeInterval: reply.stallSeconds)
            _ = send(client, reply.body.dropFirst(stallAfter))
        } else if let rate = reply.rate {
            for at in stride(from: 0, to: reply.body.count, by: 16 << 10) {
                guard send(client, reply.body.dropFirst(at).prefix(16 << 10)) else { return }
                Thread.sleep(forTimeInterval: Double(16 << 10) / Double(rate))
            }
        } else {
            _ = send(client, reply.body)
        }
    }

    private func send(_ client: TestSocket, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                guard let n = client.write(UnsafeRawBufferPointer(rebasing: raw[offset ..< min(offset + (64 << 10), raw.count)])) else { return false }
                offset += n
                lock.withLock { sent += n }
            }
            return true
        }
    }
}
