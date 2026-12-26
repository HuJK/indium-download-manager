// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The head of an HTTP/1.1 message as the web views' proxy reads and writes
/// it: a request's method, target and version, or a response's version,
/// status and reason, and the header fields in order.
public struct WebProxyHead: Equatable, Sendable {
    /// The request's method, or the response's version.
    public var first: String
    /// The request's target, or the response's status.
    public var second: String
    /// The request's version, or the response's reason.
    public var third: String
    public var fields: [Field]

    public struct Field: Equatable, Sendable {
        public var name: String
        public var value: String

        public init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    /// The largest head the proxy reads.
    public static let limit = 64 * 1024

    public init(first: String, second: String, third: String, fields: [Field]) {
        self.first = first
        self.second = second
        self.third = third
        self.fields = fields
    }

    public static func request(method: String, target: String, fields: [Field]) -> WebProxyHead {
        WebProxyHead(first: method, second: target, third: "HTTP/1.1", fields: fields)
    }

    public static func response(status: Int, fields: [Field]) -> WebProxyHead {
        WebProxyHead(first: "HTTP/1.1", second: String(status), third: reason(status), fields: fields)
    }

    /// The head that `data`, up to and with its blank line, holds; nil for a malformed one.
    public init?(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let start = lines.removeFirst()
        let parts = start.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        first = parts[0]
        second = parts[1]
        third = parts.count > 2 ? parts[2] : ""
        fields = []
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            fields.append(Field(name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
    }

    /// Where the head in `buffer` ends, after its blank line; nil until it has.
    public static func end(in buffer: Data) -> Int? {
        buffer.range(of: Data("\r\n\r\n".utf8)).map { $0.upperBound - buffer.startIndex }
    }

    public var method: String { first }
    public var target: String { second }
    public var status: Int { Int(second) ?? 0 }

    /// The value of the first field named `name`, in any case.
    public func field(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Whether a field named `name` lists `token` (`Connection: keep-alive, Upgrade`).
    public func lists(_ name: String, _ token: String) -> Bool {
        fields.contains { field in
            field.name.caseInsensitiveCompare(name) == .orderedSame
                && field.value.split(separator: ",").contains {
                    $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(token) == .orderedSame
                }
        }
    }

    public var serialized: Data {
        var text = "\(first) \(second) \(third)\r\n"
        for field in fields { text += "\(field.name): \(field.value)\r\n" }
        text += "\r\n"
        return Data(text.utf8)
    }

    /// Whether the connection ends after this message (HTTP/1.1 keeps it by default).
    public var closes: Bool {
        let version = first.hasPrefix("HTTP/") ? first : third
        if lists("Connection", "close") { return true }
        return version == "HTTP/1.0" && !lists("Connection", "keep-alive")
    }

    /// A request to upgrade the connection to a WebSocket.
    public var isWebSocket: Bool {
        field("Upgrade")?.caseInsensitiveCompare("websocket") == .orderedSame
    }

    public static func reason(_ status: Int) -> String {
        switch status {
        case 100: return "Continue"
        case 101: return "Switching Protocols"
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 407: return "Proxy Authentication Required"
        case 410: return "Gone"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return status < 400 ? "OK" : "Error"
        }
    }
}

/// How a message's body is delimited, and the decoder that takes it apart.
public enum WebProxyBody: Equatable, Sendable {
    case none
    case length(Int)
    case chunked
    /// Up to the end of the connection (a response only).
    case close

    /// A request's body.
    public static func of(request head: WebProxyHead) -> WebProxyBody {
        if head.lists("Transfer-Encoding", "chunked") { return .chunked }
        if let length = head.field("Content-Length").flatMap(Int.init), length > 0 { return .length(length) }
        return .none
    }

    /// The body of a response to a request of `method`.
    public static func of(response head: WebProxyHead, method: String) -> WebProxyBody {
        let status = head.status
        if method.caseInsensitiveCompare("HEAD") == .orderedSame || status < 200 || status == 204 || status == 304 {
            return .none
        }
        if head.lists("Transfer-Encoding", "chunked") { return .chunked }
        if let length = head.field("Content-Length").flatMap(Int.init) { return length > 0 ? .length(length) : .none }
        return .close
    }
}

extension WebProxyHead {
    /// What an answer without a body says of its length. One to HEAD, and a 304, tell how long it would have been: that is the
    /// server's to say, and pages ask for it. A 204 may say nothing.
    public static func lengthOfNothing(method: String, status: Int, said: String?) -> [Field] {
        if method.caseInsensitiveCompare("HEAD") == .orderedSame || status == 304 { return said.map { [Field("Content-Length", $0)] } ?? [] }
        return status == 204 ? [] : [Field("Content-Length", "0")]
    }
}

/// Takes a body apart as its bytes arrive: what `feed` returns is the
/// body's own bytes, without the chunks' framing.
public struct WebProxyBodyDecoder: Sendable {
    public enum Failure: Error { case malformed }

    private enum State: Sendable {
        case size, data(Int), dataEnd, trailer, done
        case length(Int)
        case close
    }

    private var state: State
    private var line = Data()

    public init(_ body: WebProxyBody) {
        switch body {
        case .none: state = .done
        case let .length(count): state = count > 0 ? .length(count) : .done
        case .chunked: state = .size
        case .close: state = .close
        }
    }

    public var finished: Bool {
        if case .done = state { return true }
        return false
    }

    /// Takes what it needs of `buffer` and returns the body's bytes in it;
    /// what follows the body stays in `buffer`.
    public mutating func feed(_ buffer: inout Data) throws -> Data {
        var out = Data()
        while !buffer.isEmpty {
            switch state {
            case .done:
                return out
            case .close:
                out.append(buffer)
                buffer.removeAll()
            case let .length(left):
                let count = min(left, buffer.count)
                out.append(buffer.prefix(count))
                buffer.removeFirst(count)
                state = left == count ? .done : .length(left - count)
            case let .data(left):
                let count = min(left, buffer.count)
                out.append(buffer.prefix(count))
                buffer.removeFirst(count)
                state = left == count ? .dataEnd : .data(left - count)
            case .size, .dataEnd, .trailer:
                guard let text = try takeLine(&buffer) else { return out }
                switch state {
                case .size:
                    let digits = text.split(separator: ";", maxSplits: 1).first.map {
                        $0.trimmingCharacters(in: .whitespaces)
                    } ?? ""
                    guard let size = Int(digits, radix: 16), size >= 0 else { throw Failure.malformed }
                    state = size == 0 ? .trailer : .data(size)
                case .dataEnd:
                    guard text.isEmpty else { throw Failure.malformed }
                    state = .size
                default:
                    if text.isEmpty { state = .done }
                }
            }
        }
        return out
    }

    /// The next line of `buffer` without its CRLF; nil until it is whole.
    private mutating func takeLine(_ buffer: inout Data) throws -> String? {
        if let newline = buffer.firstIndex(of: 0x0a) {
            line.append(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            if line.last == 0x0d { line.removeLast() }
            defer { line.removeAll() }
            return String(decoding: line, as: UTF8.self)
        }
        line.append(buffer)
        buffer.removeAll()
        if line.count > 8 * 1024 { throw Failure.malformed }
        return nil
    }
}

/// HTTP/1.1 chunked framing for a body the proxy writes as it comes.
public enum WebProxyChunk {
    public static func encode(_ bytes: Data) -> Data {
        guard !bytes.isEmpty else { return Data() }
        var chunk = Data((String(bytes.count, radix: 16) + "\r\n").utf8)
        chunk.append(bytes)
        chunk.append(contentsOf: [0x0d, 0x0a])
        return chunk
    }

    public static let last = Data("0\r\n\r\n".utf8)
}

/// What the proxy passes on of a request's and a response's fields.
public enum WebProxyFields {
    /// Fields of one connection that never travel past the proxy.
    static let hopByHop: Set<String> = ["connection", "keep-alive", "proxy-authorization", "proxy-authenticate",
                                        "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade"]

    /// A request's fields for a server: without the proxy's own and those
    /// that describe this connection, and without those `dropped` names.
    public static func upstream(_ fields: [WebProxyHead.Field], dropping dropped: Set<String> = [])
        -> [WebProxyHead.Field] {
        fields.filter {
            let name = $0.name.lowercased()
            return !hopByHop.contains(name) && !dropped.contains(name)
        }
    }

    /// A request's fields as the Android application sees them in
    /// `WebResourceRequest.getRequestHeaders()`: no cookies, which Android's
    /// network stack adds later, and nothing of the connection.
    public static func application(_ fields: [WebProxyHead.Field]) -> [String: String] {
        var out: [String: String] = [:]
        for field in fields {
            let name = field.name.lowercased()
            if hopByHop.contains(name) || ["cookie", "host", "content-length"].contains(name) { continue }
            out[field.name] = out[field.name].map { "\($0), \(field.value)" } ?? field.value
        }
        return out
    }

    /// Whether a field can go into a head as it is: a token for a name, and
    /// no line break or NUL in the value. The guest's answers are not trusted.
    public static func writable(_ field: WebProxyHead.Field) -> Bool {
        let separators = CharacterSet(charactersIn: "()<>@,;:\\\"/[]?={} \t")
        return !field.name.isEmpty
            && field.name.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7f && !separators.contains($0) }
            && !field.value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }

    /// The Set-Cookie values in one field's value that a URL loader joined
    /// with commas: a comma starts another cookie only where `name=`
    /// follows, never inside an Expires date.
    public static func cookies(_ joined: String) -> [String] {
        var cookies: [String] = []
        var current = ""
        var index = joined.startIndex
        while index < joined.endIndex {
            let character = joined[index]
            if character == ",", startsCookie(joined[joined.index(after: index)...]) {
                cookies.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
            index = joined.index(after: index)
        }
        cookies.append(current.trimmingCharacters(in: .whitespaces))
        return cookies.filter { !$0.isEmpty }
    }

    private static func startsCookie(_ rest: Substring) -> Bool {
        let trimmed = rest.drop { $0 == " " || $0 == "\t" }
        guard let equals = trimmed.firstIndex(of: "=") else { return false }
        let name = trimmed[..<equals]
        return !name.isEmpty && !name.contains { $0 == ";" || $0 == "," || $0 == " " || $0 == "\t" }
    }
}

/// The proxy's address as the web views name it in a CONNECT request:
/// `host:port`, an IPv6 address in brackets.
public struct WebProxyAuthority: Equatable, Hashable, Sendable {
    public var host: String
    public var port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    public init?(_ authority: String, defaultPort: Int) {
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = String(authority[authority.index(after: authority.startIndex)..<close])
            let rest = authority[authority.index(after: close)...]
            if rest.isEmpty {
                port = defaultPort
            } else {
                guard rest.hasPrefix(":"), let number = Int(rest.dropFirst()) else { return nil }
                port = number
            }
        } else if let colon = authority.lastIndex(of: ":") {
            host = String(authority[..<colon])
            guard let number = Int(authority[authority.index(after: colon)...]) else { return nil }
            port = number
        } else {
            host = authority
            port = defaultPort
        }
        host = host.lowercased()
        guard !host.isEmpty, (1...65535).contains(port), !host.contains(where: { $0 == "/" || $0 == " " }) else {
            return nil
        }
    }

    /// The URL's scheme and authority for a path on this host.
    public func origin(secure: Bool) -> String {
        let name = host.contains(":") ? "[\(host)]" : host
        let standard = secure ? 443 : 80
        return (secure ? "https://" : "http://") + (port == standard ? name : "\(name):\(port)")
    }
}

/// Who may use the proxy: each Android application's data store gets the
/// run's secret with a user name that names its Linux user.
public struct WebProxyCredential: Sendable {
    public let secret: String

    public init() {
        var random = SystemRandomNumberGenerator()
        let bytes = (0..<4).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } }
        secret = Data(bytes).base64EncodedString()
    }

    public init(secret: String) {
        self.secret = secret
    }

    public func user(uid: Int) -> String { "uid-\(uid)" }

    /// The Linux user a Proxy-Authorization value names; nil unless it has the secret.
    public func uid(authorization: String?) -> Int? {
        guard let authorization, authorization.lowercased().hasPrefix("basic "),
              let decoded = Data(base64Encoded: String(authorization.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
              let text = String(data: decoded, encoding: .utf8), let colon = text.firstIndex(of: ":")
        else { return nil }
        let user = text[..<colon]
        let password = Data(text[text.index(after: colon)...].utf8)
        // The comparison takes as long whatever the given password.
        let expected = Data(secret.utf8)
        var difference = UInt8(password.count == expected.count ? 0 : 1)
        for (index, byte) in expected.enumerated() {
            difference |= byte ^ (index < password.count ? password[password.startIndex + index] : 0)
        }
        guard difference == 0, user.hasPrefix("uid-"), let uid = Int(user.dropFirst(4)), uid >= 0 else { return nil }
        return uid
    }
}
