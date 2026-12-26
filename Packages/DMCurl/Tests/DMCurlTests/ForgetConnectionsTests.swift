import DMCore
import DMCurl
import DMTestSupport
import Foundation
import XCTest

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
    private let listener: TestSocket
    private let slow: Bool
    private let lock = NSLock()
    private var accepted = 0, ended = 0, stopped = false

    var connections: Int { lock.withLock { accepted } }
    var closed: Int { lock.withLock { ended } }

    init(slow: Bool = false) throws {
        self.slow = slow
        (listener, port) = try TestSocket.listening()
        Thread { [self] in acceptLoop() }.start()
    }

    func stop() {
        lock.withLock { stopped = true }
        listener.shutDown()
        listener.close()
    }

    private func acceptLoop() {
        while true {
            guard let client = listener.accepted(), !lock.withLock({ stopped }) else { return }
            lock.withLock { accepted += 1 }
            Thread { [self] in serve(client) }.start()
        }
    }

    private func serve(_ client: TestSocket) {
        defer {
            client.close()
            lock.withLock { ended += 1 }
        }
        var pending = Data()
        while true {
            guard let data = client.read(4096) else { return }
            pending.append(data)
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

    private func put(_ client: TestSocket, _ data: Data) -> Bool {
        data.withUnsafeBytes { client.write($0) == $0.count }
    }
}
