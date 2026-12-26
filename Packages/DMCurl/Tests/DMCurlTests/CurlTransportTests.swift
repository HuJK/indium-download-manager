import DMCore
import DMCurl
import DMTestSupport
import Foundation
import XCTest

/// The same cases as DMCore's URLSessionTransportTests, against libcurl.
final class CurlTransportTests: XCTestCase {
    private var server: TestHTTPServer!

    override func setUpWithError() throws {
        server = try TestHTTPServer(handler: TransportCases.route)
    }

    override func tearDown() {
        server.stop()
        server = nil
    }

    private func cases() -> TransportCases { TransportCases(transport: CurlTransport(), server: server) }

    func testGetReturnsHeadAndBody() async throws { try await cases().getReturnsHeadAndBody() }
    func testMethodHeadersAndBodyAreSent() async throws { try await cases().methodHeadersAndBodyAreSent() }
    func testRedirectIsReturnedNotFollowed() async throws { try await cases().redirectIsReturnedNotFollowed() }
    func testFollowingRedirectsChecksEveryHop() async throws { try await cases().followingRedirectsChecksEveryHop() }
    func testHTTPErrorIsAResponse() async throws { try await cases().httpErrorIsAResponse() }
    func testBodyLimits() async throws { try await cases().bodyLimits() }
    func testCancellingTheReaderStopsTheTransfer() async throws { try await cases().cancellingTheReaderStopsTheTransfer() }
    func testCancellingAtAnyTimeEnds() async throws { try await cases().cancellingAtAnyTimeEnds() }
    func testIdleTimeout() async throws { try await cases().idleTimeout() }
    func testASlowReaderHoldsTheConnection() async throws { try await cases().aSlowReaderHoldsTheConnection(idle: 1) }
    func testConnectionRefused() async throws { try await cases().connectionRefused() }

    func testUserAgentAndEmptyPost() async throws {
        let transport = CurlTransport(options: .init(userAgent: "Indium-test/1"))
        let response = try await transport.send(HTTPRequest(url: URL(string: server.baseURL + "/echo")!, method: "POST"))
        _ = try await response.body.collect(limit: 100)
        let seen = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(seen.method, "POST")
        XCTAssertEqual(seen.headers["user-agent"], "Indium-test/1")
        XCTAssertEqual(seen.headers["content-length"], "0")
        XCTAssertNil(seen.headers["expect"])
    }

    func testDefaultUserAgentAndOverride() async throws {
        let url = URL(string: server.baseURL + "/hello")!
        _ = try await CurlTransport().send(HTTPRequest(url: url)).body.collect(limit: 100)
        XCTAssertTrue(server.requests.last?.headers["user-agent"]?.hasPrefix("Indium (libcurl/") == true,
                      server.requests.last?.headers["user-agent"] ?? "none")
        var request = HTTPRequest(url: url)
        request.setHeader("User-Agent", "Plugin/2")
        _ = try await CurlTransport().send(request).body.collect(limit: 100)
        XCTAssertEqual(server.requests.last?.headers["user-agent"], "Plugin/2")
    }

    func testCancellingBeforeTheHeadArrives() async throws {
        let transport = CurlTransport()
        let task = Task { try await transport.send(HTTPRequest(url: URL(string: "http://10.255.255.1/")!, timeout: 30)) }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        let started = Date()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testManyParallelRequests() async throws {
        let transport = CurlTransport(options: .init(maxConnectionsPerHost: 4))
        let url = URL(string: server.baseURL + "/big")!
        let sizes = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let response = try await transport.send(HTTPRequest(url: url))
                    return try await response.body.collect(limit: 1 << 20).count
                }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        XCTAssertEqual(sizes, Array(repeating: TransportCases.big.count, count: 12))
    }
}
