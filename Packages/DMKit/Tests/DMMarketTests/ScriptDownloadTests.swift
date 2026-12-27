import DMCore
@testable import DMMarket
import XCTest

final class ScriptDownloadTests: XCTestCase {
    /// Answers by path, and says what it was asked.
    private final class Server: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [HTTPRequest] = []
        var requests: [HTTPRequest] { lock.withLock { seen } }

        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            lock.withLock { seen.append(request) }
            func answer(_ status: Int, _ headers: [HTTPHeader] = [], length: Int64? = nil, _ body: String = "") -> HTTPResponse {
                HTTPResponse(url: request.url, status: status, headers: headers, expectedLength: length, body: .data(Data(body.utf8)))
            }
            switch request.url.path {
            case "/a.user.js": return answer(200, length: 6, "script")
            case "/moved": return answer(302, [HTTPHeader("Location", "https://other.test/a.user.js")])
            case "/away": return answer(302, [HTTPHeader("Location", "file:///etc/passwd")])
            case "/again": return answer(302, [HTTPHeader("Location", "/again")])
            // It does not say how much there is.
            case "/long": return answer(200, [], String(repeating: "x", count: 100))
            case "/longer": return answer(200, length: 100, "x")
            default: return answer(404, [], "none")
            }
        }
    }

    private let server = Server()
    private func get(_ path: String, limit: Int = 50) async throws -> String {
        String(decoding: try await ScriptDownload(server).get(URL(string: "https://scripts.test" + path)!, limit: limit), as: UTF8.self)
    }

    func testOneRequestWithoutCookies() async throws {
        let text = try await get("/a.user.js")
        XCTAssertEqual(text, "script")
        XCTAssertEqual(server.requests.map(\.method), ["GET"])
        XCTAssertEqual(server.requests.first?.headers, [])
    }

    func testRedirects() async throws {
        let text = try await get("/moved")
        XCTAssertEqual(text, "script")
        XCTAssertEqual(server.requests.map(\.url.host), ["scripts.test", "other.test"])
        let away = await asyncError { try await self.get("/away") }
        XCTAssertEqual((away as? URLError)?.code, .unsupportedURL)
        let again = await asyncError { try await self.get("/again") }
        XCTAssertEqual((again as? HTTPTransportError)?.kind, .tooManyRedirects)
    }

    func testNoMoreThanTheLimit() async throws {
        for path in ["/long", "/longer"] {
            let error = await asyncError { try await self.get(path) }
            guard case .tooLarge("https://scripts.test" + path, 50)? = error as? UserscriptPackError else { return XCTFail("\(path): \(String(describing: error))") }
        }
        let whole = try await get("/long", limit: 100)
        XCTAssertEqual(whole.count, 100)
    }

    func testWhatTheServerSays() async throws {
        let error = await asyncError { try await self.get("/none") }
        XCTAssertEqual(error?.localizedDescription, "scripts.test responded 404")
        let file = await asyncError { try await ScriptDownload(self.server).get(URL(string: "file:///etc/hosts")!, limit: 50) }
        XCTAssertEqual((file as? URLError)?.code, .unsupportedURL)
    }

    /// As the packer asks for it.
    func testWaiting() throws {
        let download = ScriptDownload(server), fetch: UserscriptPacker.Fetch = download.wait
        XCTAssertEqual(String(decoding: try fetch(URL(string: "https://scripts.test/a.user.js")!, 50), as: UTF8.self), "script")
        XCTAssertThrowsError(try fetch(URL(string: "https://scripts.test/none")!, 50))
    }
}
