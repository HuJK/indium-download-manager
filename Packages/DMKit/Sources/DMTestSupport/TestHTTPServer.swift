import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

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

        public init(status: Int = 200, headers: [(String, String)] = [], body: Data = Data(),
             stallAfter: Int? = nil, stallSeconds: Double = 0, rate: Int? = nil) {
            self.status = status
            self.headers = headers
            self.body = body
            self.stallAfter = stallAfter
            self.stallSeconds = stallSeconds
            self.rate = rate
        }
    }

    public let port: UInt16
    private let listener: Int32
    private let handler: @Sendable (Request) -> Reply
    private let lock = NSLock()
    private var stopped = false
    private var seen: [Request] = []
    private var sent = 0

    public var requests: [Request] { lock.withLock { seen } }
    /// Bytes the clients' connections took so far, heads included.
    public var bytesSent: Int { lock.withLock { sent } }
    public var baseURL: String { "http://127.0.0.1:\(port)" }

    public init(handler: @escaping @Sendable (Request) -> Reply) throws {
        self.handler = handler
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        listener = fd
        port = UInt16(bigEndian: addr.sin_port)
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.start()
    }

    deinit { stop() }

    public func stop() {
        let first = lock.withLock { () -> Bool in
            defer { stopped = true }
            return !stopped
        }
        if first {
            shutdown(listener, Int32(SHUT_RDWR))
            close(listener)
        }
    }

    private func acceptLoop() {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                if lock.withLock({ stopped }) { return }
                continue
            }
            let thread = Thread { [weak self] in
                self?.serve(client)
                close(client)
            }
            thread.start()
        }
    }

    private func serve(_ client: Int32) {
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let n = recv(client, &chunk, chunk.count, 0)
            if n <= 0 { return }
            buffer.append(chunk, count: n)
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
            let n = recv(client, &chunk, chunk.count, 0)
            if n <= 0 { break }
            body.append(chunk, count: n)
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
        if let stallAfter = reply.stallAfter, stallAfter < reply.body.count {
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

    private func send(_ client: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                #if canImport(Darwin)
                let n = Darwin.send(client, raw.baseAddress! + offset, min(raw.count - offset, 64 << 10), 0)
                #elseif canImport(Android)
                let n = Android.send(client, raw.baseAddress! + offset, min(raw.count - offset, 64 << 10), MSG_NOSIGNAL)
                #else
                let n = Glibc.send(client, raw.baseAddress! + offset, min(raw.count - offset, 64 << 10), Int32(MSG_NOSIGNAL))
                #endif
                if n <= 0 { return false }
                offset += n
                lock.withLock { sent += n }
            }
            return true
        }
    }
}
