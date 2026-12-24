import XCTest
@testable import DMCore

/// What an engine can be given, and what the user can change of it in the new-task window.
final class EngineParametersTests: XCTestCase {
    /// "with url/cookie/header filled in, no handle"; "a handle is optional, so a task can be made by hand".
    func testAnAddressOrADownloadUnderWay() throws {
        let http = EngineDeclaration.http
        XCTAssertEqual(http.form(with: nil)?.parameters.map(\.name), ["url", "method", "headers", "cookie", "body"])
        XCTAssertEqual(http.form(with: .response)?.parameters.map(\.name), ["download"], "nothing of the address with it")
        XCTAssertNil(http.form(with: .mediaSource))
        XCTAssertTrue(http.madeByHand)
        XCTAssertEqual(EngineDeclaration.builtins.filter { !$0.madeByHand }.map(\.ref), [.webObject, .webMSE])
        let selector = EngineSelector(), link = [TaskRequest(url: URL(string: "https://a.test/x")!)]
        XCTAssertEqual(try selector.select(.named("builtin/http"), for: link), .chosen(.http))
        XCTAssertEqual(try selector.select(.named("builtin/http"), for: link, handle: .response), .chosen(.http))
        XCTAssertThrowsError(try selector.select(.named("builtin/hls"), for: link, handle: .response), "it has no use for one")
    }

    func testEveryTextCanBeReadAndChanged() {
        var request = TaskRequest(url: URL(string: "https://a.test/x")!, headers: ["Referer": "https://a.test/", "cookie": "a=1", "User-Agent": "UA"],
                                  rawURL: URL(string: "https://a.test/page"))
        XCTAssertEqual(EngineForm.request.parameters.map { request.text(of: $0) },
                       ["https://a.test/x", "GET", "Referer: https://a.test/\nUser-Agent: UA", "a=1", ""])
        XCTAssertEqual(EngineForm.request.parameters.filter { request.fills($0) }.map(\.name), ["url", "headers", "cookie"])
        XCTAssertTrue(request.set(.headers, to: "X-Token: a:b\n\n accept : */* "))
        XCTAssertEqual(request.headers, ["X-Token": "a:b", "accept": "*/*", "cookie": "a=1"], "the cookie has a field of its own")
        XCTAssertTrue(request.set(.cookie, to: " b=2 "))
        XCTAssertEqual(request.text(of: .cookie), "b=2")
        XCTAssertTrue(request.set(.cookie, to: ""))
        XCTAssertEqual(request.headers, ["X-Token": "a:b", "accept": "*/*"])
        XCTAssertTrue(request.set(.method, to: "post"))
        XCTAssertTrue(request.set(.body, to: "x=1"))
        XCTAssertEqual([request.method, request.body], ["POST", "x=1"])
        XCTAssertTrue(request.set(.url, to: "https://b.test/y"))
        XCTAssertEqual(request.url.absoluteString, "https://b.test/y")
        XCTAssertNil(request.rawURL)
        // What cannot be read changes nothing.
        let before = request
        for (parameter, text) in [(EngineParameter.url, "not a link"), (.url, "https://"), (.headers, "no colon"), (.headers, "Cookie: a=1"),
                                  (.headers, "two words: x"), (.method, "GE T")] {
            XCTAssertFalse(request.set(parameter, to: text), "\(parameter.name): \(text)")
        }
        XCTAssertEqual(request, before)
    }
}
