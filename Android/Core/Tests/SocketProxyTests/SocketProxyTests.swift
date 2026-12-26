import DMCore
import DMCurl
import DMSniff
import DMTestSupport
import Foundation
@testable import SocketProxy
import XCTest

/// The shared proxy (DMSniff) on sockets and BoringSSL: what is Apple's in DMAppleTests is this one's here.
final class SocketProxyTests: XCTestCase {
    private final class Handler: WebProxyHandler, @unchecked Sendable {
        let lock = NSLock()
        var asked: [WebProxyRequest] = [], certificates: [WebProxyDistrust] = []
        var allows = false
        var sink: Sink?

        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
            lock.withLock { asked.append(request) }
            guard request.url.hasSuffix("/own") else { return nil }
            return WebProxyAnswer(status: 200, fields: [.init("Content-Type", "text/plain")], body: AsyncThrowingStream { $0.yield(Data("the app's".utf8)); $0.finish() })
        }
        func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
            guard request.url.contains("/take"), let sink = lock.withLock({ sink }) else { return .pass }
            return .take(sink)
        }
        func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool {
            lock.withLock { certificates.append(error); return allows }
        }
    }

    private final class Sink: WebProxySink, @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data(), waiting: CheckedContinuation<(Data, (any Error)?), Never>?, ended: (any Error)??
        func begin(cancel: @escaping @Sendable () -> Void) {}
        func receive(_ data: Data) { lock.withLock { self.data.append(data) } }
        func finish(_ error: (any Error)?) {
            lock.withLock {
                ended = .some(error)
                waiting?.resume(returning: (data, error))
                waiting = nil
            }
        }
        func end() async -> (Data, (any Error)?) {
            await withCheckedContinuation { done in lock.withLock { if let ended { done.resume(returning: (data, ended)) } else { waiting = done } } }
        }
    }

    private let handler = Handler(), credential = WebProxyCredential(), key = ProxyKey()
    private var onlyKey: Data?
    private var proxy: WebProxyServer!, site: TestHTTPServer!
    /// Another of these that ends TLS before the site: an HTTPS server with a certificate nobody knows.
    private var secure: WebProxyListener!

    private static let payload = Data((0..<400).map { "line \($0) of the body\n" }.joined().utf8)
    private static let coded: [String: String] = [
        "gzip": "H4sIAAAAAAAC/23ZO44bVwBE0dyrmCWwqti/7RiWYQOClSjR7g2HBk/aES9myDr93ve///n29fr68efXz7++ff3+449fv33/71E+H/Xz0T4fvT8fHZ+Pzs9H1+ej+/PRg4+qj4/PHwQEBUFC0BBEBBVBRtBRdFR/B3QUHUVH0VF0FB1FR9ExdAwd0z8UOoaOoWPoGDqGjqHjjY43Ot7oeOubgY43Ot7oeKPjjY43Og50HOg40HGg49BXHB0HOg50HOg40HGi40THiY4THSc6Tv1WoeNEx4mOEx0XOi50XOi40HGh40LHpR9ddFzouNBxo+NGx42OGx03Om503Oi4tR7ouNHxoONBx4OOBx0POh50POh40PFoBrmDGsKXlvClKXxpC18aw5fW8KU5fGkPXxrEl4o87SriuHPdOe/cdw48F54Tr42PRj6lVlSknY+GPlr6aOqjrY/GPlr7aO6jvc8IMBVp8qPNj0Y/Wv1o9qPdj4Y/Wv5o+vOmKVWk9Y/mP9r/CACRACICRAaIEBApIAeZrCJBIJJARIHIAhEGIg1EHIg8EIEgJ+WvIpkgQkGkgogFkQsiGEQyiGgQ2SAXX2ZUJB5EPoiAEAkhIkJkhAgJkRIiJuTm+5mKJIWICpEVIixEWoi4EHkhAkMkhjx85eQ7p146ZYbKDJUZKjNUZqjMUJmhMkNlhoav0SqSGSozVGaozFCZoTJDZYbyXIAHAz4ZUBHPBng4wNMBHg/wfIAHBDJDZYbKDB0PO1QkM1RmqMxQmaEyQ2WGygyVGSoz9M3zGxXJDJUZKjNUZqjMUJmhMkNlhsoMPXgkpSKZoTJDZYbKDJUZKjNUZqjMUJmhJ0/ZVCQzVGaozFCZoTJDZYbKDJUZKjP04sGhimSGygyVGSozVGaozFCZoTJDZYbePAtVkcxQmaEyQ2WGygyVGSozVGaozNCHx7s839UBr8wwmWEyw2SGyQyTGSYzTGaYzLDwyFpFMsNkhskMkxkmM0xmmMwwmWEyw8pTeBXJDJMZJjNMZpjMMJlhvFXgtQLvFXyxoCJeLfBugZcLvF3g9YLMMJlhMsNkhr15V6IimWEyw2SGyQyTGSYzTGaYzDCZYQevf1QkM0xmmMwwmWEyw2SGyQyTGSYz7OSNlopkhskMkxkmM0xmmMwwmWEyw2SGXbykU5HMMJlhMsNkhskMkxkmM0xmmMywm/eOKpIZJjNMZpjMMJlhMsNkhskMkxn28Cr1/0X/AsRiKRViIAAA",
        "zlib": "eNpt2TuOG1cARNHcq5glsKrYv+0YlmEDgpUo0e4NhwZP2hEvZsg6/d73v//59vX6+vHn18+/vn39/uOPX799/+9RPh/189E+H70/Hx2fj87PR9fno/vz0YOPqo+Pzx8EBAVBQtAQRAQVQUbQUXRUfwd0FB1FR9FRdBQdRUfRMXQMHdM/FDqGjqFj6Bg6ho6h442ONzre6Hjrm4GONzre6Hij442ONzoOdBzoONBxoOPQVxwdBzoOdBzoONBxouNEx4mOEx0nOk79VqHjRMeJjhMdFzoudFzouNBxoeNCx6UfXXRc6LjQcaPjRseNjhsdNzpudNzouLUe6LjR8aDjQceDjgcdDzoedDzoeNDxaAa5gxrCl5bwpSl8aQtfGsOX1vClOXxpD18axJeKPO0q4rhz3Tnv3HcOPBeeE6+Nj0Y+pVZUpJ2Phj5a+mjqo62Pxj5a+2juo73PCDAVafKjzY9GP1r9aPaj3Y+GP1r+aPrzpilVpPWP5j/a/wgAkQAiAkQGiBAQKSAHmawiQSCSQESByAIRBiINRByIPBCBICflryKZIEJBpIKIBZELIhhEMohoENkgF19mVCQeRD6IgBAJISJCZIQICZESIibk5vuZiiSFiAqRFSIsRFqIuBB5IQJDJIY8fOXkO6deOmWGygyVGSozVGaozFCZoTJDZYaGr9EqkhkqM1RmqMxQmaEyQ2WG8lyABwM+GVARzwZ4OMDTAR4P8HyABwQyQ2WGygwdDztUJDNUZqjMUJmhMkNlhsoMlRkqM/TN8xsVyQyVGSozVGaozFCZoTJDZYbKDD14JKUimaEyQ2WGygyVGSozVGaozFCZoSdP2VQkM1RmqMxQmaEyQ2WGygyVGSoz9OLBoYpkhsoMlRkqM1RmqMxQmaEyQ2WG3jwLVZHMUJmhMkNlhsoMlRkqM1RmqMzQh8e7PN/VAa/MMJlhMsNkhskMkxkmM0xmmMyw8MhaRTLDZIbJDJMZJjNMZpjMMJlhMsPKU3gVyQyTGSYzTGaYzDCZYbxV4LUC7xV8saAiXi3wboGXC7xd4PWCzDCZYTLDZIa9eVeiIplhMsNkhskMkxkmM0xmmMwwmWEHr39UJDNMZpjMMJlhMsNkhskMkxkmM+zkjZaKZIbJDJMZJjNMZpjMMJlhMsNkhl28pFORzDCZYTLDZIbJDJMZJjNMZpjMsJv3jiqSGSYzTGaYzDCZYTLDZIbJDJMZ9vAq9f9F/wJl9i2/",
        "bare": "bdk7jhtXAETR3KuYJbCq2L/tGJZhA4KVKNHuDYcGT9oRL2bIOv3e97//+fb1+vrx59fPv759/f7jj1+/ff/vUT4f9fPRPh+9Px8dn4/Oz0fX56P789GDj6qPj88fBAQFQULQEEQEFUFG0FF0VH8HdBQdRUfRUXQUHUVH0TF0DB3TPxQ6ho6hY+gYOoaOoeONjjc63uh465uBjjc63uh4o+ONjjc6DnQc6DjQcaDj0FccHQc6DnQc6DjQcaLjRMeJjhMdJzpO/Vah40THiY4THRc6LnRc6LjQcaHjQselH110XOi40HGj40bHjY4bHTc6bnTc6Li1Hui40fGg40HHg44HHQ86HnQ86HjQ8WgGuYMawpeW8KUpfGkLXxrDl9bwpTl8aQ9fGsSXijztKuK4c90579x3DjwXnhOvjY9GPqVWVKSdj4Y+Wvpo6qOtj8Y+Wvto7qO9zwgwFWnyo82PRj9a/Wj2o92Phj9a/mj686YpVaT1j+Y/2v8IAJEAIgJEBogQECkgB5msIkEgkkBEgcgCEQYiDUQciDwQgSAn5a8imSBCQaSCiAWRCyIYRDKIaBDZIBdfZlQkHkQ+iIAQCSEiQmSECAmREiIm5Ob7mYokhYgKkRUiLERaiLgQeSECQySGPHzl5DunXjplhsoMlRkqM1RmqMxQmaEyQ2WGhq/RKpIZKjNUZqjMUJmhMkNlhvJcgAcDPhlQEc8GeDjA0wEeD/B8gAcEMkNlhsoMHQ87VCQzVGaozFCZoTJDZYbKDJUZKjP0zfMbFckMlRkqM1RmqMxQmaEyQ2WGygw9eCSlIpmhMkNlhsoMlRkqM1RmqMxQmaEnT9lUJDNUZqjMUJmhMkNlhsoMlRkqM/TiwaGKZIbKDJUZKjNUZqjMUJmhMkNlht48C1WRzFCZoTJDZYbKDJUZKjNUZqjM0IfHuzzf1QGvzDCZYTLDZIbJDJMZJjNMZpjMsPDIWkUyw2SGyQyTGSYzTGaYzDCZYTLDylN4FckMkxkmM0xmmMwwmWG8VeC1Au8VfLGgIl4t8G6Blwu8XeD1gswwmWEyw2SGvXlXoiKZYTLDZIbJDJMZJjNMZpjMMJlhB69/VCQzTGaYzDCZYTLDZIbJDJMZJjPs5I2WimSGyQyTGSYzTGaYzDCZYTLDZIZdvKRTkcwwmWEyw2SGyQyTGSYzTGaYzLCb944qkhkmM0xmmMwwmWEyw2SGyQyTGfbwKvX/Rf8C",
        "two": "H4sIAAAAAAAC/23XO04DMQBF0Z5VZAl+/ns7iCCQItLQsHuERDendTVHycy7fnx+3W/l9ny/fX/cb6/Pt5+Xx99Rrkf1etSuR/16NK5H83q0rkf7enTwqHp8PH8ACAQBITAEiEARMAJHhaPqd4CjwlHhqHBUOCocFY4KR4OjwdH0h4KjwdHgaHA0OBocDY4OR4ejw9H1ZsDR4ehwdDg6HB2OAceAY8Ax4Bh6xeEYcAw4BhwDjgnHhGPCMeGYcEx9q+CYcEw4JhwLjgXHgmPBseBYcCx9dOFYcCw4Nhwbjg3HhmPDseHYcGytBxwbjgPHgePAceA4cBw4DhwHjqMZ5A5qCIuWsGgKi7awaAyL1rBoDov2sGgQi0Sedok47lx3zjv3nQPPhefEa+OjkU9lrUiknY+GPlr6aOqjrY/GPlr7aO6jvU9jgEmkyY82Pxr9aPWj2Y92Pxr+aPmj6U9nU0qk9Y/mP9r/KACiAogSIGqAKAKiCshgJkukEIhKIEqBqAWiGIhqIMqBqAeiIMhk+UukJoiiIKqCKAuiLojCICqDKA2iNsjiZUYi5UHUB1EgRIUQJULUCFEkRJUQZUI272cSqRSiVIhaIYqFqBaiXIh6IQqGqBhyeOXknVOXTjVD/W+GX5Rne1UxEAAAH4sIAAAAAAAC/23Wu40VQQAAQZ8oXgi30zufTQdx6JAQ5+CQPTao3Pbaq4/319fPb3++/Pzx6/013np9fn/9/vg33opTcSluxaP4IF5vipfiUNTRpaNLR5eOLh1dOrp0NHQ0dDR0NHQ0dDR0NHQ0dDR0NHSUjtJROkpH6SgdpaN0lI7S0a2jW0e3jm4d3Tq6dXTr6NbRraNbR1NHU0dTR1NHU0dTR1NHU0dTR1NHS0dLR0tHS0dLR0tHS0dLR0tHS0dbR1tHW0dbR1tHW0dbR1tHW0dbR0dHR0dHR0dHR0dHR0dHR0dHR0dHj44eHT06enT06OjR0aOjR0ePjh4c9fameCkOxRRvxam4FLfiUdSRzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDM0H9m+AuYHAuUMRAAAA==",
        "br": "G2EgIIzUTnfiTNQIla6DQ9IA2+ukgtkbRe2cm8XDN0sjizTAyrLKyoKz8VbX/SAPBUAIRjBYHP6JgxcSJVnRaHX4YguiJCsarQ5fakGUZEWj1eHLLYiSrGi0OnylBVGSFY1Wh69pQZRkRaPV4WtbECVZ0Wh1+LoWRElWNFodvr4FUZIVjVaH/6LbCZKiGQ6Xp080QVI0w+Hy9MkmSIpmOFyePtUESdEMh8vTp5sgKZrhcHn6TBMkRTMcLk+f0wRJ0QyHy9PnNkFSNMPh8vR5TZAUzXC4PH1+EyRFMxwuDz+ymyApmuFwefpEEyRFMxwuT59sgqRohsPl6VNNkBTNcLg8fboJkqIZDpenzzRBUjTD4fL0OU2QFM1wuDx9bhMkRTMcLk+f1wRJ0QyHy9PnN0FSNMPh8vCjugmSohkOl6dPNEFSNMPh8vTJJkiKZjhcnj7VBEnRDIfL06ebICma4XB5+kwTJEUzHC5Pn9MESdEMh8vT5zZBUjTD4fL0eU2QFM1wuDx9fhMkRTMcLm99",
    ]
    private func coded(_ name: String) -> Data { Data(base64Encoded: Self.coded[name]!)! }

    override func setUp() async throws {
        let big = Data(repeating: 7, count: 3 << 20)
        site = try TestHTTPServer { [coded = Self.coded] request in
            if request.path == "/big" { return .init(body: big) }
            if request.path == "/echo" { return .init(body: request.body) }
            if let name = request.path.split(separator: "/").last.map(String.init), let data = coded[name] {
                return .init(headers: [("Content-Encoding", name == "br" ? "br" : name == "zlib" || name == "bare" ? "deflate" : "gzip")], body: Data(base64Encoded: data)!)
            }
            return .init(body: Data("hello \(request.path)".utf8))
        }
        proxy = WebProxyServer(network: SocketNetwork(key) { _, _ in .untrusted }, credential: credential, handler: handler)
        try await proxy.start()
        let network = SocketNetwork(ProxyKey()) { _, _ in nil }, port = site.port
        secure = try await network.listen(DispatchQueue(label: "secure"), accept: { outer in
            Task {
                guard let inner = try? await network.serve(outer, beginning: Data()), let plain = try? await network.connect("127.0.0.1", port: UInt16(port), seconds: 5, secure: nil) else { return outer.close() }
                let a = WebProxyStream(inner), b = WebProxyStream(plain)
                WebProxyStream.pump(a, b)
                WebProxyStream.pump(b, a)
            }
        }, failed: {})
        proxy.addresses["site.test"] = "127.0.0.1"
    }

    override func tearDown() async throws {
        proxy.stop()
        secure.cancel()
        site.stop()
    }

    /// As a page asks: through the proxy, and with its certificates.
    private func get(_ url: String, body: Data? = nil, user: Int = 7) async throws -> (Int, Data) {
        let there = proxy.address(uid: user), password = there.password.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        var request = HTTPRequest(url: URL(string: url)!, method: body == nil ? "GET" : "POST", body: body, timeout: 10)
        request.connection = ConnectionOptions(proxy: "http://\(there.user):\(password)@127.0.0.1:\(there.port)")
        request.onlyKey = onlyKey ?? key.hash
        // Also for plain HTTP a tunnel, as from a web view with a proxy that asks who it is.
        let response = try await CurlTransport().send(request)
        return (response.status, try await response.body.collect(limit: 16 << 20))
    }

    private var https: String { "https://site.test:\(secure.port)" }

    func testHTTPS() async throws {
        handler.allows = true
        let first = try await get(https + "/a")
        XCTAssertEqual(first.0, 200)
        XCTAssertEqual(first.1, Data("hello /a".utf8))
        XCTAssertEqual(handler.asked.map(\.uid), [7])
        XCTAssertEqual(handler.asked.first?.url, https + "/a")
        let own = try await get(https + "/own")
        XCTAssertEqual(own.1, Data("the app's".utf8))
        let echo = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let echoed = try await get(https + "/echo", body: echo)
        XCTAssertEqual(echoed.1, echo)
        let big = try await get(https + "/big")
        XCTAssertEqual(big.1.count, 3 << 20)
    }

    func testTheApplicationDecidesAboutACertificate() async throws {
        do {
            _ = try await get(https + "/a")
            XCTFail("it went on")
        } catch {}
        XCTAssertFalse(handler.certificates.isEmpty)
        handler.allows = true
        let (status, _) = try await get(https + "/a")
        XCTAssertEqual(status, 200)
    }

    func testOnlyItsOwnKey() async throws {
        handler.allows = true
        onlyKey = ProxyKey().hash
        do {
            _ = try await get(https + "/a")
            XCTFail("another key was good enough")
        } catch let error as HTTPTransportError { XCTAssertEqual(error.kind, .tls, error.message) }
    }

    func testManyAtOnce() async throws {
        handler.allows = true
        let https = https
        try await withThrowingTaskGroup(of: Data.self) { group in
            for i in 0..<40 { group.addTask { try await self.get(https + "/n\(i)").1 } }
            var all: Set<Data> = []
            for try await data in group { all.insert(data) }
            XCTAssertEqual(all.count, 40)
        }
    }

    func testTakenResponsesAreDecoded() async throws {
        handler.allows = true
        for name in ["gzip", "zlib", "bare", "br", "two"] {
            let sink = Sink()
            handler.lock.withLock { handler.sink = sink }
            _ = try? await get(https + "/take/" + name)
            let (data, error) = await sink.end()
            XCTAssertNil(error, name)
            XCTAssertEqual(data, Self.payload, name)
        }
    }

    func testDecodesInPieces() throws {
        let network = SocketNetwork(key) { _, _ in nil }
        for (name, coding) in [("gzip", "gzip"), ("two", "x-gzip"), ("zlib", "deflate"), ("bare", "deflate"), ("br", "br")] {
            for size in [1, 7, 4096] {
                let decoder = try XCTUnwrap(network.decoder(coding))
                var out = Data(), rest = coded(name)
                while !rest.isEmpty {
                    out.append(try decoder.feed(Data(rest.prefix(size))))
                    rest = Data(rest.dropFirst(size))
                }
                out.append(try decoder.finish())
                XCTAssertEqual(out, Self.payload, "\(name) in pieces of \(size)")
            }
            let cut = try XCTUnwrap(network.decoder(coding)), data = coded(name)
            XCTAssertThrowsError(try { _ = try cut.feed(Data(data.prefix(data.count / 3))); _ = try cut.finish() }(), name)
        }
        XCTAssertNil(network.decoder("zstd"))
    }

    func testOnlyWhoItKnows() async throws {
        let stream = WebProxyStream(try await SocketNetwork(key) { _, _ in nil }.connect("127.0.0.1", port: proxy.port, seconds: 5, secure: nil))
        defer { stream.close() }
        let ask = "CONNECT site.test:443 HTTP/1.1\r\nHost: site.test:443\r\n"
        stream.write(Data((ask + "\r\n").utf8))
        let first = try await stream.head()
        XCTAssertEqual(first?.status, 407)
        // On the same connection, as web views do.
        stream.write(Data((ask + "Proxy-Authorization: Basic \(Data("\(credential.user(uid: 3)):\(credential.secret)".utf8).base64EncodedString())\r\n\r\n").utf8))
        let second = try await stream.head()
        XCTAssertEqual(second?.status, 200)
    }

    func testStops() async throws {
        let before = await proxy.isListening()
        XCTAssertTrue(before)
        proxy.stop()
        let after = await proxy.isListening()
        XCTAssertFalse(after)
    }

    func testWhatWentWrong() async throws {
        let network = SocketNetwork(key) { _, _ in nil }
        for (host, port, code) in [("no-such-host.invalid", UInt16(80), URLError.Code.cannotFindHost), ("127.0.0.1", 1, .cannotConnectToHost)] {
            do {
                _ = try await network.connect(host, port: port, seconds: 5, secure: nil)
                XCTFail(host)
            } catch { XCTAssertEqual(network.failure(of: error), code) }
        }
    }
}
