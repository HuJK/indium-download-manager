import DMCore
import Foundation

/// Serves canned responses for tests and records the requests it saw. (Same as DMKit's DMRuntimeTests copy.)
final class StubURLProtocol: URLProtocol {
    struct Stub {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body: Data = Data()
        /// Redirect through URLProtocolClient.wasRedirectedTo (like CFNetwork does) instead of a plain 3xx.
        var nativeRedirectTo: URL?
    }

    struct Seen {
        var method: String
        var url: URL
        /// Lowercased names.
        var headers: [String: String]
        var body: Data
    }

    private static let lock = NSLock()
    private static var stubs: [String: Stub] = [:]
    private static var seen: [Seen] = []

    static func reset() {
        lock.withLock {
            stubs = [:]
            seen = []
        }
    }

    static func stub(_ url: String, _ stub: Stub) { lock.withLock { stubs[url] = stub } }

    static func stubJSON(_ url: String, _ json: String, headers: [String: String] = [:]) {
        stub(url, Stub(headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a }, body: Data(json.utf8)))
    }

    static var requests: [Seen] { lock.withLock { seen } }

    /// The HTTP client port over a URLSession that answers from these stubs.
    static func transport() -> URLSessionTransport {
        URLSessionTransport { $0.protocolClasses = [StubURLProtocol.self] }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
            stream.close()
        }
        let stub = Self.lock.withLock { () -> Stub? in
            Self.seen.append(Seen(method: request.httpMethod ?? "GET", url: url,
                                  headers: Dictionary((request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) },
                                                      uniquingKeysWith: { a, _ in a }),
                                  body: body))
            return Self.stubs[url.absoluteString]
        }
        guard let stub else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                       headerFields: stub.headers)!
        if let target = stub.nativeRedirectTo {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
