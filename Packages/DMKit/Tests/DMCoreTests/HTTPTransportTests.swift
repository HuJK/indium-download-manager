import DMCore
import DMTestSupport
import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Behaviour every HTTPTransport must have, checked against a real local server. DMCurl's tests run
/// the same cases against CurlTransport.
final class URLSessionTransportTests: XCTestCase {
    private var server: TestHTTPServer!

    override func setUpWithError() throws {
        server = try TestHTTPServer(handler: TransportCases.route)
    }

    override func tearDown() {
        server.stop()
        server = nil
    }

    private func cases() -> TransportCases { TransportCases(transport: URLSessionTransport(), server: server) }

    func testGetReturnsHeadAndBody() async throws { try await cases().getReturnsHeadAndBody() }
    func testMethodHeadersAndBodyAreSent() async throws { try await cases().methodHeadersAndBodyAreSent() }
    func testRedirectIsReturnedNotFollowed() async throws { try await cases().redirectIsReturnedNotFollowed() }
    func testFollowingRedirectsChecksEveryHop() async throws { try await cases().followingRedirectsChecksEveryHop() }
    func testHTTPErrorIsAResponse() async throws { try await cases().httpErrorIsAResponse() }
    func testBodyLimits() async throws { try await cases().bodyLimits() }
    func testCancellingTheReaderStopsTheTransfer() async throws { try await cases().cancellingTheReaderStopsTheTransfer() }
    func testCancellingAtAnyTimeEnds() async throws { try await cases().cancellingAtAnyTimeEnds() }
    func testIdleTimeout() async throws {
        #if !canImport(Darwin)
        // FoundationNetworking does not treat timeoutInterval as an idle timeout once the body flows.
        // Linux builds use CurlTransport, which does (see DMCurl's tests).
        throw XCTSkip("FoundationNetworking's timeoutInterval is not an idle timeout")
        #else
        try await cases().idleTimeout()
        #endif
    }
    func testASlowReaderHoldsTheConnection() async throws { try await TransportCases(transport: URLSessionTransport(holds: true), server: server).aSlowReaderHoldsTheConnection(idle: 10) }
    func testConnectionRefused() async throws {
        #if os(Windows)
        // It does not hear there that nobody listens, and waits a minute. CurlTransport is what the app has there.
        throw XCTSkip("FoundationNetworking does not see a refused connection on Windows")
        #else
        try await cases().connectionRefused()
        #endif
    }
}

final class HTTPRedirectRulesTests: XCTestCase {
    func testSeeOtherAndPostRedirectsBecomeGet() {
        let post = HTTPRequest(url: URL(string: "https://a.test/form")!, method: "POST",
                               headers: [HTTPHeader("Content-Type", "text/plain"), HTTPHeader("Authorization", "x")],
                               body: Data("b".utf8))
        let next = HTTPRedirects.nextRequest(after: post, status: 302, to: URL(string: "https://a.test/done")!)
        XCTAssertEqual(next.method, "GET")
        XCTAssertNil(next.body)
        XCTAssertNil(next.value(forHeader: "content-type"))
        XCTAssertEqual(next.value(forHeader: "authorization"), "x", "same origin keeps Authorization")

        let kept = HTTPRedirects.nextRequest(after: post, status: 307, to: URL(string: "https://b.test/again")!)
        XCTAssertEqual(kept.method, "POST")
        XCTAssertEqual(kept.body, Data("b".utf8))
        XCTAssertNil(kept.value(forHeader: "authorization"), "another origin drops Authorization")
    }

    func testRedirectTargetResolvesRelativeLocations() {
        let response = HTTPResponse(url: URL(string: "https://a.test/dir/page")!, status: 301,
                                    headers: [HTTPHeader("Location", "../other?q=1")], body: .data(Data()))
        XCTAssertEqual(HTTPRedirects.target(of: response)?.absoluteString, "https://a.test/other?q=1")
        let ok = HTTPResponse(url: URL(string: "https://a.test/")!, status: 200,
                              headers: [HTTPHeader("Location", "/x")], body: .data(Data()))
        XCTAssertNil(HTTPRedirects.target(of: ok))
    }

    func testSuggestedFilename() {
        func name(_ disposition: String?, _ url: String = "https://a.test/path/file.bin") -> String? {
            HTTPResponse(url: URL(string: url)!, status: 200,
                         headers: disposition.map { [HTTPHeader("Content-Disposition", $0)] } ?? [],
                         body: .data(Data())).suggestedFilename
        }
        XCTAssertEqual(name(#"attachment; filename="a b.txt""#), "a b.txt")
        XCTAssertEqual(name(#"attachment; filename="a.txt"; filename*=UTF-8''%E4%B8%AD.txt"#), "\u{4E2D}.txt")
        XCTAssertEqual(name(nil), "file.bin")
        XCTAssertNil(name(nil, "https://a.test/"))
    }
}
