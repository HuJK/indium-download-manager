@testable import DMApple
import DMCore
@testable import DMProxy
@testable import DMSniff
import DMTestSupport
import XCTest

/// Firewall settings where the app's own connections are made: the browser proxy, the tunnel plugin requests
/// take, and downloads the system makes.
final class FirewallConnectionsTests: XCTestCase {
    private struct Gate: WebProxyGate {
        var names: [String: [String]]
        func addresses(for host: String, port: UInt16, uid: Int) async throws -> [String]? {
            guard let found = names[host] else { throw WebProxyRefused("no <\(host)>") }
            return found
        }
    }

    private final class Handler: WebProxyHandler, @unchecked Sendable {
        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { nil }
        func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool { false }
    }

    private var server: TestHTTPServer!

    override func setUp() async throws {
        server = try TestHTTPServer { _ in .init(headers: [("Content-Type", "text/plain")], body: Data("here".utf8)) }
    }

    override func tearDown() async throws {
        server.stop()
        Firewall.shared.apply(FirewallRules())
    }

    private func drop(_ endpoints: String..., names: String...) -> FirewallRules {
        FirewallRules(packets: endpoints.isEmpty ? [] : [.init(endpoints: endpoints.map { FirewallEndpoint($0)! })],
                      names: names.isEmpty ? [] : [.init(hosts: names.map { HostPattern($0) })])
    }

    func testTheGateAsksForNamesThenAddresses() async throws {
        let gate = FirewallGate()
        var found = try await gate.addresses(for: "localhost", port: 80, uid: 0)
        XCTAssertNil(found, "no rules: by name")
        Firewall.shared.apply(drop("10.0.0.0/8", "::1", names: "*.bad.test"))
        found = try await gate.addresses(for: "localhost", port: 80, uid: 0)
        XCTAssertEqual(found, ["127.0.0.1"])
        for host in ["a.bad.test", "10.1.1.1", "::1"] {
            do {
                _ = try await gate.addresses(for: host, port: 80, uid: 0)
                XCTFail(host)
            } catch { XCTAssertTrue(error is WebProxyRefused, "\(error)") }
        }
    }

    /// Each of the proxy's users is held to its own rules besides the app's.
    func testTheGateKnowsWhoAsks() async throws {
        let plugin = NetworkPolicy(allowedHosts: [HostPattern("localhost")])
        let gate = FirewallGate { $0 == 7 ? plugin : nil }
        for (uid, host, ok) in [(7, "localhost", true), (7, "other.test", false), (8, "other.test", true)] {
            do {
                _ = try await gate.addresses(for: host, port: 80, uid: uid)
                XCTAssertTrue(ok, "\(uid) \(host)")
            } catch { XCTAssertFalse(ok, "\(uid) \(host): \(error)") }
        }
    }

    /// Requests under different rules do not share a tunnel: it only hears where to, not who asks.
    func testPluginRequestsKeepToTheirOwnRules() async throws {
        let transport = FirewallTransport(URLSessionTransport.shared, byAddress: FirewallTunnelTransport())
        let url = URL(string: "http://localhost:\(server.port)/")!
        func reached(_ rules: FirewallRules) async -> Bool {
            (try? await transport.send(HTTPRequest(url: url, policy: NetworkPolicy(layers: [rules])))) != nil
        }
        var ok = await reached(FirewallRules(hosts: [HostPattern("127.0.0.1"), HostPattern("::1")])); XCTAssertTrue(ok, "by its addresses")
        ok = await reached(FirewallRules(hosts: [HostPattern("127.0.0.2")])); XCTAssertFalse(ok)
        ok = await reached(FirewallRules(hosts: [HostPattern("127.0.0.1"), HostPattern("::1")])); XCTAssertTrue(ok)
        ok = await reached(FirewallRules(hosts: [HostPattern("other.test")])); XCTAssertFalse(ok)
    }

    /// The tunnel connects to the address the gate gave, and the next one when that fails.
    func testTheTunnelConnectsWhereTheGateSays() async throws {
        let tunnel = WebProxyTunnel(gate: Gate(names: ["site.test": ["127.0.0.2", "127.0.0.1"]]))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [try await tunnel.configuration()]
        configuration.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: configuration)
        let (data, response) = try await session.data(from: URL(string: "http://site.test:\(server.port)/")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, Data("here".utf8))
        do {
            _ = try await session.data(from: URL(string: "http://other.test:\(server.port)/")!)
            XCTFail("reached a refused name")
        } catch {}
        XCTAssertEqual(server.requests.count, 1)
    }

    /// The server ends its connection right after the body: all of it still reaches a client that is
    /// slower than the server.
    func testTheEndOfAResponseIsNotLost() async throws {
        let body = Data((0..<8_000_000).map { UInt8($0 % 251) })
        let big = try TestHTTPServer { _ in .init(body: body) }
        defer { big.stop() }
        let tunnel = WebProxyTunnel(gate: Gate(names: ["site.test": ["127.0.0.1"]]))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [try await tunnel.configuration()]
        let session = URLSession(configuration: configuration)
        for _ in 0..<20 {
            let (data, _) = try await session.data(from: URL(string: "http://site.test:\(big.port)/")!)
            XCTAssertEqual(data.count, body.count)
        }
        withExtendedLifetime(tunnel) {}
    }

    func testAPageThatIsRefusedSaysWhy() async throws {
        let handler = Handler()
        let proxy = WebProxyServer(key: try WebProxyKey(), credential: WebProxyCredential(), handler: handler,
                                   gate: Gate(names: ["site.test": ["127.0.0.1"]]))
        proxy.addresses["elsewhere.test"] = "127.0.0.1"
        try await proxy.start()
        defer { proxy.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [proxy.configuration(uid: 1)]
        let session = URLSession(configuration: configuration)
        let (_, ok) = try await session.data(from: URL(string: "http://site.test:\(server.port)/")!)
        XCTAssertEqual((ok as? HTTPURLResponse)?.statusCode, 200)
        let (page, refused) = try await session.data(from: URL(string: "http://elsewhere.test:\(server.port)/")!)
        XCTAssertEqual((refused as? HTTPURLResponse)?.statusCode, 403)
        XCTAssertTrue(String(decoding: page, as: UTF8.self).contains("no &lt;elsewhere.test>"))
        XCTAssertEqual(server.requests.count, 1)
    }

    /// What a plugin's `fetch` uses in the app.
    func testPluginRequests() async throws {
        let transport = FirewallTransport(URLSessionTransport.shared, byAddress: FirewallTunnelTransport())
        let url = URL(string: "http://localhost:\(server.port)/")!
        Firewall.shared.apply(drop("10.0.0.0/8"))
        let response = try await transport.send(HTTPRequest(url: url))
        XCTAssertEqual(response.status, 200)
        Firewall.shared.apply(drop("127.0.0.0/8", "::1"))
        do {
            _ = try await transport.send(HTTPRequest(url: url))
            XCTFail("went out")
        } catch { XCTAssertEqual((error as? FirewallError)?.layer, 3, "\(error)") }
    }

    @MainActor
    func testDownloadsAreCheckedBeforeTheSystemStartsThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let store = TaskStore(fileURL: layout.tasksFile)
        let engine = URLSessionEngine(store: store, layout: layout, identifier: "firewall", background: false)
        func run(_ url: String) async throws -> TaskEntry {
            let task = DownloadTask.made(of: [ResolvedFile(name: "x.txt", request: TaskRequest(url: URL(string: url)!))])
            store.add(task)
            engine.start(task.id)
            for _ in 0..<200 {
                if let state = store.task(task.id)?.entries.first?.state, [.completed, .failed].contains(state) { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            return try XCTUnwrap(store.task(task.id)?.entries.first)
        }
        Firewall.shared.apply(drop("10.0.0.0/8", "*:49152", names: "bad.test"))
        // Looked up first, then downloaded.
        let ok = try await run("http://localhost:\(server.port)/x")
        XCTAssertEqual(ok.state, .completed, ok.error ?? "")
        for (url, layer) in [("https://bad.test/x", "L4"), ("http://localhost:49152/x", "L3"), ("http://10.0.0.1/x", "L3")] {
            let refused = try await run(url)
            XCTAssertEqual(refused.state, .failed, url)
            XCTAssertTrue(refused.error?.contains(layer) == true, refused.error ?? "")
        }
    }
}
