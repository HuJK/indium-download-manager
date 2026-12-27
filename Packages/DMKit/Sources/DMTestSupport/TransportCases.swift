import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A failed check in the shared cases. XCTest reports a thrown error as a test failure.
public struct CaseFailure: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String, file: StaticString = #filePath, line: UInt = #line) {
        self.description = "\(file):\(line): \(description)"
    }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    if a != b { throw CaseFailure("\(a) != \(b) \(message)", file: file, line: line) }
}

func expectNil<T>(_ a: T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    if let a { throw CaseFailure("\(a) is not nil \(message)", file: file, line: line) }
}

func expectLess<T: Comparable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    if !(a < b) { throw CaseFailure("\(a) is not less than \(b) \(message)", file: file, line: line) }
}

/// The shared cases. `route` is the server side.
public struct TransportCases {
    public let transport: any HTTPTransport
    public let server: TestHTTPServer

    public init(transport: any HTTPTransport, server: TestHTTPServer) {
        self.transport = transport
        self.server = server
    }

    static let large = Data((0..<(48 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 13) })
    public static let big = Data((0..<300_000).map { UInt8($0 % 251) })

    @Sendable public static func route(_ request: TestHTTPServer.Request) -> TestHTTPServer.Reply {
        switch request.path {
        case "/hello":
            return .init(headers: [("Content-Type", "text/plain"), ("X-Reply", "yes")], body: Data("hello".utf8))
        case "/echo":
            return .init(headers: [("X-Method", request.method)], body: request.body)
        case "/redirect":
            return .init(status: 302, headers: [("Location", "/hello")], body: Data("moved".utf8))
        case "/missing":
            return .init(status: 404, body: Data("nope".utf8))
        case "/big":
            return .init(body: big)
        case "/large":
            // As fast as a good network. All at once it is here before anybody could say that it is too much.
            return .init(body: large, rate: 100 << 20)
        case "/stall":
            return .init(body: big, stallAfter: 1000, stallSeconds: 4)
        default:
            return .init(status: 500)
        }
    }

    private func url(_ path: String) -> URL { URL(string: server.baseURL + path)! }

    public func getReturnsHeadAndBody() async throws {
        let response = try await transport.send(HTTPRequest(url: url("/hello")))
        try expectEqual(response.status, 200)
        try expectEqual(response.url, url("/hello"))
        try expectEqual(response.value(forHeader: "X-Reply"), "yes")
        try expectEqual(response.expectedLength, 5)
        let body = try await response.body.collect(limit: 100)
        try expectEqual(String(decoding: body, as: UTF8.self), "hello")
    }

    public func methodHeadersAndBodyAreSent() async throws {
        let request = HTTPRequest(url: url("/echo"), method: "PUT",
                                  headers: [HTTPHeader("X-Token", "abc"), HTTPHeader("Content-Type", "text/plain")],
                                  body: Data("payload".utf8))
        let response = try await transport.send(request)
        try expectEqual(response.value(forHeader: "x-method"), "PUT")
        let collected = try await response.body.collect(limit: 100)
        try expectEqual(collected, Data("payload".utf8))
        guard let seen = server.requests.last else { throw CaseFailure("no request reached the server") }
        try expectEqual(seen.method, "PUT")
        try expectEqual(seen.headers["x-token"], "abc")
        try expectNil(seen.headers["cookie"])
    }

    public func redirectIsReturnedNotFollowed() async throws {
        let response = try await transport.send(HTTPRequest(url: url("/redirect")))
        try expectEqual(response.status, 302)
        try expectEqual(response.value(forHeader: "location"), "/hello")
        response.body.cancel()
        try expectEqual(server.requests.map(\.path), ["/redirect"])
    }

    public func followingRedirectsChecksEveryHop() async throws {
        let (response, redirects) = try await transport.send(HTTPRequest(url: url("/redirect")))
        try expectEqual(response.status, 200)
        try expectEqual(redirects, 1)
        let collected = try await response.body.collect(limit: 100)
        try expectEqual(collected, Data("hello".utf8))

        struct Refused: Error {}
        do {
            _ = try await transport.send(HTTPRequest(url: url("/redirect"))) { url in
                if url.path == "/hello" { throw Refused() }
            }
            throw CaseFailure("the redirect target should be refused")
        } catch is Refused {}
        try expectEqual(server.requests.map(\.path), ["/redirect", "/hello", "/redirect"])
    }

    public func httpErrorIsAResponse() async throws {
        let response = try await transport.send(HTTPRequest(url: url("/missing")))
        try expectEqual(response.status, 404)
        let collected = try await response.body.collect(limit: 100)
        try expectEqual(collected, Data("nope".utf8))
    }

    public func bodyLimits() async throws {
        let small = try await transport.send(HTTPRequest(url: url("/big")))
        do {
            _ = try await small.body.collect(limit: 1000)
            throw CaseFailure("expected tooLarge")
        } catch let error as HTTPTransportError {
            try expectEqual(error.kind, .tooLarge)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("transport-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let response = try await transport.send(HTTPRequest(url: url("/big")))
        var last: Int64 = 0
        let written = try await response.body.write(to: file) { last = $0 }
        try expectEqual(written, Int64(Self.big.count))
        try expectEqual(last, written)
        try expectEqual(try Data(contentsOf: file), Self.big)
    }

    public func cancellingTheReaderStopsTheTransfer() async throws {
        let response = try await transport.send(HTTPRequest(url: url("/stall")))
        let started = Date()
        let reader = Task { () -> Int in
            var count = 0
            for try await chunk in response.body { count += chunk.count }
            return count
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        reader.cancel()
        let count = try? await reader.value
        try expectLess(Date().timeIntervalSince(started), 3, "cancelling must not wait for the stalled server")
        try expectLess(count ?? 0, Self.big.count)
    }

    /// Whenever a request is given up, before it is sent or while it is answered, `send` returns: a download that is paused
    /// and resumed waits for it.
    public func cancellingAtAnyTimeEnds() async throws {
        let done = Counter()
        for i in 0..<400 {
            let request = HTTPRequest(url: url(i % 2 == 0 ? "/hello" : "/stall"))
            let work = Task.detached { [transport] in
                if let response = try? await transport.send(request) { _ = try? await response.body.collect(limit: Self.big.count) }
                await done.add()
            }
            // At once, while it is made, while it connects.
            for _ in 0..<(i % 40) { await Task.yield() }
            if i % 8 == 7 { try await Task.sleep(nanoseconds: 1_000_000) }
            work.cancel()
        }
        for _ in 0..<250 where await done.count < 400 { try await Task.sleep(nanoseconds: 20_000_000) }
        try expectEqual(await done.count, 400, "every one ends")
    }

    private actor Counter {
        private(set) var count = 0
        func add() { count += 1 }
    }

    public func idleTimeout() async throws {
        let started = Date()
        do {
            let response = try await transport.send(HTTPRequest(url: url("/stall"), timeout: 1))
            _ = try await response.body.collect(limit: Self.big.count)
            throw CaseFailure("expected a timeout")
        } catch let error as HTTPTransportError {
            try expectEqual(error.kind, .timedOut, error.message)
        }
        try expectLess(Date().timeIntervalSince(started), 3.5)
    }

    /// What nobody has read yet is not taken from the server without end; the connection waits, and goes on.
    /// - Parameter idle: so long it may be idle otherwise.
    public func aSlowReaderHoldsTheConnection(idle: TimeInterval) async throws {
        // Made before anybody waits for it.
        _ = Self.large.count
        var request = HTTPRequest(url: url("/large"))
        request.timeout = idle
        let response = try await transport.send(request)
        var incoming = response.body.makeAsyncIterator(), all = try await incoming.next() ?? Data()
        try await Task.sleep(nanoseconds: 2_500_000_000)
        #if !canImport(FoundationNetworking)
        try expectLess(server.bytesSent, 24 << 20)
        #endif
        while let part = try await incoming.next() { all.append(part) }
        try expectEqual(all.count, Self.large.count)
        try expectEqual(all == Self.large, true)
        // One that is given up while it waits ends.
        let sent = server.bytesSent, other = try await transport.send(HTTPRequest(url: url("/large")))
        let reader = Task {
            for try await _ in other.body { try await Task.sleep(nanoseconds: 3_000_000_000) }
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        reader.cancel()
        _ = await reader.result
        #if !canImport(FoundationNetworking)
        try expectLess(server.bytesSent - sent, 24 << 20)
        #endif
    }

    public func connectionRefused() async throws {
        let closed = try TestHTTPServer { _ in .init() }
        let dead = URL(string: closed.baseURL + "/")!
        closed.stop()
        do {
            _ = try await transport.send(HTTPRequest(url: dead, timeout: 5))
            throw CaseFailure("expected a connection error")
        } catch let error as HTTPTransportError {
            try expectEqual(error.kind, .cannotConnect, error.message)
        }
    }
}
