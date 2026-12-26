@testable import DMProxy
@testable import DMSniff
import Network
import XCTest

/// A server whose certificate the device does not trust, as routers and NASes have: the application
/// decides, about that certificate.
final class WebProxyCertificateTests: XCTestCase {
    private final class Handler: WebProxyHandler, @unchecked Sendable {
        let lock = NSLock()
        var allow = false
        var asked: [(url: String, certificate: Data, error: WebProxyDistrust)] = []
        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { nil }
        func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool {
            lock.withLock { asked.append((request.url, certificate, error)); return allow }
        }
    }

    /// An HTTPS server with a certificate of its own making; it asks for HTTPS only.
    private func serve() async throws -> (NWListener, UInt16) {
        let key = try WebProxyKey(), queue = DispatchQueue(label: "self-signed")
        let tls = NWProtocolTLS.Options()
        let identity = try XCTUnwrap(key.identity(host: "nas.test").flatMap { sec_identity_create($0) })
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        let parameters = NWParameters(tls: tls, tcp: .init())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nStrict-Transport-Security: max-age=1000\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi"
                connection.send(content: Data(reply.utf8), contentContext: .finalMessage, completion: .contentProcessed { _ in })
            }
        }
        return (listener, try await WebProxyServer.ready(listener, queue))
    }

    func testTheApplicationDecidesAboutAnUntrustedCertificate() async throws {
        let (listener, port) = try await serve()
        defer { listener.cancel() }
        let handler = Handler(), key = try WebProxyKey()
        let proxy = WebProxyServer(key: key, credential: WebProxyCredential(), handler: handler)
        proxy.addresses["nas.test"] = "127.0.0.1"
        try await proxy.start()
        defer { proxy.stop() }
        final class Trusting: NSObject, URLSessionDelegate {
            let key: WebProxyKey
            init(_ key: WebProxyKey) { self.key = key }
            func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
                guard let trust = challenge.protectionSpace.serverTrust, key.carries(trust) else { return (.performDefaultHandling, nil) }
                return (.useCredential, URLCredential(trust: trust))
            }
        }
        func load() async -> Int? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.proxyConfigurations = [proxy.configuration(uid: 3)]
            let session = URLSession(configuration: configuration, delegate: Trusting(key), delegateQueue: nil)
            return (try? await session.data(from: URL(string: "https://nas.test:\(port)/")!)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
        }
        var status = await load()
        XCTAssertNil(status, "nobody said it is all right")
        let asked = try XCTUnwrap(handler.asked.first)
        XCTAssertEqual(asked.url, "https://nas.test:\(port)/")
        XCTAssertNotNil(SecCertificateCreateWithData(nil, asked.certificate as CFData))
        XCTAssertEqual(asked.error, .untrusted)

        handler.allow = true
        status = await load()
        XCTAssertEqual(status, 200)
        XCTAssertFalse(proxy.requiresSecure(host: "nas.test"), "a server nobody vouches for cannot ask for HTTPS only")
        handler.allow = false
        proxy.dropConnections(host: "nas.test", port: Int(port))
        status = await load()
        XCTAssertNil(status, "taken back")
    }
}
