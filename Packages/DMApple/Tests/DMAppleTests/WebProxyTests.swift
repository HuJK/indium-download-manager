import Network
import XCTest
@testable import DMProxy
@testable import DMSniff
import DMTestSupport

/// The proxy's decision point (DMSniff): a client set up like WebKit's data store (HTTP CONNECT
/// on loopback with the proxy's credential) asks a local server through it.
final class WebProxyTests: XCTestCase {
    final class Handler: WebProxyHandler, @unchecked Sendable {
        let lock = NSLock()
        var seen: [(url: String, status: Int, type: String?)] = []
        var take: (WebProxyRequest) -> (any WebProxySink)? = { _ in nil }
        var answers: (WebProxyRequest) -> WebProxyAnswer? = { _ in nil }
        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { answers(request) }
        func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool { false }
        func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
            let type = fields.first { $0.name.lowercased() == "content-type" }?.value
            lock.withLock { seen.append((request.url, status, type)) }
            return take(request).map { .take($0) } ?? .pass
        }
    }

    final class Sink: WebProxySink, @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        var ended: (any Error)?? = .none
        var cancel: (@Sendable () -> Void)?
        func begin(cancel: @escaping @Sendable () -> Void) { lock.withLock { self.cancel = cancel } }
        func receive(_ data: Data) { lock.withLock { self.data.append(data) } }
        func finish(_ error: (any Error)?) { lock.withLock { ended = .some(error) } }
        var done: Bool { lock.withLock { ended != nil } }
    }

    var server: TestHTTPServer!
    var proxy: WebProxyServer!
    var handler: Handler!
    let payload = Data((0..<300_000).map { UInt8($0 % 253) })

    override func setUp() async throws {
        let payload = self.payload
        server = try TestHTTPServer { request in
            switch request.path {
            case "/page.html": return .init(headers: [("Content-Type", "text/html")], body: Data("<p>hi</p>".utf8))
            case "/file.bin": return .init(headers: [("Content-Type", "application/octet-stream"),
                                                     ("Content-Disposition", "attachment; filename=\"f.bin\"")], body: payload)
            case "/export": return .init(headers: [("Content-Type", "text/csv")], body: Data("a,b\n\(request.body.count)\n".utf8))
            default: return .init(status: 404)
            }
        }
        handler = Handler()
        proxy = WebProxyServer(key: try WebProxyKey(), credential: WebProxyCredential(), handler: handler)
        proxy.addresses["files.test"] = "127.0.0.1"
        try await proxy.start()
    }

    override func tearDown() async throws {
        proxy.stop()
        server.stop()
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [proxy.configuration(uid: 7)]
        return URLSession(configuration: configuration)
    }

    private func url(_ path: String) -> URL { URL(string: "http://files.test:\(server.port)\(path)")! }

    private func wait(_ sink: Sink) async {
        for _ in 0..<300 where !sink.done { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    /// The first bytes of a passed response reach the application, decoded, and the page still gets it whole.
    func testTheApplicationSeesHowABodyBegins() async throws {
        final class Looking: WebProxyHandler, @unchecked Sendable {
            let lock = NSLock()
            var seen: [String: Data] = [:]
            func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { nil }
            func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool { false }
            func wantsBeginning(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) -> Bool { !request.url.hasSuffix("/skip") }
            func began(_ request: WebProxyRequest, fields: [WebProxyHead.Field], with bytes: Data) {
                lock.withLock { seen[URL(string: request.url)!.path] = bytes }
            }
        }
        let list = Data(("#EXTM3U\n" + String(repeating: "#EXTINF:4,\nsegment.ts\n", count: 4000)).utf8)
        let zipped = try XCTUnwrap(try? (list as NSData).compressed(using: .zlib) as Data)
        // A gzip file around the raw deflate stream.
        var crc = UInt32(0xffff_ffff)
        for byte in list { crc ^= UInt32(byte); for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 } }
        let tail = [~crc, UInt32(list.count)].flatMap { v in (0..<4).map { UInt8((v >> (8 * $0)) & 0xff) } }
        let gzip = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3]) + zipped + Data(tail)
        let files = try TestHTTPServer { request in
            switch request.path {
            case "/plain", "/skip": return .init(headers: [("Content-Type", "text/plain")], body: list)
            case "/short": return .init(headers: [("Content-Type", "text/plain")], body: Data("#EXTM3U".utf8))
            default: return .init(headers: [("Content-Type", "text/plain"), ("Content-Encoding", "gzip")], body: gzip)
            }
        }
        defer { files.stop() }
        let looking = Looking()
        let proxy = WebProxyServer(key: try WebProxyKey(), credential: WebProxyCredential(), handler: looking)
        proxy.addresses["files.test"] = "127.0.0.1"
        try await proxy.start()
        defer { proxy.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [proxy.configuration(uid: 1)]
        let session = URLSession(configuration: configuration)
        for (path, whole) in [("/plain", list), ("/short", Data("#EXTM3U".utf8)), ("/gzip", list), ("/skip", list)] {
            let (data, _) = try await session.data(from: URL(string: "http://files.test:\(files.port)\(path)")!)
            XCTAssertEqual(data, whole, path)
        }
        let seen = looking.lock.withLock { looking.seen }
        XCTAssertEqual(seen["/plain"], list.prefix(512))
        XCTAssertEqual(seen["/short"], Data("#EXTM3U".utf8))
        XCTAssertEqual(seen["/gzip"], list.prefix(512))
        XCTAssertNil(seen["/skip"])
    }

    func testItKnowsWhetherItStillListens() async throws {
        var listening = await proxy.isListening()
        XCTAssertTrue(listening)
        proxy.stop()
        listening = await proxy.isListening()
        XCTAssertFalse(listening)
    }

    func testNavigationsAreKnownWithAndWithoutFetchMetadata() {
        func request(_ fields: [(String, String)]) -> WebProxyRequest {
            WebProxyRequest(uid: 1, url: "http://a.test/f", method: "GET", fields: fields.map { .init($0.0, $0.1) })
        }
        XCTAssertTrue(request([("Sec-Fetch-Dest", "document")]).navigation)
        XCTAssertTrue(request([("Sec-Fetch-Dest", "iframe")]).navigation)
        XCTAssertFalse(request([("Sec-Fetch-Dest", "empty"), ("Accept", "text/html")]).navigation)
        // Plain HTTP: WebKit leaves out fetch metadata, a navigation still asks for HTML first.
        XCTAssertTrue(request([("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8")]).navigation)
        XCTAssertFalse(request([("Accept", "*/*")]).navigation)
        XCTAssertFalse(request([]).navigation)
    }

    /// A page that asks how large a file is before it fetches it.
    func testHeadSaysHowLongTheFileIs() async throws {
        var request = URLRequest(url: url("/file.bin"))
        request.httpMethod = "HEAD"
        let (data, response) = try await session().data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), "300000")
        XCTAssertTrue(data.isEmpty)
        let (whole, _) = try await session().data(from: url("/page.html"))
        XCTAssertEqual(String(decoding: whole, as: UTF8.self), "<p>hi</p>")
    }

    func testResponsesPassAndTheHandlerSeesThem() async throws {
        let (data, response) = try await session().data(from: url("/page.html"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "<p>hi</p>")
        XCTAssertNil((response as? HTTPURLResponse)?.value(forHTTPHeaderField: webProxyTakenField))
        let seen = handler.lock.withLock { handler.seen }
        XCTAssertEqual(seen.map(\.url), [url("/page.html").absoluteString])
        XCTAssertEqual(seen.first?.status, 200)
        XCTAssertEqual(seen.first?.type, "text/html")
    }

    func testATakenResponseGoesToTheSinkAndIsAskedForOnce() async throws {
        let sink = Sink()
        handler.take = { $0.url.hasSuffix("/file.bin") ? sink : nil }
        do {
            let (data, response) = try await session().data(from: url("/file.bin"))
            // The client gets the head with the marker and no body.
            XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: webProxyTakenField), "1")
            XCTAssertLessThan(data.count, payload.count)
        } catch {
            // Or an error: the connection closed before the body ended.
        }
        await wait(sink)
        XCTAssertEqual(sink.data, payload)
        XCTAssertNotNil(sink.ended)
        XCTAssertNil(sink.ended ?? nil)
        XCTAssertEqual(server.requests.filter { $0.path == "/file.bin" }.count, 1)
        // The proxy goes on carrying other requests.
        let (page, _) = try await session().data(from: url("/page.html"))
        XCTAssertEqual(page.count, 9)
    }

    func testAPostIsSentOnceWhenTaken() async throws {
        let sink = Sink()
        handler.take = { $0.method == "POST" ? sink : nil }
        var request = URLRequest(url: url("/export"))
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 65, count: 1234)
        _ = try? await session().data(for: request)
        await wait(sink)
        XCTAssertEqual(String(decoding: sink.data, as: UTF8.self), "a,b\n1234\n")
        XCTAssertEqual(server.requests.filter { $0.path == "/export" }.count, 1)
    }

    /// The background route (Indium, plan section 10): the app answers a form itself, so it sees the
    /// body; the server never gets the request.
    func testTheAnswerSeesAFormsBody() async throws {
        let seen = NSLock()
        var bodies: [Data?] = []
        handler.answers = { request in
            guard request.url.hasSuffix("/export") else { return nil }
            seen.withLock { bodies.append(request.body) }
            return WebProxyAnswer(status: 201, fields: [.init("Content-Type", "text/plain")],
                                  body: AsyncThrowingStream { $0.yield(Data("from the app".utf8)); $0.finish() })
        }
        var request = URLRequest(url: url("/export"))
        request.httpMethod = "POST"
        request.httpBody = Data("a=1&b=%E4%B8%AD".utf8)
        let (data, response) = try await session().data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "from the app")
        XCTAssertEqual(seen.withLock { bodies }, [Data("a=1&b=%E4%B8%AD".utf8)])
        XCTAssertTrue(server.requests.filter { $0.path == "/export" }.isEmpty)
        _ = try await session().data(from: url("/page.html"))
        XCTAssertEqual(seen.withLock { bodies }.count, 1, "a GET without a body is not answered here")
    }

    func testCancellingATakenResponseEndsIt() async throws {
        let sink = Sink()
        handler.take = { _ in sink }
        server.stop()
        // A server that sends the head and then stalls.
        server = try TestHTTPServer { _ in
            .init(headers: [("Content-Type", "application/zip")], body: Data(repeating: 1, count: 100_000), stallAfter: 1000, stallSeconds: 5)
        }
        _ = try? await session().data(from: url("/slow.zip"))
        for _ in 0..<200 where sink.lock.withLock({ sink.cancel == nil }) { try await Task.sleep(nanoseconds: 10_000_000) }
        sink.lock.withLock { sink.cancel }?()
        await wait(sink)
        XCTAssertTrue(sink.done)
        XCTAssertNotNil(sink.ended ?? nil, "a cancelled transfer ends with an error")
    }

    /// Why a page did not load, for the browser's own message: WebKit only sees its connection close.
    func testWhyANavigationFailedIsKnownOnPlainHTTPToo() async throws {
        var request = URLRequest(url: url("/page.html"))
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        _ = try await session().data(for: request)
        XCTAssertNil(proxy.failure(for: request.url!.absoluteString))
        server.stop()
        _ = try? await session().data(for: request)
        XCTAssertEqual(proxy.failure(for: request.url!.absoluteString), .cannotConnectToHost)
        let picture = url("/picture.png")
        _ = try? await session().data(from: picture)
        XCTAssertNil(proxy.failure(for: picture.absoluteString), "only pages and frames are kept")
    }

    /// A page that leaves in the middle of a response: the proxy stops reading it from the server.
    func testAResponseThePageNoLongerWantsStopsAtTheServer() async throws {
        server.stop()
        let size = 200 << 20
        server = try TestHTTPServer { _ in .init(headers: [("Content-Type", "application/zip")], body: Data(count: size)) }
        let (bytes, _) = try await session().bytes(from: url("/large.zip"))
        for try await _ in bytes.prefix(1000) {}
        bytes.task.cancel()
        var last = -1
        for _ in 0..<100 where last != server.bytesSent {
            last = server.bytesSent
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertGreaterThan(last, 1000)
        XCTAssertLessThan(last, size / 2, "the rest is not fetched for nobody")
    }

    /// The application's own answer is not read further either.
    func testAnAnswerThePageNoLongerWantsStops() async throws {
        let lock = NSLock()
        var made = 0
        handler.answers = { _ in
            WebProxyAnswer(status: 200, fields: [.init("Content-Type", "application/zip")], body: AsyncThrowingStream {
                lock.withLock { made += 1 }
                return made > 3000 ? nil : Data(count: 64 << 10)
            })
        }
        let (bytes, _) = try await session().bytes(from: url("/large.zip"))
        for try await _ in bytes.prefix(1000) {}
        bytes.task.cancel()
        var last = -1
        for _ in 0..<100 where last != lock.withLock({ made }) {
            last = lock.withLock { made }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertLessThan(last, 1500)
    }
}
