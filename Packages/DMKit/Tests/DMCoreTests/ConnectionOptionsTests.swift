import DMCore
import XCTest

final class ConnectionOptionsTests: XCTestCase {
    func testAProxyIsKeptAsAWholeAddressThatLooksNamesUpItself() {
        XCTAssertEqual(ConnectionOptions.proxy("127.0.0.1:8080"), "http://127.0.0.1:8080")
        XCTAssertEqual(ConnectionOptions.proxy(" socks5://user:p%40ss@tor.test:9050/ "), "socks5h://user:p%40ss@tor.test:9050")
        XCTAssertEqual(ConnectionOptions.proxy("SOCKS4://10.0.0.1"), "socks4a://10.0.0.1")
        XCTAssertEqual(ConnectionOptions.proxy("None"), "none")
        for bad in ["", "ftp://a.test", "http://", "http://a.test/path", "http://a.test?x=1"] { XCTAssertNil(ConnectionOptions.proxy(bad), bad) }
        let endpoint = ConnectionOptions(proxy: "socks5h://[::1]:9050").proxyEndpoint
        XCTAssertEqual(endpoint?.port, 9050)
        XCTAssertEqual(endpoint?.host, "::1")
        XCTAssertNil(ConnectionOptions(proxy: "none").proxyEndpoint)
    }

    func testARequestWritesThemBesideTheRest() throws {
        let read = try JSONDecoder().decode(TaskRequest.self, from: Data(#"{"url":"https://a.test/f","proxy":"socks5://127.0.0.1:9050","fingerprint":"chrome","skipVerify":true}"#.utf8))
        XCTAssertEqual(read.connection, ConnectionOptions(proxy: "socks5h://127.0.0.1:9050", fingerprint: "chrome", skipVerify: true))
        XCTAssertEqual(try JSONDecoder().decode(TaskRequest.self, from: JSONEncoder().encode(read)), read)
        XCTAssertThrowsError(try JSONDecoder().decode(TaskRequest.self, from: Data(#"{"url":"https://a.test/f","proxy":"ftp://x"}"#.utf8)))
        let plain = try JSONEncoder().encode(TaskRequest(url: URL(string: "https://a.test/f")!))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("proxy"))
    }

    func testTheWindowReadsAndWritesThem() {
        var request = TaskRequest(url: URL(string: "https://a.test/f")!)
        XCTAssertFalse(request.set(.proxy, to: "ftp://x"))
        XCTAssertTrue(request.set(.proxy, to: "socks5://127.0.0.1:9050"))
        XCTAssertTrue(request.set(.fingerprint, to: "safari"))
        XCTAssertTrue(request.set(.skipVerify, to: "true"))
        XCTAssertEqual(request.connection, ConnectionOptions(proxy: "socks5h://127.0.0.1:9050", fingerprint: "safari", skipVerify: true))
        for parameter in [EngineParameter.proxy, .fingerprint, .skipVerify] {
            XCTAssertTrue(request.fills(parameter))
            XCTAssertTrue(request.set(parameter, to: ""))
        }
        XCTAssertTrue(request.connection.isEmpty)
    }

    /// Behind a proxy nobody here knows the address: the name decides.
    func testTheFirewallAsksAboutTheNameWhenAProxyLooksItUp() throws {
        let lan = FirewallRules(packets: [.init(endpoints: [try XCTUnwrap(FirewallEndpoint("192.168.0.0/16"))], action: .drop)])
        var named = FirewallRules(packets: [.init(endpoints: [try XCTUnwrap(FirewallEndpoint("10.0.0.0/8"))], action: .allow)], names: [.init(hosts: [try XCTUnwrap(HostPattern("*.good.test"))], action: .allow)])
        named.fallback = .drop
        let policy = NetworkPolicy(layers: [lan, named])
        let good = URL(string: "https://a.good.test/")!, other = URL(string: "https://other.test/")!
        XCTAssertEqual(policy.screen(good), .byAddress)
        XCTAssertEqual(policy.screen(good, proxied: true), .allow)
        XCTAssertEqual(policy.screen(other, proxied: true), .refuse(FirewallError(layer: 4, target: "other.test")))
        XCTAssertEqual(policy.screen(URL(string: "http://192.168.1.1/")!, proxied: true), .refuse(FirewallError(layer: 3, target: "192.168.1.1:80")))
    }

    private struct Echo: HTTPTransport {
        var name: String
        func send(_ request: HTTPRequest) async throws -> HTTPResponse { HTTPResponse(url: request.url, status: 200, headers: [HTTPHeader("by", name)], body: .data(Data())) }
    }

    func testARequestWithOptionsNeverGoesOutWithoutThem() async throws {
        let url = URL(string: "https://a.test/")!
        let both = ConnectionTransport(plain: Echo(name: "plain"), special: Echo(name: "special"))
        let first = try await both.send(HTTPRequest(url: url)), second = try await both.send(HTTPRequest(url: url, connection: ConnectionOptions(proxy: "none")))
        XCTAssertEqual(first.value(forHeader: "by"), "plain")
        XCTAssertEqual(second.value(forHeader: "by"), "special")
        do {
            _ = try await ConnectionTransport(plain: Echo(name: "plain"), special: nil).send(HTTPRequest(url: url, connection: ConnectionOptions(skipVerify: true)))
            XCTFail("went out without it")
        } catch is HTTPTransportError {}
    }
}
