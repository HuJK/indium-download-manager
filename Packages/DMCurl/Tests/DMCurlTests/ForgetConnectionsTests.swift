import DMCore
import DMCurl
import Foundation
import XCTest
#if canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

/// After the app was suspended, connections kept for reuse are not used again (iOS may have taken them back), and
/// what is running goes on.
final class ForgetConnectionsTests: XCTestCase {
    func testAfterASuspensionNewRequestsUseNewConnections() async throws {
        let server = try KeepAliveServer()
        defer { server.stop() }
        let transport = CurlTransport()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))
        func get() async throws -> String {
            let response = try await transport.send(HTTPRequest(url: url))
            return String(decoding: try await response.body.collect(limit: 1 << 20), as: UTF8.self)
        }
        let first = try await get(), second = try await get()
        XCTAssertEqual([first, second], ["hi", "hi"])
        XCTAssertEqual(server.connections, 1, "kept and used again")

        CurlTransport.forgetConnections()
        let third = try await get(), fourth = try await get()
        XCTAssertEqual([third, fourth], ["hi", "hi"])
        XCTAssertEqual(server.connections, 2, "one new connection, used again in turn")
        try await waitUntil { server.closed == 1 }
    }

    /// A download that runs while the app comes back is not cut.
    func testWhatRunsGoesOn() async throws {
        let server = try KeepAliveServer(slow: true)
        defer { server.stop() }
        let transport = CurlTransport()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))
        let response = try await transport.send(HTTPRequest(url: url))
        CurlTransport.forgetConnections()
        let other = try await transport.send(HTTPRequest(url: url))
        let both = try await [response.body.collect(limit: 1 << 20).count, other.body.collect(limit: 1 << 20).count]
        XCTAssertEqual(both, [KeepAliveServer.slowSize, KeepAliveServer.slowSize])
        XCTAssertEqual(server.connections, 2)
    }

    /// Nobody keeps the transport while its answer is still read.
    func testAnAnswerOutlivesItsTransport() async throws {
        let server = try KeepAliveServer(slow: true)
        defer { server.stop() }
        let response = try await CurlTransport().send(HTTPRequest(url: XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))))
        let count = try await response.body.collect(limit: 1 << 20).count
        XCTAssertEqual(count, KeepAliveServer.slowSize)
        try await waitUntil { server.closed == 1 }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// HTTP/1.1 on 127.0.0.1 that keeps connections open and counts them. Each request gets "hi", or, `slow`, 64 KB
/// over half a second.
private final class KeepAliveServer: @unchecked Sendable {
    static let slowSize = 64 * 1024
    let port: UInt16
    private let listener: Int32
    private let slow: Bool
    private let lock = NSLock()
    private var accepted = 0, ended = 0, stopped = false

    var connections: Int { lock.withLock { accepted } }
    var closed: Int { lock.withLock { ended } }

    init(slow: Bool = false) throws {
        self.slow = slow
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)
        Thread { [self] in acceptLoop() }.start()
    }

    func stop() {
        lock.withLock { stopped = true }
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func acceptLoop() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0, !lock.withLock({ stopped }) else { return }
            lock.withLock { accepted += 1 }
            Thread { [self] in serve(client) }.start()
        }
    }

    private func serve(_ client: Int32) {
        defer {
            close(client)
            lock.withLock { ended += 1 }
        }
        var buffer = [UInt8](repeating: 0, count: 4096), pending = Data()
        while true {
            let count = recv(client, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            pending.append(contentsOf: buffer[..<count])
            while let end = pending.range(of: Data("\r\n\r\n".utf8)) {
                pending.removeSubrange(..<end.upperBound)
                let body = slow ? Data(repeating: 0x61, count: Self.slowSize) : Data("hi".utf8)
                guard put(client, Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n".utf8)) else { return }
                if slow {
                    for part in stride(from: 0, to: body.count, by: body.count / 8) {
                        Thread.sleep(forTimeInterval: 0.06)
                        guard put(client, body[part..<min(part + body.count / 8, body.count)]) else { return }
                    }
                } else if !put(client, body) {
                    return
                }
            }
        }
    }

    private func put(_ client: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { send(client, $0.baseAddress!, $0.count, 0) == $0.count }
    }
}
