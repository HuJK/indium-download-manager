import Network
import XCTest
@testable import DMProxy
@testable import DMSniff
import DMTestSupport

/// The proxy keeps HttpOnly cookies (plan section 9, cookie custody in the proxy): the rules of
/// `WebProxyCookieVault`, then a client through the real proxy.
final class WebProxyCookieTests: XCTestCase {
    private func request(_ url: String, _ fields: [(String, String)] = [], method: String = "GET") -> WebProxyRequest {
        WebProxyRequest(uid: 1, url: url, method: method, fields: fields.map { .init($0.0, $0.1) })
    }

    func testHttpOnlyCookiesAreKeptAndTheRestPass() {
        let vault = WebProxyCookieVault(file: nil)
        let url = URL(string: "https://www.example.com/account/login")!
        let passed = vault.received(["sid=s1; Path=/; HttpOnly; Secure", "theme=dark; Path=/", "csrf=c1; Path=/account"],
                                    url: url, site: .same)
        XCTAssertEqual(passed, ["theme=dark; Path=/", "csrf=c1; Path=/account"])
        XCTAssertEqual(vault.allCookies().map(\.name), ["sid"])
        // Sent back where it belongs, with what the client sent.
        XCTAssertEqual(vault.cookieHeader(sent: "theme=dark", url: URL(string: "https://www.example.com/x")!, method: "GET", site: .same),
                       "theme=dark; sid=s1")
        XCTAssertEqual(vault.cookieHeader(sent: "sid=forged", url: URL(string: "https://www.example.com/")!, method: "GET", site: .same),
                       "sid=s1", "the kept one replaces the client's of the same name")
        XCTAssertNil(vault.cookieHeader(sent: nil, url: URL(string: "http://www.example.com/")!, method: "GET", site: .same),
                     "Secure: https only")
        XCTAssertNil(vault.cookieHeader(sent: nil, url: URL(string: "https://other.example.com/")!, method: "GET", site: .same),
                     "host-only cookie")
        // A plain cookie of the same name replaces the kept one; an expired HttpOnly one deletes it.
        _ = vault.received(["sid=plain; Path=/"], url: url, site: .same)
        XCTAssertTrue(vault.allCookies().isEmpty)
        _ = vault.received(["sid=s2; Path=/; HttpOnly"], url: url, site: .same)
        XCTAssertEqual(vault.allCookies().first?.value, "s2")
        XCTAssertEqual(vault.received(["sid=; Path=/; HttpOnly; Expires=Thu, 01 Jan 1970 00:00:00 GMT"], url: url, site: .same), [])
        XCTAssertTrue(vault.allCookies().isEmpty)
    }

    func testDomainPathAndSameSite() {
        let vault = WebProxyCookieVault(file: nil)
        let url = URL(string: "https://www.example.com/")!
        _ = vault.received(["wide=1; Domain=example.com; Path=/; HttpOnly", "deep=2; Path=/app; HttpOnly",
                            "strict=3; Path=/; HttpOnly; SameSite=Strict", "lax=4; Path=/; HttpOnly; SameSite=Lax"],
                           url: url, site: .same)
        func names(_ url: String, _ site: WebProxyCookieVault.Site, method: String = "GET") -> [String] {
            vault.matching(URL(string: url)!, method: method, site: site).map(\.name).sorted()
        }
        XCTAssertEqual(names("https://api.example.com/", .same), ["wide"])
        XCTAssertEqual(names("https://www.example.com/app/x", .same), ["deep", "lax", "strict", "wide"])
        XCTAssertEqual(names("https://www.example.com/apple", .same), ["lax", "strict", "wide"], "path boundary")
        XCTAssertEqual(names("https://www.example.com/", .crossNavigation), ["lax", "wide"])
        XCTAssertEqual(names("https://www.example.com/", .crossNavigation, method: "POST"), ["wide"])
        XCTAssertEqual(names("https://www.example.com/", .crossSubresource), [], "third-party: nothing, as WebKit")
        // A cross-site subresource cannot set them either: dropped, not passed on, not kept.
        XCTAssertEqual(vault.received(["x=1; HttpOnly", "y=2"], url: url, site: .crossSubresource), ["y=2"])
        XCTAssertFalse(vault.allCookies().contains { $0.name == "x" })
    }

    func testWhereARequestStands() {
        typealias V = WebProxyCookieVault
        XCTAssertEqual(V.site(of: request("https://a.example.com/", [("Sec-Fetch-Site", "same-site")]), firstParty: false), .same)
        XCTAssertEqual(V.site(of: request("https://a.example.com/", [("Sec-Fetch-Site", "none")]), firstParty: false), .same)
        XCTAssertEqual(V.site(of: request("https://a.example.com/", [("Sec-Fetch-Site", "cross-site"), ("Sec-Fetch-Mode", "navigate"),
                                                                     ("Sec-Fetch-Dest", "document")]), firstParty: false), .crossNavigation)
        XCTAssertEqual(V.site(of: request("https://a.example.com/", [("Sec-Fetch-Site", "cross-site"), ("Sec-Fetch-Mode", "navigate"),
                                                                     ("Sec-Fetch-Dest", "iframe")]), firstParty: false), .crossSubresource)
        XCTAssertEqual(V.site(of: request("https://a.example.com/", [("Sec-Fetch-Site", "cross-site"), ("Sec-Fetch-Mode", "cors")]),
                              firstParty: false), .crossSubresource)
        // No fetch metadata (plain HTTP): the referrer's site.
        XCTAssertEqual(V.site(of: request("http://a.example.co.uk/x", [("Referer", "http://www.example.co.uk/")]), firstParty: false), .same)
        XCTAssertEqual(V.site(of: request("http://a.example.com/x", [("Referer", "http://evil.test/")]), firstParty: false), .crossSubresource)
        XCTAssertEqual(V.site(of: request("http://a.example.com/x", [("Accept", "text/html")]), firstParty: false), .crossNavigation)
        XCTAssertEqual(V.site(of: request("http://a.example.com/x"), firstParty: false), .crossSubresource)
        // The application's own requests (a script's GM_xmlhttpRequest) go as first party.
        XCTAssertEqual(V.site(of: request("https://api.other.test/x"), firstParty: true), .same)
        XCTAssertEqual(V.registrableDomain("a.b.example.com"), "example.com")
        XCTAssertEqual(V.registrableDomain("www.example.com.tw"), "example.com.tw")
        XCTAssertEqual(V.registrableDomain("127.0.0.1"), "127.0.0.1")
    }

    func testOnlyCookiesWithAnExpiryAreSaved() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)/cookies.json")
        let vault = WebProxyCookieVault(file: file)
        let url = URL(string: "https://www.example.com/")!
        _ = vault.received(["session=1; Path=/; HttpOnly", "kept=2; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=3600"],
                           url: url, site: .same)
        let reloaded = WebProxyCookieVault(file: file)
        let cookie = try XCTUnwrap(reloaded.allCookies().first)
        XCTAssertEqual(reloaded.allCookies().count, 1)
        XCTAssertEqual(cookie.name, "kept")
        XCTAssertTrue(cookie.isHTTPOnly)
        XCTAssertTrue(cookie.isSecure)
        XCTAssertEqual(cookie.sameSitePolicy, .sameSiteLax)

        // The plug-in is removed: an answer that comes late does not bring the file back.
        vault.leaveFile()
        XCTAssertEqual(vault.allCookies(), [])
        _ = vault.received(["late=3; Path=/; HttpOnly; Max-Age=3600"], url: url, site: .same)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Through the proxy

    func testThroughTheProxyTheClientNeverHasHttpOnlyCookies() async throws {
        let server = try TestHTTPServer { request in
            switch request.path {
            case "/login": return .init(headers: [("Set-Cookie", "sid=secret; Path=/; HttpOnly"), ("Set-Cookie", "ui=1; Path=/")],
                                        body: Data("ok".utf8))
            default: return .init(headers: [("Content-Type", "text/plain")], body: Data((request.headers["cookie"] ?? "").utf8))
            }
        }
        final class Handler: WebProxyHandler, @unchecked Sendable {
            func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { nil }
            func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool { false }
        }
        let handler = Handler()
        let proxy = WebProxyServer(key: try WebProxyKey(), credential: WebProxyCredential(), handler: handler)
        proxy.addresses["site.test"] = "127.0.0.1"
        try await proxy.start()
        defer { proxy.stop(); server.stop() }
        let vault = WebProxyCookieVault(file: nil)
        proxy.keepCookies(vault, for: 7)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [proxy.configuration(uid: 7)]
        let jar = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: "vault-test-\(UUID().uuidString)")
        configuration.httpCookieStorage = jar
        let client = URLSession(configuration: configuration)
        let base = "http://site.test:\(server.port)"
        var page = URLRequest(url: URL(string: base + "/login")!)
        page.setValue("text/html", forHTTPHeaderField: "Accept") // a page load (plain HTTP has no fetch metadata)
        let (_, login) = try await client.data(for: page)
        XCTAssertNil((login as? HTTPURLResponse)?.value(forHTTPHeaderField: "Set-Cookie")?.range(of: "sid"),
                     "the client never sees the HttpOnly cookie")
        XCTAssertEqual(jar.cookies?.map(\.name), ["ui"])
        XCTAssertEqual(vault.allCookies().map(\.name), ["sid"])
        // A top-level load with no referrer goes as a navigation: the kept cookie goes along.
        var next = URLRequest(url: URL(string: base + "/echo")!)
        next.setValue("text/html", forHTTPHeaderField: "Accept")
        let (echo, _) = try await client.data(for: next)
        XCTAssertEqual(Set(String(decoding: echo, as: UTF8.self).components(separatedBy: "; ")), ["ui=1", "sid=secret"])
        // Another site's subresource: none of the kept ones.
        var third = URLRequest(url: URL(string: base + "/echo")!)
        third.setValue("http://evil.test/", forHTTPHeaderField: "Referer")
        let (none, _) = try await client.data(for: third)
        XCTAssertEqual(String(decoding: none, as: UTF8.self), "ui=1")
        // The application's own client for the same plugin goes as first party.
        let appUID = 8
        proxy.keepCookies(vault, for: appUID, firstParty: true)
        let own = URLSessionConfiguration.ephemeral
        own.proxyConfigurations = [proxy.configuration(uid: appUID)]
        let (mine, _) = try await URLSession(configuration: own).data(from: URL(string: base + "/echo")!)
        XCTAssertEqual(String(decoding: mine, as: UTF8.self), "sid=secret")
    }
}
