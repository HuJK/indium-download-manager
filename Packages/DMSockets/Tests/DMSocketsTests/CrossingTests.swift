import DMCore
import DMCurl
import DMSniff
@testable import DMSockets
import DMTestSupport
import DMWeb
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// Two profiles behind the one proxy that an app's web views have.
final class CrossingTests: XCTestCase {
    private let crossing = Crossing(SocketProxyNetwork(key: SocketProxyKey()))
    private var server: TestHTTPServer!
    private var port: UInt16 = 0

    override func setUp() async throws { server = try TestHTTPServer { .init(body: Data(($0.path + " " + ($0.headers["proxy-authorization"] ?? "-")).utf8)) } }
    override func tearDown() { server.stop() }

    /// Plain HTTP, as a web view asks for it: the whole address, and who it is.
    private func ask(_ profile: Int?, _ url: String, page: Bool = false) async throws -> (head: WebProxyHead?, body: String) {
        let stream = WebProxyStream(link: SocketLink(to: "127.0.0.1", port: port, tls: nil, patience: 5))
        defer { stream.close() }
        try await stream.open()
        var fields: [WebProxyHead.Field] = [.init("Host", "127.0.0.1")]
        if let profile { fields.append(.init("Proxy-Authorization", "Basic " + Data("\(crossing.credential.user(uid: profile)):\(crossing.credential.secret)".utf8).base64EncodedString())) }
        if page { fields += [.init("Accept", "text/html"), .init("Sec-Fetch-Mode", "navigate"), .init("Sec-Fetch-Dest", "document")] }
        stream.write(WebProxyHead.request(method: "GET", target: url, fields: fields).serialized)
        let head = try await stream.head()
        while head?.status == 200, try await stream.fill() {}
        return (head, String(decoding: stream.buffer, as: UTF8.self))
    }

    func testEachGoesItsOwnWay() async throws {
        port = try await crossing.start(failed: {})
        let url = "http://127.0.0.1:\(server.port)/a?b=1"
        crossing.set(.direct, for: 1)
        let straight = try await ask(1, url)
        XCTAssertEqual(straight.head?.status, 200)
        XCTAssertEqual(straight.body, "/a?b=1 -", "who asks stays here")
        let stranger = try await ask(nil, url)
        XCTAssertEqual(stranger.head?.status, 407)
        XCTAssertTrue(stranger.head?.field("Proxy-Authenticate")?.contains(crossing.realm) == true)
        // The second one's proxy is not there: the first one does not mind.
        crossing.set(.proxy(port: 1, user: "u", password: "p"), for: 2)
        let other = try await ask(2, url)
        XCTAssertEqual(other.head?.status, 502)
        let again = try await ask(1, url)
        XCTAssertEqual(again.head?.status, 200)
        XCTAssertEqual(server.requests.count, 2)
    }

    /// Whoever shows the pages hears why there is none, in the way that suits it.
    func testAPageThatDoesNotCome() async throws {
        port = try await crossing.start(failed: {})
        crossing.set(.direct, for: 1)
        let url = "http://no-such-host.invalid/", code = URLError.Code.cannotFindHost
        let said = try await ask(1, url, page: true)
        XCTAssertEqual(said.head?.status, 502)
        XCTAssertEqual(said.head?.field(Crossing.failure), "\(code.rawValue)")

        let heard = Heard()
        crossing.cameToNothing = { heard.add($0.url, $1) }
        let silent = try await ask(1, url, page: true)
        XCTAssertEqual(silent.head?.status, 204, "the page there was stays")
        XCTAssertEqual(heard.all.map(\.url), [url])
        XCTAssertEqual(heard.all.first?.code, code)
        // Of what a page loads nobody hears.
        let part = try await ask(1, url)
        XCTAssertNil(part.head)
        XCTAssertEqual(heard.all.count, 1)
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [(url: String, code: URLError.Code?)] = []
        var all: [(url: String, code: URLError.Code?)] { lock.withLock { said } }
        func add(_ url: String, _ code: URLError.Code?) { lock.withLock { said.append((url, code)) } }
    }
}
