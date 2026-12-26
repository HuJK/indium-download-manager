import DMCore
@testable import DMCurl
import DMTestSupport
import Foundation
import XCTest
#if canImport(Android)
import Android
#endif

/// What `builtin/libcurl` is for: a proxy of its own, a browser's fingerprint, any certificate; and the firewall,
/// which is asked with the address of every connection.
final class ConnectionOptionsTests: XCTestCase {
    private var server: TestHTTPServer!

    override func setUpWithError() throws { server = try TestHTTPServer(handler: TransportCases.route) }
    override func tearDown() { server.stop() }

    private func get(_ url: String, _ connection: ConnectionOptions, transport: any HTTPTransport = CurlTransport(options: .init(connects: { _, _, _, _ in true })),
                     policy: NetworkPolicy? = nil, headers: [HTTPHeader] = []) async throws -> (Int, String) {
        let response = try await transport.send(HTTPRequest(url: URL(string: url)!, headers: headers, timeout: 10, policy: policy, connection: connection))
        return (response.status, String(decoding: try await response.body.collect(limit: 1 << 20), as: UTF8.self))
    }

    func testASOCKSProxyIsGivenTheNameAndNobodyElseLooksItUp() async throws {
        let proxy = try OneShotServer { read, write in
            // The greeting: the version, and the ways to sign in it knows.
            guard let hello = read(2), hello.first == 5, read(Int(hello[1])) != nil else { return "" }
            write(Data([5, 0]))
            guard let head = read(5), head[3] == 3, let rest = read(Int(head[4]) + 2) else { return "no name" }
            write(Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]))
            var request = Data()
            while !request.suffix(4).elementsEqual(Data("\r\n\r\n".utf8)), let byte = read(1) { request += byte }
            write(Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nonion".utf8))
            return String(decoding: rest.dropLast(2), as: UTF8.self)
        }
        let asked = Asked()
        let transport = CurlTransport(options: .init(connects: { address, port, name, _ in asked.add("\(name) \(address):\(port)"); return true }))
        let answer = try await get("http://hidden.onion/file", ConnectionOptions(proxy: "socks5h://127.0.0.1:\(proxy.port)"), transport: transport)
        XCTAssertEqual(answer.1, "onion")
        XCTAssertEqual(proxy.result, "hidden.onion")
        XCTAssertEqual(asked.all, ["127.0.0.1 127.0.0.1:\(proxy.port)"], "the one connection there is goes to the proxy")
    }

    #if !canImport(Darwin) && !canImport(Android)
    /// The system's libcurl cannot: it says so, and does not go out as itself.
    func testWithoutTheChangedLibcurlThereIsNoFingerprint() async throws {
        do {
            _ = try await get(server.baseURL + "/echo", ConnectionOptions(fingerprint: "chrome"))
            XCTFail("went out")
        } catch let error as HTTPTransportError { XCTAssertEqual(error.kind, .other) }
        XCTAssertTrue(server.requests.isEmpty)
    }
    #else
    func testABrowsersFingerprintIsInTheHandshakeAndTheHeaders() async throws {
        func hello(_ fingerprint: String?) async throws -> Data {
            let listener = try OneShotServer { read, _ in
                guard let head = read(5), let body = read(Int(head[3]) << 8 | Int(head[4])) else { return "" }
                return body.base64EncodedString()
            }
            _ = try? await get("https://127.0.0.1:\(listener.port)/", ConnectionOptions(fingerprint: fingerprint, skipVerify: true))
            return try XCTUnwrap(Data(base64Encoded: listener.result ?? ""))
        }
        /// The cipher suites of a ClientHello.
        func suites(_ hello: Data) -> [UInt16] {
            let bytes = [UInt8](hello), session = 39 + Int(bytes[38]), count = Int(bytes[session]) << 8 | Int(bytes[session + 1])
            return stride(from: session + 2, to: session + 2 + count, by: 2).map { UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]) }
        }
        let plain = suites(try await hello(nil)), chrome = suites(try await hello("chrome")), firefox = suites(try await hello("firefox"))
        XCTAssertEqual(chrome[0] & 0x0f0f, 0x0a0a, "Chrome begins with a value that means nothing (GREASE)")
        XCTAssertNotEqual(plain[0] & 0x0f0f, 0x0a0a)
        XCTAssertNotEqual(firefox, plain)
        XCTAssertNotEqual(firefox, chrome)

        _ = try await get(server.baseURL + "/echo", ConnectionOptions(fingerprint: "chrome"))
        XCTAssertTrue(try XCTUnwrap(server.requests.last?.headers["user-agent"]).contains(" Chrome/"))
        // What the request says goes before the browser's habits.
        _ = try await get(server.baseURL + "/echo", ConnectionOptions(fingerprint: "chrome"), headers: [HTTPHeader("User-Agent", "mine"), HTTPHeader("Referer", "https://a.test/")])
        XCTAssertEqual(server.requests.last?.headers["user-agent"], "mine")
        XCTAssertEqual(server.requests.last?.headers["referer"], "https://a.test/")
        do {
            _ = try await get(server.baseURL + "/echo", ConnectionOptions(fingerprint: "netscape4"))
            XCTFail("there is no such browser")
        } catch let error as HTTPTransportError { XCTAssertTrue(error.message.contains("netscape4"), error.message) }
    }

    #endif

    func testTheFirewallIsAskedWithTheAddressEveryTimeWhileRulesLookAtAddresses() async throws {
        let firewall = Firewall(), port = try XCTUnwrap(URL(string: server.baseURL)?.port)
        let asked = Asked()
        let options = CurlTransport.Options(connects: { address, port, name, policy in
            asked.add("\(address):\(port)")
            return firewall.allows(address, port: port, name: name, within: policy)
        })
        let transport = CurlTransport.guarded(options)
        let url = "http://localhost:\(port)/echo"
        let lan = NetworkPolicy(layers: [FirewallRules(packets: [.init(endpoints: [try XCTUnwrap(FirewallEndpoint("192.168.0.0/16"))], action: .drop)])])
        for _ in 0..<2 { _ = try await get(url, ConnectionOptions(proxy: "none"), transport: transport, policy: lan) }
        XCTAssertGreaterThanOrEqual(asked.all.filter { $0 == "127.0.0.1:\(port)" }.count, 2, "a connection made for someone else is not used again")
        let none = NetworkPolicy(layers: [FirewallRules(packets: [.init(endpoints: [try XCTUnwrap(FirewallEndpoint("127.0.0.0/8")), try XCTUnwrap(FirewallEndpoint("[::1]"))], action: .drop)])])
        do {
            _ = try await get(url, ConnectionOptions(proxy: "none"), transport: transport, policy: none)
            XCTFail("went through")
        } catch let error as FirewallError { XCTAssertEqual(error.target, "localhost:\(port)") }
        // A proxy is a connection like any other.
        do {
            _ = try await get("http://a.test/", ConnectionOptions(proxy: "http://127.0.0.1:\(port)"), transport: transport, policy: none)
            XCTFail("went through")
        } catch let error as FirewallError { XCTAssertEqual(error.target, "127.0.0.1:\(port)") }
    }

    #if os(macOS)
    func testAnyCertificateOnlyWhenAsked() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func openssl(_ arguments: [String]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.currentDirectoryURL = folder
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = Pipe()
            try process.run()
            return process
        }
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "k.pem", "-out", "c.pem", "-days", "2", "-subj", "/CN=localhost"]).waitUntilExit()
        let port = Int.random(in: 20000..<40000)
        let tls = try openssl(["s_server", "-accept", "\(port)", "-key", "k.pem", "-cert", "c.pem", "-www"])
        defer { tls.terminate() }
        // The head is enough: this server hangs up without a word at the end.
        var answer: Int?, failure: (any Error)?
        let transport = CurlTransport(options: .init(connects: { _, _, _, _ in true })), url = URL(string: "https://localhost:\(port)/")!
        for _ in 0..<50 where answer == nil {
            do { answer = try await transport.send(HTTPRequest(url: url, connection: ConnectionOptions(skipVerify: true))).status } catch { failure = error }
            if answer == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertEqual(answer, 200, "\(String(describing: failure))")
        do {
            _ = try await get("https://localhost:\(port)/", ConnectionOptions(proxy: "none"))
            XCTFail("took a certificate nobody vouches for")
        } catch let error as HTTPTransportError { XCTAssertEqual(error.kind, .tls) }
    }
    #endif

    /// Needs the internet: INDIUM_NET_TESTS=1.
    func testTheSystemVouchesForARealSite() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["INDIUM_NET_TESTS"] == "1")
        for fingerprint in [nil, "chrome", "safari", "firefox", "edge"] {
            let answer = try await get("https://example.com/", ConnectionOptions(proxy: "none", fingerprint: fingerprint))
            XCTAssertEqual(answer.0, 200)
            XCTAssertTrue(answer.1.contains("Example Domain"), "unpacked as well, as \(fingerprint ?? "nobody")")
        }
    }
}

private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var all: [String] { lock.withLock { list } }
    func add(_ text: String) { lock.withLock { list.append(text) } }
}

/// Listens on a port of its own, talks to the first who comes, and keeps what `talk` found out.
private final class OneShotServer: @unchecked Sendable {
    let port: UInt16
    private let done = DispatchSemaphore(value: 0)
    private var found: String?
    var result: String? {
        _ = done.wait(timeout: .now() + 5)
        return found
    }

    init(_ talk: @escaping @Sendable (_ read: (Int) -> Data?, _ write: (Data) -> Void) -> String) throws {
        #if canImport(Glibc)
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0 }
        }
        guard bound else { throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: address.sin_port)
        DispatchQueue.global().async { [self] in
            let peer = accept(listener, nil, nil)
            close(listener)
            found = talk({ count in
                var data = Data()
                while data.count < count {
                    var buffer = [UInt8](repeating: 0, count: count - data.count)
                    let got = recv(peer, &buffer, buffer.count, 0)
                    guard got > 0 else { return nil }
                    data += buffer[..<got]
                }
                return data
            }, { data in data.withUnsafeBytes { _ = send(peer, $0.baseAddress!, $0.count, 0) } })
            close(peer)
            done.signal()
        }
    }
}
