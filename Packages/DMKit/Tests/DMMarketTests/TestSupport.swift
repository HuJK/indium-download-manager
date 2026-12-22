import DMCore
@testable import DMMarket
import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Serves canned responses for exact URLs through the HTTP client port; anything else fails like an
/// unreachable host. The routes are shared (static), like a fake network.
final class StubTransport: HTTPTransport, @unchecked Sendable {
    struct Response {
        var status: Int
        var body: Data
    }

    private static let lock = NSLock()
    private static var routes: [String: Response] = [:]
    private static var hits: [String] = []

    static func serve(_ url: String, status: Int = 200, body: Data) {
        lock.withLock { routes[url] = Response(status: status, body: body) }
    }

    static func requestedURLs() -> [String] { lock.withLock { hits } }

    static func reset() {
        lock.withLock {
            routes.removeAll()
            hits.removeAll()
        }
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let url = request.url.absoluteString
        let response = Self.lock.withLock { () -> Response? in
            Self.hits.append(url)
            return Self.routes[url]
        }
        guard let response else { throw HTTPTransportError(.cannotConnect, "could not connect to \(url)") }
        return HTTPResponse(url: request.url, status: response.status,
                            headers: [HTTPHeader("Content-Length", String(response.body.count))],
                            expectedLength: Int64(response.body.count), body: .data(response.body))
    }
}

/// A signing key plus helpers to make signed indexes for tests.
struct MarketFixture {
    let privateKey: String
    let publicKey: String
    let marketID: String
    let indexURL: URL
    let author = TestAuthor()

    init(marketID: String = "test-market", host: String = "market.test") {
        let pair = MarketSigner.generateKeyPair()
        privateKey = pair.privateKey
        publicKey = pair.publicKey
        self.marketID = marketID
        indexURL = URL(string: "https://\(host)/index.json")!
    }

    var source: MarketSource {
        MarketSource(id: marketID, name: "Test Market", indexURL: indexURL, publicKey: publicKey)
    }

    func entry(id: String = "demo", bundle data: Data, urls: [String]) -> MarketEntry {
        let commit = try! author.commit(for: data)
        return MarketEntry(id: id, name: "Demo", version: "1.0.0", summary: "A demo plugin", author: "tester",
                    envs: ["js"],
                    permissions: .object(["hosts": .array([.string("*.example.com")])]),
                    source: .init(repo: "https://github.com/example/demo", commit: commit.id),
                    release: .init(origin: .build, authorKey: author.key.openSSH, commit: commit.raw.base64EncodedString()),
                    bundle: .init(sha256: Digest.sha256Hex(data), size: Int64(data.count), urls: urls))
    }

    func index(serial: Int, expiresAt: Date = Date().addingTimeInterval(86400), plugins: [MarketEntry] = []) -> MarketIndex {
        MarketIndex(market: MarketInfo(id: marketID, name: "Test Market"), serial: serial,
                    generatedAt: Date(timeIntervalSince1970: 1_800_000_000), expiresAt: expiresAt,
                    plugins: plugins)
    }

    /// Encodes, signs and registers index.json + index.json.sig with the stub protocol.
    @discardableResult
    func publish(_ index: MarketIndex) throws -> Data {
        let data = try index.encoded()
        StubTransport.serve(indexURL.absoluteString, body: data)
        StubTransport.serve(indexURL.absoluteString + ".sig", body: Data(try MarketSigner.sign(indexData: data, privateKey: privateKey).utf8))
        return data
    }
}

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("DMMarketTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Asserts that `body` throws a MarketError equal to `expected`.
func assertMarketError<T>(_ expected: MarketError, file: StaticString = #filePath, line: UInt = #line,
                          _ body: () throws -> T) {
    XCTAssertThrowsError(try body(), file: file, line: line) { error in
        XCTAssertEqual(error as? MarketError, expected, file: file, line: line)
    }
}

/// Async variant; returns the thrown error for further inspection.
@discardableResult
func asyncError<T>(_ body: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async -> Error? {
    do {
        _ = try await body()
        XCTFail("expected an error", file: file, line: line)
        return nil
    } catch {
        return error
    }
}
