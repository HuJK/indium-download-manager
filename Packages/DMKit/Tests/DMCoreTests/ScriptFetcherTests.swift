import DMCore
import DMTestSupport
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// A script's request over the portable transport.
final class ScriptFetcherTests: XCTestCase {
    private var server: TestHTTPServer!
    private let big = Data((0..<600_000).map { UInt8($0 % 251) })

    override func setUp() async throws {
        let big = big
        server = try TestHTTPServer { request in
            switch request.path {
            case "/big": return .init(headers: [("Content-Type", "application/zip")], body: big)
            case "/login": return .init(status: 302, headers: [("Location", "/who"), ("Set-Cookie", "in=yes; Path=/; HttpOnly")])
            case "/away": return .init(status: 302, headers: [("Location", "http://elsewhere.test/")])
            default: return .init(headers: [("X-Own", "1"), ("Set-Cookie", "seen=1; Path=/")],
                                  body: Data("\(request.method) \(request.headers["cookie"] ?? "-") \(String(decoding: request.body, as: UTF8.self))".utf8))
            }
        }
    }
    override func tearDown() async throws { server.stop() }

    private func fetch(_ path: String, _ more: [String: Any] = [:], events: ScriptFetcher.Events? = nil) async throws -> (answer: [String: Any], cookies: [HTTPCookie]) {
        let url = URL(string: server.baseURL + path)!
        let json = try JSONSerialization.data(withJSONObject: more.merging(["id": "1", "url": url.absoluteString]) { $1 })
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "a", .value: "1", .domain: "127.0.0.1", .path: "/"]))
        let (answer, cookies) = await ScriptFetcher(try JSONDecoder().decode(UserscriptRequest.self, from: json), url: url, policy: NetworkPolicy(layers: []), network: [], pageHost: "127.0.0.1", cookies: [cookie],
                                                    events: events).run(URLSessionTransport())
        return (try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any]), cookies)
    }
    private func text(_ answer: [String: Any]) -> String { (answer["body"] as? String).flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? "?" }

    func testItGoesWithTheBrowsersCookies() async throws {
        let (answer, cookies) = try await fetch("/who", ["method": "POST", "body": ["text": "hello"]])
        XCTAssertEqual(text(answer), "POST a=1 hello")
        XCTAssertEqual(answer["status"] as? Int, 200)
        XCTAssertTrue((answer["headers"] as? String)?.contains("x-own: 1") == true)
        XCTAssertFalse((answer["headers"] as? String)?.contains("set-cookie") == true)
        XCTAssertEqual(cookies.map(\.name), ["seen"])
        let alone = try await fetch("/who", ["anonymous": true])
        XCTAssertEqual(text(alone.answer), "GET - ")
        XCTAssertTrue(alone.cookies.isEmpty)
    }

    func testRedirects() async throws {
        let (answer, cookies) = try await fetch("/login")
        XCTAssertEqual(text(answer), "GET a=1; in=yes ")
        XCTAssertTrue((answer["finalUrl"] as? String)?.hasSuffix("/who") == true)
        XCTAssertEqual(cookies.map(\.name), ["in", "seen"])
        let manual = try await fetch("/login", ["redirect": "manual"])
        XCTAssertEqual(manual.answer["status"] as? Int, 302)
        let error = try await fetch("/login", ["redirect": "error"])
        XCTAssertEqual(error.answer["error"] as? String, "error")
        // `@connect` does not name that host.
        let away = try await fetch("/away")
        XCTAssertTrue((away.answer["message"] as? String)?.contains("elsewhere.test") == true, "\(away.answer)")
    }

    @MainActor
    func testAStream() async throws {
        var phases: [String] = [], body = Data()
        let (answer, _) = try await fetch("/big", ["stream": true, "events": true]) { event in
            phases.append(event["phase"] as? String ?? "?")
            if let chunk = event["chunk"] as? String { body.append(Data(base64Encoded: chunk)!) }
        }
        XCTAssertEqual(answer["stream"] as? Bool, true)
        XCTAssertEqual(phases.first, "head")
        XCTAssertEqual(phases.last, "end")
        XCTAssertTrue(phases.dropFirst().dropLast().allSatisfy { $0 == "progress" } && phases.count > 3, "\(phases)")
        XCTAssertEqual(body, big)
    }

    func testNobodyThere() async throws {
        server.stop()
        let (answer, _) = try await fetch("/who")
        #if os(Windows)
        // FoundationNetworking does not see a refused connection there, and waits. (The app asks with libcurl.)
        XCTAssertEqual(answer["error"] as? String, "timeout")
        #else
        XCTAssertEqual(answer["error"] as? String, "error")
        #endif
    }
}
