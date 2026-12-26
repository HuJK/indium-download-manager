import Compression
import Network
import XCTest
@testable import DMProxy
@testable import DMSniff
import DMTestSupport

/// Indium: content codings through the proxy. A taken-over body reaches the app as the file the
/// server meant, a page gets the coding WebKit undoes, and a WebSocket's answer keeps no HttpOnly
/// cookie for the page.
final class WebProxyEncodingTests: XCTestCase {
    let payload = Data((0..<200_000).map { UInt8(($0 * 7 + $0 / 255) % 251) })

    // MARK: Encoders for the tests (Compression encodes raw deflate and Brotli)

    static func encode(_ data: Data, _ algorithm: compression_algorithm) -> Data {
        let capacity = data.count + 4096
        let out = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { out.deallocate() }
        let count = data.withUnsafeBytes {
            compression_encode_buffer(out, capacity, $0.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, algorithm)
        }
        return Data(bytes: out, count: count)
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
        }
        return ~crc
    }

    static func gzip(_ data: Data, name: String? = nil) -> Data {
        var out = Data([0x1f, 0x8b, 8, name == nil ? 0 : 0x08, 0, 0, 0, 0, 0, 3])
        if let name { out.append(Data(name.utf8)); out.append(0) }
        out.append(encode(data, COMPRESSION_ZLIB))
        for value in [crc32(data), UInt32(truncatingIfNeeded: data.count)] {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    static func zlib(_ data: Data) -> Data {
        var out = Data([0x78, 0x9c])
        out.append(encode(data, COMPRESSION_ZLIB))
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        withUnsafeBytes(of: (b << 16 | a).bigEndian) { out.append(contentsOf: $0) }
        return out
    }

    /// Feeds `data` in pieces of `size` bytes.
    private func decode(_ data: Data, _ coding: String, pieces size: Int) throws -> Data {
        let decoder = try XCTUnwrap(WebProxyContentDecoder(coding))
        var out = Data()
        var at = 0
        while at < data.count {
            out.append(try decoder.feed(data.subdata(in: at..<min(at + size, data.count))))
            at += size
        }
        out.append(try decoder.finish())
        return out
    }

    // MARK: The decoder

    func testEachCodingDecodesInAnyPieces() throws {
        let cases: [(String, Data)] = [
            ("gzip", Self.gzip(payload)),
            ("gzip", Self.gzip(payload, name: "file.bin")),
            ("deflate", Self.zlib(payload)),
            ("deflate", Self.encode(payload, COMPRESSION_ZLIB)), // bare deflate, as some servers send
            ("br", Self.encode(payload, COMPRESSION_BROTLI)),
        ]
        for (coding, data) in cases {
            for size in [1, 7, 4096, data.count] {
                XCTAssertEqual(try decode(data, coding, pieces: size), payload, "\(coding) in pieces of \(size)")
            }
        }
    }

    func testTwoGzipMembersMakeOneBody() throws {
        let first = payload.prefix(1000), second = payload.suffix(5000)
        let data = Self.gzip(Data(first)) + Self.gzip(Data(second))
        for size in [1, 13, data.count] {
            XCTAssertEqual(try decode(data, "gzip", pieces: size), Data(first) + Data(second))
        }
    }

    func testCutOrBrokenDataIsAnError() throws {
        let gz = Self.gzip(payload)
        XCTAssertThrowsError(try decode(gz.prefix(gz.count / 2), "gzip", pieces: 999))
        var broken = gz
        broken[0] = 0x00
        XCTAssertThrowsError(try decode(broken, "gzip", pieces: 999))
        let br = Self.encode(payload, COMPRESSION_BROTLI)
        XCTAssertThrowsError(try decode(br.prefix(br.count / 2), "br", pieces: 999))
        XCTAssertNil(WebProxyContentDecoder("zstd"))
    }

    func testWhatTheProxyAsksFor() {
        XCTAssertEqual(WebProxyContentCoding.acceptable("gzip, deflate, br, zstd"), "gzip, deflate, br")
        XCTAssertEqual(WebProxyContentCoding.acceptable("zstd;q=1.0, br;q=0.9"), "br;q=0.9")
        XCTAssertNil(WebProxyContentCoding.acceptable("zstd, compress"))
        XCTAssertTrue(WebProxyContentCoding.canDecode([.init("Content-Encoding", "gzip")]))
        XCTAssertTrue(WebProxyContentCoding.canDecode([.init("Content-Encoding", "identity")]))
        XCTAssertTrue(WebProxyContentCoding.canDecode([]))
        XCTAssertFalse(WebProxyContentCoding.canDecode([.init("Content-Encoding", "zstd")]))
        XCTAssertFalse(WebProxyContentCoding.canDecode([.init("Content-Encoding", "gzip, br")]))
    }

    // MARK: Through the proxy

    final class Handler: WebProxyHandler, @unchecked Sendable {
        var take: (WebProxyRequest) -> (any WebProxySink)? = { _ in nil }
        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { nil }
        func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool { false }
        func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
            take(request).map { .take($0) } ?? .pass
        }
    }

    func testATakenCompressedResponseReachesTheSinkDecoded() async throws {
        let gz = Self.gzip(payload), payload = self.payload
        let server = try TestHTTPServer { request in
            switch request.path {
            case "/file.bin":
                return .init(headers: [("Content-Type", "application/octet-stream"), ("Content-Encoding", "gzip")], body: gz)
            default:
                // What the proxy asked for.
                return .init(headers: [("Content-Type", "text/plain")], body: Data((request.headers["accept-encoding"] ?? "-").utf8))
            }
        }
        let handler = Handler()
        let proxy = WebProxyServer(key: try WebProxyKey(), credential: WebProxyCredential(), handler: handler)
        proxy.addresses["files.test"] = "127.0.0.1"
        try await proxy.start()
        defer { proxy.stop(); server.stop() }
        let sink = WebProxyTests.Sink()
        handler.take = { $0.url.hasSuffix("/file.bin") ? sink : nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [proxy.configuration(uid: 7)]
        let client = URLSession(configuration: configuration)
        let base = "http://files.test:\(server.port)"

        var asked = URLRequest(url: URL(string: base + "/echo")!)
        asked.setValue("zstd, br, gzip", forHTTPHeaderField: "Accept-Encoding")
        let (echo, _) = try await client.data(for: asked)
        XCTAssertEqual(String(decoding: echo, as: UTF8.self), "br, gzip")

        _ = try? await client.data(from: URL(string: base + "/file.bin")!)
        for _ in 0..<300 where !sink.done { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(sink.data.count, payload.count)
        XCTAssertEqual(sink.data, payload)
        XCTAssertNil(sink.ended ?? nil)
        _ = payload
    }

    func testAWebSocketAnswerKeepsItsHttpOnlyCookies() async throws {
        let server = try TestHTTPServer { _ in
            .init(status: 101, headers: [("Upgrade", "websocket"), ("Connection", "Upgrade"),
                                         ("Sec-WebSocket-Accept", "x"),
                                         ("Set-Cookie", "ws=secret; Path=/; HttpOnly"), ("Set-Cookie", "seen=1; Path=/")])
        }
        let credential = WebProxyCredential()
        let proxy = WebProxyServer(key: try WebProxyKey(), credential: credential, handler: Handler())
        proxy.addresses["chat.test"] = "127.0.0.1"
        try await proxy.start()
        defer { proxy.stop(); server.stop() }
        let vault = WebProxyCookieVault(file: nil)
        proxy.keepCookies(vault, for: 7)

        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxy.port)!, using: .tcp)
        let opened = NetworkConnection(connection), stream = WebProxyStream(opened)
        try await opened.open(DispatchQueue(label: "ws-test"))
        defer { stream.close() }
        let authorization = Data("\(credential.user(uid: 7)):\(credential.secret)".utf8).base64EncodedString()
        let authority = "chat.test:\(server.port)"
        stream.write(Data("CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\nProxy-Authorization: Basic \(authorization)\r\n\r\n".utf8))
        let connected = try await stream.head()
        XCTAssertEqual(connected?.status, 200)
        stream.write(WebProxyHead.request(method: "GET", target: "/socket", fields: [
            .init("Host", authority), .init("Upgrade", "websocket"), .init("Connection", "Upgrade"),
            .init("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="), .init("Sec-WebSocket-Version", "13"),
            .init("Origin", "http://\(authority)"),
        ]).serialized)
        let answer = try await stream.head()
        XCTAssertEqual(answer?.status, 101)
        let cookies = answer?.fields.filter { $0.name.lowercased() == "set-cookie" }.map(\.value) ?? []
        XCTAssertEqual(cookies.count, 1)
        XCTAssertTrue(cookies.first?.hasPrefix("seen=1") ?? false)
        XCTAssertEqual(vault.allCookies().map(\.name), ["ws"])
    }
}
