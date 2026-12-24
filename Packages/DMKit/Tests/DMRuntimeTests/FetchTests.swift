import DMCore
import DMRuntime
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class FetchTests: XCTestCase {
    private var host: JSRuntimeHost!

    override func setUp() {
        super.setUp()
        StubTransport.reset()
        let policy = NetworkPolicy(allowedHosts: [HostPattern("api.example.test"), HostPattern("*.cdn.test")])
        host = JSRuntimeHost(configuration: JSRuntimeConfiguration(
            defaultTimeout: 10, network: policy, transport: StubTransport()))
    }

    override func tearDown() {
        host.close()
        host = nil
        super.tearDown()
    }

    private func expectTypeError(_ script: String, file: StaticString = #filePath, line: UInt = #line) async -> String? {
        do {
            _ = try await host.evaluate(script)
            XCTFail("expected a TypeError", file: file, line: line)
        } catch let JSRuntimeError.exception(e) {
            XCTAssertEqual(e.name, "TypeError", file: file, line: line)
            return e.message
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
        return nil
    }

    func testHowToConnectGoesToTheTransport() async throws {
        StubTransport.stubJSON("https://api.example.test/", "{}")
        _ = try await host.evaluate("fetch('https://api.example.test/', { proxy: 'socks5://127.0.0.1:9050', fingerprint: 'safari', skipVerify: true })")
        XCTAssertEqual(StubTransport.requests.last?.connection, ConnectionOptions(proxy: "socks5h://127.0.0.1:9050", fingerprint: "safari", skipVerify: true))
        _ = await expectTypeError("fetch('https://api.example.test/', { proxy: 'ftp://127.0.0.1' })")
    }

    func testAllowedHost() async throws {

        StubTransport.stubJSON("https://api.example.test/data.json?q=1", #"{"items":[1,2]}"#, headers: ["X-Reply": "yes"])
        let value = try await host.evaluate("""
        (async () => {
          const res = await fetch('https://api.example.test/data.json?q=1', {
            headers: { 'X-Token': 'abc', Cookie: 'sid=1' },
          });
          return { status: res.status, ok: res.ok, url: res.url, reply: res.headers.get('x-reply'),
                   type: res.headers.get('content-type'), json: await res.json(), redirected: res.redirected };
        })()
        """)
        XCTAssertEqual(value["status"], 200)
        XCTAssertEqual(value["ok"], true)
        XCTAssertEqual(value["url"], "https://api.example.test/data.json?q=1")
        XCTAssertEqual(value["reply"], "yes")
        XCTAssertEqual(value["type"], "application/json")
        XCTAssertEqual(value["json"], ["items": [1, 2]])
        XCTAssertEqual(value["redirected"], false)
        let seen = try XCTUnwrap(StubTransport.requests.first)
        XCTAssertEqual(seen.headers["x-token"], "abc")
        XCTAssertEqual(seen.headers["cookie"], "sid=1")
    }

    func testPostBodiesAndBinaryResponse() async throws {

        StubTransport.stub("https://img.cdn.test/upload", .init(status: 201, body: Data([0, 1, 2, 255])))
        let value = try await host.evaluate("""
        (async () => {
          const a = await fetch('https://img.cdn.test/upload', { method: 'post', body: new URLSearchParams({ x: 'a b' }) });
          const bytes = new Uint8Array(await a.arrayBuffer());
          const b = await fetch('https://img.cdn.test/upload', { method: 'PUT', body: new Uint8Array([9, 8, 7]) });
          return { status: a.status, bytes: Array.from(bytes), second: b.status };
        })()
        """)
        XCTAssertEqual(value["status"], 201)
        XCTAssertEqual(value["bytes"], [0, 1, 2, 255])
        let requests = StubTransport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].method, "POST")
        XCTAssertEqual(String(decoding: requests[0].body, as: UTF8.self), "x=a+b")
        XCTAssertEqual(requests[0].headers["content-type"], "application/x-www-form-urlencoded;charset=UTF-8")
        XCTAssertEqual(requests[1].method, "PUT")
        XCTAssertEqual(requests[1].body, Data([9, 8, 7]))
    }

    func testDeniedHost() async throws {
        let message = await expectTypeError("fetch('https://evil.test/steal')")
        XCTAssertEqual(message, "network permission denied: evil.test")
        let nonHTTP = await expectTypeError("fetch('file:///etc/passwd')")
        XCTAssertEqual(nonHTTP, "network permission denied: file:///etc/passwd")
        XCTAssertTrue(StubTransport.requests.isEmpty)
    }

    func testRedirectToAllowedHostIsFollowed() async throws {

        StubTransport.stub("https://api.example.test/go", .init(status: 302, headers: ["Location": "https://media.cdn.test/final"]))
        StubTransport.stub("https://media.cdn.test/final", .init(body: Data("done".utf8)))
        let value = try await host.evaluate("""
        (async () => {
          const res = await fetch('https://api.example.test/go');
          const manual = await fetch('https://api.example.test/go', { redirect: 'manual' });
          return [res.status, res.url, res.redirected, await res.text(), manual.status, manual.headers.get('location')];
        })()
        """)
        XCTAssertEqual(value, [200, "https://media.cdn.test/final", true, "done", 302, "https://media.cdn.test/final"])
    }

    func testRedirectToDeniedHostIsRejected() async throws {

        StubTransport.stub("https://api.example.test/bounce", .init(status: 302, headers: ["Location": "https://evil.test/steal"]))
        StubTransport.stub("https://evil.test/steal", .init(body: Data("secret".utf8)))
        let message = await expectTypeError("fetch('https://api.example.test/bounce')")
        XCTAssertEqual(message, "network permission denied: evil.test")

        XCTAssertFalse(StubTransport.requests.contains { $0.url.host == "evil.test" })
    }

    func testAbortAndXMLHttpRequest() async throws {

        StubTransport.stubJSON("https://api.example.test/x", #"{"v":42}"#)
        let value = try await host.evaluate("""
        (async () => {
          const ac = new AbortController();
          const pending = fetch('https://api.example.test/x', { signal: ac.signal });
          ac.abort();
          let abortName;
          try { await pending; } catch (e) { abortName = e.name; }

          const xhr = await new Promise((resolve) => {
            const r = new XMLHttpRequest();
            const states = [];
            r.onreadystatechange = () => states.push(r.readyState);
            r.onloadend = () => resolve({ status: r.status, text: r.responseText, states,
                                          header: r.getResponseHeader('Content-Type'), all: r.getAllResponseHeaders() });
            r.open('GET', 'https://api.example.test/x');
            r.setRequestHeader('Accept', 'application/json');
            r.send();
          });
          const denied = await new Promise((resolve) => {
            const r = new XMLHttpRequest();
            r.onerror = () => resolve('error');
            r.onload = () => resolve('load');
            r.open('GET', 'https://evil.test/');
            r.send();
          });
          const json = await new Promise((resolve) => {
            const r = new XMLHttpRequest();
            r.responseType = 'json';
            r.onload = () => resolve(r.response);
            r.open('GET', 'https://api.example.test/x');
            r.send();
          });
          return { abortName, xhr, denied, json };
        })()
        """)
        XCTAssertEqual(value["abortName"], "AbortError")
        XCTAssertEqual(value["xhr"]?["status"], 200)
        XCTAssertEqual(value["xhr"]?["text"], #"{"v":42}"#)
        XCTAssertEqual(value["xhr"]?["states"], [1, 2, 3, 4])
        XCTAssertEqual(value["xhr"]?["header"], "application/json")
        XCTAssertEqual(value["xhr"]?["all"], "content-type: application/json\r\n")
        XCTAssertEqual(value["denied"], "error")
        XCTAssertEqual(value["json"], ["v": 42])
    }
}
