import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The HTTP client port (docs/architecture-next.md, "HTTP engines"). One request per call: no redirect
/// following, no cookie jar, no cache. Plugin `fetch`, media downloads and the market client use it.
/// Implementations: `URLSessionTransport` (Apple platforms) and `CurlTransport` (Packages/DMCurl).
public protocol HTTPTransport: Sendable {
    /// Sends one request and returns once the response head has arrived; the body streams afterwards.
    /// A redirect comes back as a 3xx response: the caller decides whether to follow it.
    /// Throws `HTTPTransportError`, or `CancellationError` when the calling task is cancelled.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public struct HTTPHeader: Sendable, Hashable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

public struct HTTPRequest: Sendable {
    public var url: URL
    public var method: String
    /// Sent in order; duplicate names become separate header lines.
    public var headers: [HTTPHeader]
    public var body: Data?
    /// Seconds without progress (while connecting, or between two reads) before the request fails.
    public var timeout: TimeInterval
    /// The rules of whoever asks, which the app's firewall looks at besides its own (`FirewallTransport`).
    public var policy: NetworkPolicy?
    /// Only for a transport that can (`ConnectionTransport`).
    public var connection: ConnectionOptions?
    /// The hash (SHA-256) of the only public key (SubjectPublicKeyInfo) to accept for HTTPS, whoever vouches for it: that of the
    /// app's own proxy. For a transport that can, too.
    public var onlyKey: Data?

    public init(url: URL, method: String = "GET", headers: [HTTPHeader] = [], body: Data? = nil,
                timeout: TimeInterval = 60, policy: NetworkPolicy? = nil, connection: ConnectionOptions? = nil) {
        self.connection = connection
        self.policy = policy
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }

    /// The first value of a header, compared case-insensitively.
    public func value(forHeader name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Replaces every header of this name; nil removes them.
    public mutating func setHeader(_ name: String, _ value: String?) {
        headers.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if let value { headers.append(HTTPHeader(name, value)) }
    }
}

public struct HTTPResponse: Sendable {
    /// The URL that answered: the request's URL, since transports do not follow redirects.
    public var url: URL
    public var status: Int
    /// As received, names lowercased.
    public var headers: [HTTPHeader]
    /// Content-Length when the server sent one. With a compressed response it counts the compressed
    /// bytes, while `body` yields decompressed ones.
    public var expectedLength: Int64?
    public var body: HTTPBody

    public init(url: URL, status: Int, headers: [HTTPHeader], expectedLength: Int64? = nil, body: HTTPBody) {
        self.url = url
        self.status = status
        self.headers = headers.map { HTTPHeader($0.name.lowercased(), $0.value) }
        self.expectedLength = expectedLength
        self.body = body
    }

    /// All values of a header joined with ", ", or nil when it is absent.
    public func value(forHeader name: String) -> String? {
        let lower = name.lowercased()
        let values = headers.filter { $0.name == lower }.map(\.value)
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }

    /// File name from Content-Disposition, else the last path component of the URL.
    public var suggestedFilename: String? {
        if let disposition = value(forHeader: "content-disposition"),
           let name = Self.filename(fromContentDisposition: disposition), !name.isEmpty {
            return name
        }
        let last = url.lastPathComponent
        return last.isEmpty || last == "/" ? nil : last
    }

    /// `filename*=UTF-8''...` wins over `filename="..."`.
    public static func filename(fromContentDisposition value: String) -> String? {
        var plain: String?
        for part in value.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = part[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var raw = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if key == "filename*" {
                if let quote = raw.range(of: "''") { raw = String(raw[quote.upperBound...]) }
                if let decoded = raw.removingPercentEncoding { return decoded }
            } else if key == "filename" {
                if raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 { raw = String(raw.dropFirst().dropLast()) }
                plain = raw
            }
        }
        return plain
    }
}

/// A response body. Read it to the end or call `cancel()`: an abandoned body keeps the transfer open.
/// When the reading task is cancelled the iteration ends early, so check for cancellation afterwards.
public struct HTTPBody: AsyncSequence, Sendable {
    public typealias Element = Data

    /// The connection ends when nobody can read it any more.
    fileprivate final class Reader: Sendable {
        let buffer: BodyBuffer
        init(_ buffer: BodyBuffer) { self.buffer = buffer }
        deinit { buffer.leave() }
    }

    fileprivate enum Source {
        case stream(AsyncThrowingStream<Data, Error>)
        case buffer(Reader)
    }

    private let source: Source
    private let onCancel: @Sendable () -> Void

    public init(_ stream: AsyncThrowingStream<Data, Error>, cancel: @escaping @Sendable () -> Void) {
        (source, onCancel) = (.stream(stream), cancel)
    }

    public init(_ buffer: BodyBuffer, cancel: @escaping @Sendable () -> Void) {
        (source, onCancel) = (.buffer(Reader(buffer)), cancel)
    }

    /// A body that is already complete (stub transports, tests).
    public static func data(_ data: Data) -> HTTPBody {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        if !data.isEmpty { continuation.yield(data) }
        continuation.finish()
        return HTTPBody(stream, cancel: {})
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        private var stream: AsyncThrowingStream<Data, Error>.AsyncIterator?
        private let reader: Reader?

        fileprivate init(_ source: Source) {
            switch source {
            case .stream(let stream): (self.stream, reader) = (stream.makeAsyncIterator(), nil)
            case .buffer(let reader): (stream, self.reader) = (nil, reader)
            }
        }

        public mutating func next() async throws -> Data? {
            if let reader { return try await reader.buffer.next() }
            return try await stream?.next()
        }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(source) }

    /// Stops the transfer; the iteration ends.
    public func cancel() { onCancel() }

    /// Reads the whole body into memory. More than `limit` bytes cancels the transfer and throws `.tooLarge`.
    public func collect(limit: Int) async throws -> Data {
        var data = Data()
        for try await chunk in self {
            data.append(chunk)
            if data.count > limit {
                cancel()
                throw HTTPTransportError(.tooLarge, "response is larger than \(limit) bytes")
            }
        }
        try Task.checkCancellation()
        return data
    }

    /// Writes the body to `file` (created or truncated), calling `progress` with the bytes written so far.
    @discardableResult
    public func write(to file: URL, limit: Int64? = nil, progress: ((Int64) -> Void)? = nil) async throws -> Int64 {
        let fm = FileManager.default
        try? fm.removeItem(at: file)
        guard fm.createFile(atPath: file.path, contents: nil) else {
            cancel()
            throw HTTPTransportError(.other, "cannot create \(file.lastPathComponent)")
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var written: Int64 = 0
        do {
            for try await chunk in self {
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
                if let limit, written > limit {
                    cancel()
                    throw HTTPTransportError(.tooLarge, "response is larger than \(limit) bytes")
                }
                progress?(written)
            }
            try Task.checkCancellation()
            try handle.settle()
        } catch {
            cancel()
            throw error
        }
        return written
    }
}

public struct HTTPTransportError: Error, LocalizedError, Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// DNS failure, refused or dropped connection, no network.
        case cannotConnect
        case timedOut
        /// TLS handshake or certificate failure.
        case tls
        case tooLarge
        case tooManyRedirects
        /// Malformed response, unsupported URL scheme and the like.
        case invalidResponse
        case other
    }

    public var kind: Kind
    public var message: String

    public init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Redirect rules shared by every caller that follows redirects (Fetch standard, HTTP-redirect fetch).
public enum HTTPRedirects {
    public static let statuses: Set<Int> = [301, 302, 303, 307, 308]
    public static let defaultLimit = 20

    /// Where a redirect response points, resolved against its URL; nil when it is not a redirect.
    public static func target(of response: HTTPResponse) -> URL? {
        guard statuses.contains(response.status), let location = response.value(forHeader: "location") else {
            return nil
        }
        return URL(string: location, relativeTo: response.url)?.absoluteURL
    }

    /// The next hop: 303 (and 301 / 302 after a POST) turn into a GET without a body; Authorization
    /// is dropped when the origin changes.
    public static func nextRequest(after request: HTTPRequest, status: Int, to url: URL) -> HTTPRequest {
        var next = request
        let method = request.method.uppercased()
        if (status == 303 && method != "HEAD") || ((status == 301 || status == 302) && method == "POST") {
            next.method = "GET"
            next.body = nil
            for name in ["Content-Type", "Content-Length", "Content-Encoding", "Content-Language"] {
                next.setHeader(name, nil)
            }
        }
        if origin(request.url) != origin(url) { next.setHeader("Authorization", nil) }
        next.url = url
        return next
    }

    static func origin(_ url: URL) -> String {
        "\(url.scheme?.lowercased() ?? "")://\(url.host?.lowercased() ?? ""):\(url.port ?? -1)"
    }
}

extension HTTPTransport {
    /// Sends `request` and follows redirects. `check` runs before every hop, the first included, and
    /// throws to refuse a URL. Returns the final response and the number of redirects followed.
    public func send(_ request: HTTPRequest, followingRedirects limit: Int = HTTPRedirects.defaultLimit,
                     check: (URL) throws -> Void = { _ in }) async throws -> (response: HTTPResponse, redirects: Int) {
        var current = request
        var redirects = 0
        while true {
            try check(current.url)
            let response = try await send(current)
            guard let next = HTTPRedirects.target(of: response) else { return (response, redirects) }
            response.body.cancel()
            redirects += 1
            guard redirects <= limit else { throw HTTPTransportError(.tooManyRedirects, "too many redirects") }
            current = HTTPRedirects.nextRequest(after: current, status: response.status, to: next)
        }
    }
}
