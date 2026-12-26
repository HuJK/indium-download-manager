import CTLS
import DMCore
@testable import DMCurl
@testable import DMSniff
@testable import DMSockets
import DMTestSupport
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// The local proxy on sockets and OpenSSL: a client as a web page's engine is (here libcurl) asks local servers through it.
final class SocketProxyTests: XCTestCase {
    final class Handler: WebProxyHandler, @unchecked Sendable {
        let lock = NSLock()
        var seen: [WebProxyRequest] = []
        var asked: [(url: String, certificate: Data, error: WebProxyDistrust)] = []
        var allow = false
        var take: (WebProxyRequest) -> (any WebProxySink)? = { _ in nil }
        var answers: (WebProxyRequest) -> WebProxyAnswer? = { _ in nil }
        var beginnings: [String: Data] = [:]
        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { answers(request) }
        func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool {
            lock.withLock { asked.append((request.url, certificate, error)); return allow }
        }
        func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
            lock.withLock { seen.append(request) }
            return take(request).map { .take($0) } ?? .pass
        }
        func wantsBeginning(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) -> Bool { true }
        func began(_ request: WebProxyRequest, fields: [WebProxyHead.Field], with bytes: Data) { lock.withLock { beginnings[URL(string: request.url)!.path] = bytes } }
    }

    final class Sink: WebProxySink, @unchecked Sendable {
        let lock = NSLock()
        var data = Data(), ended: (any Error)?? = .none, cancel: (@Sendable () -> Void)?
        func begin(cancel: @escaping @Sendable () -> Void) { lock.withLock { self.cancel = cancel } }
        func receive(_ data: Data) { lock.withLock { self.data.append(data) } }
        func finish(_ error: (any Error)?) { lock.withLock { ended = .some(error) } }
        var done: Bool { lock.withLock { ended != nil } }
    }

    /// A server that speaks TLS with a certificate of its own making and answers every request with `reply`.
    final class SecureServer: @unchecked Sendable {
        let listener: SocketListener
        var port: UInt16 { listener.port }
        init(_ key: SocketProxyKey, _ reply: @escaping @Sendable (WebProxyHead) -> String) throws {
            listener = try SocketListener({ link in
                Task {
                    let stream = WebProxyStream(link: link)
                    do {
                        try await (link as! SocketLink).endTLS(key, begun: Data())
                        while let head = try await stream.head() { stream.write(Data(reply(head).utf8)) }
                    } catch {}
                    stream.close()
                }
            }, failed: {})
        }

        /// What it is asked goes to another server, and what that says comes back.
        init(_ key: SocketProxyKey, before port: UInt16) throws {
            listener = try SocketListener({ link in
                Task {
                    let there = WebProxyStream(link: SocketLink(to: "127.0.0.1", port: port, tls: nil, patience: nil))
                    do {
                        try await (link as! SocketLink).endTLS(key, begun: Data())
                        try await there.open()
                    } catch { return link.cancel() }
                    let here = WebProxyStream(link: link)
                    WebProxyStream.pump(here, there)
                    WebProxyStream.pump(there, here)
                }
            }, failed: {})
        }
    }

    private let handler = Handler(), key = SocketProxyKey()
    private var proxy: WebProxyServer!
    private var server: TestHTTPServer!
    private let payload = Data((0..<300_000).map { UInt8($0 % 253) })

    override func setUp() async throws {
        let payload = payload
        server = try TestHTTPServer { request in
            switch request.path.prefix(while: { $0 != "?" }) {
            case "/page.html": .init(headers: [("Content-Type", "text/html")], body: Data("<p>hi</p>".utf8))
            case "/file.bin": .init(headers: [("Content-Type", "application/octet-stream")], body: payload)
            case "/export": .init(headers: [("Content-Type", "text/csv")], body: Data("a,b\n\(request.body.count)\n".utf8))
            case "/fields": .init(body: Data(request.headers.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\n").utf8))
            case "/login": .init(headers: [("Set-Cookie", "sid=secret; Path=/; HttpOnly"), ("Set-Cookie", "ui=1; Path=/")], body: Data("ok".utf8))
            case "/cookie": .init(body: Data((request.headers["cookie"] ?? "").utf8))
            case "/echo": .init(body: request.body)
            case let path:
                if let (coding, body) = ContentDecoderTests.packed[String(path.dropFirst())] {
                    .init(headers: [("Content-Type", "text/plain"), ("Content-Encoding", coding)], body: Data(base64Encoded: body)!)
                } else { .init(status: 404) }
            }
        }
        proxy = WebProxyServer(network: SocketProxyNetwork(key: key), credential: WebProxyCredential(), handler: handler)
        proxy.addresses["files.test"] = "127.0.0.1"
        try await proxy.start()
    }

    override func tearDown() async throws {
        proxy.stop()
        server.stop()
    }

    private func url(_ path: String) -> String { "http://files.test:\(server.port)\(path)" }

    /// The proxy as an address; its password may have a "/".
    private func address(_ uid: Int = 7) -> String {
        let (port, user, password) = proxy.address(uid: uid)
        return "http://\(user):\(password.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)@127.0.0.1:\(port)"
    }

    private func get(_ url: String, uid: Int = 7, _ headers: [String: String] = [:], method: String = "GET", body: Data? = nil, transport: CurlTransport? = nil) async throws -> (HTTPResponse, Data) {
        let request = HTTPRequest(url: URL(string: url)!, method: method, headers: headers.map { HTTPHeader($0.key, $0.value) }, body: body, timeout: 10,
                                  connection: ConnectionOptions(proxy: address(uid), skipVerify: true))
        let response = try await (transport ?? CurlTransport(options: .init(connects: { _, _, _, _ in true }))).send(request)
        return (response, try await response.body.collect(limit: 400 << 20))
    }

    private func wait(_ what: String, _ isSo: () -> Bool) async throws {
        for _ in 0..<500 where !isSo() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(isSo(), what)
    }

    /// Plain HTTP is sent to the proxy itself; who asks stays between the client and the proxy.
    func testPlainRequestsGoThroughAndTheHandlerSeesThem() async throws {
        let (response, data) = try await get(url("/page.html?a=1"))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "<p>hi</p>")
        let seen = try XCTUnwrap(handler.seen.first)
        XCTAssertEqual([seen.url, seen.method, "\(seen.uid)"], [url("/page.html?a=1"), "GET", "7"])
        XCTAssertNil(seen.field("Proxy-Authorization"))
        let (_, fields) = try await get(url("/fields"))
        XCTAssertFalse(String(decoding: fields, as: UTF8.self).lowercased().contains("proxy-"), String(decoding: fields, as: UTF8.self))
        XCTAssertEqual(server.requests.map(\.path).first, "/page.html?a=1")
    }

    func testNobodyElseMayUseIt() async throws {
        let (port, user, _) = proxy.address(uid: 7)
        for proxy in ["http://127.0.0.1:\(port)", "http://\(user):wrong@127.0.0.1:\(port)"] {
            let request = HTTPRequest(url: URL(string: url("/page.html"))!, timeout: 5, connection: ConnectionOptions(proxy: proxy))
            let status = try? await CurlTransport(options: .init(connects: { _, _, _, _ in true })).send(request).status
            XCTAssertEqual(status, 407)
        }
        XCTAssertTrue(server.requests.isEmpty)
    }

    /// libsoup 3.4 asks for a tunnel to the proxy itself when it was sent back for its credential.
    func testTheTunnelIsToTheHostThatIsMeant() async throws {
        let (port, user, password) = proxy.address(uid: 7), stream = WebProxyStream(link: SocketLink(to: "127.0.0.1", port: port, tls: nil, patience: nil, authorities: nil))
        defer { stream.close() }
        try await stream.link.open()
        stream.write(Data("CONNECT 127.0.0.1:\(server.port) HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8))
        let first = try await stream.head()
        XCTAssertEqual(first?.status, 407)
        stream.write(Data("CONNECT 127.0.0.1:\(port) HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nProxy-Authorization: Basic \(Data("\(user):\(password)".utf8).base64EncodedString())\r\n\r\n".utf8))
        let second = try await stream.head()
        stream.write(Data("GET /page.html HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8))
        let answer = try await stream.head()
        XCTAssertEqual([second?.status, answer?.status], [200, 200])
        XCTAssertEqual(server.requests.map(\.path), ["/page.html"])
    }

    /// It reads HTTPS with a certificate of its own, which only this run's key makes.
    func testItReadsHTTPSAndTheApplicationDecidesAboutAnUntrustedCertificate() async throws {
        let theirs = SocketProxyKey()
        let nas = try SecureServer(theirs) { _ in "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nStrict-Transport-Security: max-age=1000\r\nContent-Length: 2\r\n\r\nhi" }
        proxy.addresses["nas.test"] = "127.0.0.1"
        let address = "https://nas.test:\(nas.port)/x"
        do {
            _ = try await get(address, ["Sec-Fetch-Dest": "document"])
            XCTFail("nobody said it is all right")
        } catch {}
        let asked = try XCTUnwrap(handler.asked.first)
        XCTAssertEqual(asked.url, address)
        XCTAssertEqual(asked.error, .untrusted)
        XCTAssertTrue(theirs.carries(asked.certificate))
        XCTAssertFalse(proxy.isOwn(asked.certificate))
        XCTAssertEqual(proxy.failure(for: address), .secureConnectionFailed)
        let facts = try XCTUnwrap(SocketCertificate(asked.certificate))
        XCTAssertEqual(facts.name, "nas.test")
        XCTAssertTrue(facts.isSelfSigned)
        XCTAssertEqual(try XCTUnwrap(facts.validUntil).timeIntervalSinceNow, 397 * 86400, accuracy: 100)

        handler.allow = true
        let (response, data) = try await get(address)
        XCTAssertEqual([response.status, data.count], [200, 2])
        XCTAssertEqual(handler.seen.last?.url, address)
        XCTAssertFalse(proxy.requiresSecure(host: "nas.test"), "a server nobody vouches for cannot ask for HTTPS only")
        handler.allow = false
        proxy.dropConnections(host: "nas.test", port: Int(nas.port))
        let again = try? await get(address)
        XCTAssertNil(again, "taken back")
    }

    /// The certificate it shows is for the host, and by its own key.
    func testItsOwnCertificates() async throws {
        let nas = try SecureServer(SocketProxyKey()) { _ in "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" }
        proxy.addresses["nas.test"] = "127.0.0.1"
        handler.allow = true
        let (port, user, password) = proxy.address(uid: 7), stream = WebProxyStream(link: SocketLink(to: "127.0.0.1", port: port, tls: nil, patience: nil, authorities: nil))
        try await stream.open()
        defer { stream.close() }
        stream.write(Data("CONNECT nas.test:\(nas.port) HTTP/1.1\r\nProxy-Authorization: Basic \(Data("\(user):\(password)".utf8).base64EncodedString())\r\n\r\n".utf8))
        let head = try await stream.head()
        XCTAssertEqual(head?.status, 200)
        let tls = try XCTUnwrap(indium_tls_client("nas.test", nil))
        defer { indium_tls_free(tls) }
        var room = [UInt8](repeating: 0, count: 64 << 10), state = indium_tls_handshake(tls)
        while state == 0 {
            let count = indium_tls_take(tls, &room, Int32(room.count))
            if count > 0 { stream.write(Data(room.prefix(Int(count)))) }
            guard try await stream.fill() else { return XCTFail("it ended") }
            _ = stream.buffer.withUnsafeBytes { indium_tls_give(tls, $0.baseAddress!, Int32($0.count)) }
            stream.buffer.removeAll()
            state = indium_tls_handshake(tls)
        }
        XCTAssertEqual(state, 1)
        let length = indium_tls_certificate(tls, 0, &room, Int32(room.count)), leaf = Data(room.prefix(Int(length)))
        XCTAssertTrue(proxy.isOwn(leaf))
        XCTAssertEqual(SocketCertificate(leaf)?.name, "nas.test")
        XCTAssertEqual(indium_tls_problem(tls), Int32(INDIUM_TLS_UNTRUSTED), "nothing on this computer trusts it")
        XCTAssertFalse(proxy.isOwn(Data("no certificate".utf8)))
    }

    /// Where the system answers only the app itself, that is asked what is trusted, with all the server sent.
    func testTheCallerCanSayWhatIsTrusted() async throws {
        let said = Said()
        let asking = WebProxyServer(network: SocketProxyNetwork(key: key, trust: said.judge), credential: WebProxyCredential(), handler: handler)
        try await asking.start()
        defer { asking.stop() }
        proxy.stop()
        proxy = asking
        proxy.addresses["nas.test"] = "127.0.0.1"
        let theirs = SocketProxyKey(), nas = try SecureServer(theirs) { _ in "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi" }, address = "https://nas.test:\(nas.port)/"
        let (response, _) = try await get(address)
        XCTAssertEqual(response.status, 200)
        XCTAssertTrue(handler.asked.isEmpty, "it is trusted")
        XCTAssertEqual(said.asked.map(\.host), ["nas.test"])
        XCTAssertEqual(said.asked.first?.chain.count, 1)
        XCTAssertTrue(theirs.carries(said.asked.first?.chain.first ?? Data()))
        said.answer = .revoked
        proxy.dropConnections(host: "nas.test", port: Int(nas.port))
        let again = try? await get(address)
        XCTAssertNil(again)
        XCTAssertEqual(handler.asked.first?.error, .revoked)
    }

    private final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(chain: [Data], host: String)] = [], said: WebProxyDistrust?
        var asked: [(chain: [Data], host: String)] { lock.withLock { all } }
        var answer: WebProxyDistrust? { get { lock.withLock { said } } set { lock.withLock { said = newValue } } }
        @Sendable func judge(_ chain: [Data], _ host: String) -> WebProxyDistrust? { lock.withLock { all.append((chain, host)); return said } }
    }

    /// The app's own requests through the proxy take its key, and no other one.
    func testOnlyItsOwnKey() async throws {
        let nas = try SecureServer(SocketProxyKey()) { _ in "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi" }
        proxy.addresses["nas.test"] = "127.0.0.1"
        handler.allow = true
        var request = HTTPRequest(url: URL(string: "https://nas.test:\(nas.port)/")!, timeout: 10, connection: ConnectionOptions(proxy: address()))
        let transport = CurlTransport(options: .init(connects: { _, _, _, _ in true }))
        request.onlyKey = key.hash
        let status = try await transport.send(request).status
        XCTAssertEqual(status, 200)
        request.onlyKey = SocketProxyKey().hash
        do {
            _ = try await CurlTransport(options: .init(connects: { _, _, _, _ in true })).send(request)
            XCTFail("another key was good enough")
        } catch let error as HTTPTransportError { XCTAssertEqual(error.kind, .tls, error.message) }
    }

    /// Large bodies both ways, over TLS on both sides.
    func testALargeBodyOverTLS() async throws {
        let nas = try SecureServer(SocketProxyKey(), before: server.port)
        proxy.addresses["nas.test"] = "127.0.0.1"
        handler.allow = true
        let body = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let (response, data) = try await get("https://nas.test:\(nas.port)/echo", method: "POST", body: body)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(data, body)
    }

    /// The app gets the file, however the server packed it.
    func testTakenResponsesAreUnpacked() async throws {
        for name in ContentDecoderTests.packed.keys.sorted() {
            let sink = Sink()
            handler.take = { _ in sink }
            _ = try? await get(url("/" + name))
            try await wait("\(name) ends") { sink.done }
            XCTAssertNil(sink.ended ?? nil, name)
            XCTAssertEqual(sink.data, ContentDecoderTests.lines, name)
        }
    }

    func testATakenResponseGoesToTheSinkAndIsAskedForOnce() async throws {
        let sink = Sink()
        handler.take = { $0.url.hasSuffix("/file.bin") ? sink : nil }
        let taken = try? await get(url("/file.bin"))
        XCTAssertNotEqual(taken?.1.count, payload.count)
        try await wait("it ends") { sink.done }
        XCTAssertEqual(sink.data, payload)
        XCTAssertNil(sink.ended ?? nil)
        XCTAssertEqual(server.requests.filter { $0.path == "/file.bin" }.count, 1)
        let (_, page) = try await get(url("/page.html"))
        XCTAssertEqual(page.count, 9)
    }

    func testTheAnswerSeesAFormsBody() async throws {
        let bodies = Bodies()
        handler.answers = { request in
            guard request.url.hasSuffix("/answered") else { return nil }
            bodies.add(request.body)
            return WebProxyAnswer(status: 201, fields: [.init("Content-Type", "text/plain")], body: AsyncThrowingStream { $0.yield(Data("from the app".utf8)); $0.finish() })
        }
        let (response, data) = try await get(url("/answered"), method: "POST", body: Data("a=1&b=%E4%B8%AD".utf8))
        XCTAssertEqual(response.status, 201)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "from the app")
        XCTAssertEqual(bodies.all, [Data("a=1&b=%E4%B8%AD".utf8)])
        let (_, sum) = try await get(url("/export"), method: "POST", body: Data(repeating: 65, count: 1_000_000))
        XCTAssertEqual(String(decoding: sum, as: UTF8.self), "a,b\n1000000\n")
    }

    private final class Bodies: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [Data?] = []
        func add(_ body: Data?) { lock.withLock { bodies.append(body) } }
        var all: [Data?] { lock.withLock { bodies } }
    }

    /// The pages of a plug-in never have the HttpOnly cookies.
    func testHttpOnlyCookiesStayWithTheProxy() async throws {
        let vault = WebProxyCookieVault(file: nil)
        proxy.keepCookies(vault, for: 7)
        let (login, _) = try await get(url("/login"), ["Accept": "text/html"])
        XCTAssertEqual(login.headers.filter { $0.name == "set-cookie" }.map(\.value), ["ui=1; Path=/"])
        XCTAssertEqual(vault.allCookies().map(\.name), ["sid"])
        let (_, sent) = try await get(url("/cookie"), ["Accept": "text/html", "Cookie": "ui=1"])
        XCTAssertEqual(Set(String(decoding: sent, as: UTF8.self).components(separatedBy: "; ")), ["ui=1", "sid=secret"])
        let (_, other) = try await get(url("/cookie"), ["Referer": "http://evil.test/", "Cookie": "ui=1"])
        XCTAssertEqual(String(decoding: other, as: UTF8.self), "ui=1")
    }

    func testRefusedByTheRules() async throws {
        let gate = FirewallGate(Firewall()) { _ in NetworkPolicy(allowedHosts: [HostPattern("example.com")]) }
        let guarded = WebProxyServer(network: SocketProxyNetwork(key: key), credential: WebProxyCredential(), handler: handler, gate: gate)
        try await guarded.start()
        defer { guarded.stop() }
        proxy.stop()
        proxy = guarded
        let (response, page) = try await get("http://127.0.0.1:\(server.port)/page.html")
        XCTAssertEqual(response.status, 403)
        XCTAssertTrue(String(decoding: page, as: UTF8.self).contains("<!doctype html>"))
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testWhyAPageDidNotLoadIsKnown() async throws {
        let page = ["Accept": "text/html"]
        _ = try await get(url("/page.html"), page)
        XCTAssertNil(proxy.failure(for: url("/page.html")))
        _ = try? await get("http://no-such-host.invalid/", page)
        XCTAssertEqual(proxy.failure(for: "http://no-such-host.invalid/"), .cannotFindHost)
        server.stop()
        _ = try? await get(url("/page.html"), page)
        XCTAssertEqual(proxy.failure(for: url("/page.html")), .cannotConnectToHost)
    }

    func testItKnowsWhetherItStillListens() async throws {
        var listening = await proxy.isListening()
        XCTAssertTrue(listening)
        proxy.stop()
        listening = await proxy.isListening()
        XCTAssertFalse(listening)
    }

    /// A page that leaves in the middle of a response: the proxy stops reading it from the server.
    func testAResponseThePageNoLongerWantsStopsAtTheServer() async throws {
        server.stop()
        let size = 200 << 20
        server = try TestHTTPServer { _ in .init(headers: [("Content-Type", "application/zip")], body: Data(count: size)) }
        let request = HTTPRequest(url: URL(string: url("/large.zip"))!, timeout: 10, connection: ConnectionOptions(proxy: address()))
        let response = try await CurlTransport(options: .init(connects: { _, _, _, _ in true })).send(request)
        for try await _ in response.body { break }
        response.body.cancel()
        var last = -1
        for _ in 0..<50 where last != server.bytesSent {
            last = server.bytesSent
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertGreaterThan(last, 1000)
        XCTAssertLessThan(last, size / 2, "the rest is not fetched for nobody")
    }

    /// Many at once, over TLS, each whole.
    func testManyLargeAnswersAtOnce() async throws {
        let body = String(repeating: "0123456789abcdef", count: 40_000)
        let nas = try SecureServer(SocketProxyKey()) { _ in "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body }
        proxy.addresses["nas.test"] = "127.0.0.1"
        handler.allow = true
        let transport = CurlTransport(options: .init(connects: { _, _, _, _ in true })), address = "https://nas.test:\(nas.port)/"
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for i in 0..<60 { group.addTask { try await self.get(address + "\(i)", transport: transport).1 == Data(body.utf8) } }
            for try await isWhole in group { XCTAssertTrue(isWhole) }
        }
        XCTAssertEqual(Set(handler.seen.map(\.url)).count, 60)
        XCTAssertEqual(handler.beginnings["/3"], Data(body.utf8.prefix(512)))
    }

    /// Real servers and the system's own trust. No internet unless INDIUM_NETWORK_TESTS=1.
    func testWhatTheSystemTrusts() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["INDIUM_NETWORK_TESTS"] == "1", "set INDIUM_NETWORK_TESTS=1 to run tests that use the internet")
        for (host, wanted) in [("example.com", nil), ("expired.badssl.com", .expired), ("wrong.host.badssl.com", .wrongHost), ("self-signed.badssl.com", .untrusted)] as [(String, WebProxyDistrust?)] {
            let found = Found()
            // Not every connection to these servers comes about.
            for attempt in 1...3 {
                let link = SocketLink(to: host, port: 443, tls: WebProxyTLS(host: host) { _, distrust in found.set(distrust); return true }, patience: 8, authorities: nil)
                defer { link.cancel() }
                do { try await link.open(); break } catch { if attempt == 3 { XCTFail("\(host): \(error)") } }
            }
            XCTAssertEqual(found.value, .some(wanted), host)
        }
    }
    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var said: WebProxyDistrust??
        var value: WebProxyDistrust?? { lock.withLock { said } }
        func set(_ value: WebProxyDistrust?) { lock.withLock { said = .some(value) } }
    }
}
