import DMCore
import Foundation

/// Serves canned responses through the HTTP client port and records the requests it saw.
/// The state is shared (static) so a test can stub before the code under test makes its transport.
final class StubTransport: HTTPTransport, @unchecked Sendable {
    struct Stub {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body: Data = Data()
        /// Seconds before the response.
        var delay: TimeInterval = 0
    }

    struct Seen {
        var method: String
        var url: URL
        /// Lowercased names.
        var headers: [String: String]
        var body: Data
        var connection: ConnectionOptions?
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

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let stub = Self.lock.withLock { () -> Stub? in
            Self.seen.append(Seen(
                method: request.method, url: request.url,
                headers: Dictionary(request.headers.map { ($0.name.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a }),
                body: request.body ?? Data(), connection: request.connection))
            return Self.stubs[request.url.absoluteString]
        }
        guard let stub else { throw HTTPTransportError(.cannotConnect, "cannot find host \(request.url.host ?? "")") }
        if stub.delay > 0 { try await Task.sleep(nanoseconds: UInt64(stub.delay * 1e9)) }
        return HTTPResponse(url: request.url, status: stub.status,
                            headers: stub.headers.map { HTTPHeader($0.key, $0.value) },
                            expectedLength: Int64(stub.body.count), body: .data(stub.body))
    }
}
