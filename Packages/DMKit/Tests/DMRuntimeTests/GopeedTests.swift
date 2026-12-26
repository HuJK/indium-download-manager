import DMCore
import DMRuntime
import DMTestSupport
import XCTest

final class GopeedTests: XCTestCase {
    private static let fixtures = sourceFile(#filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)
    /// A third-party extension used for a smoke test. Not copied into the repo (no license).
    private static let twitterExtension = URL(fileURLWithPath:
        "/private/tmp/claude-501/-Users-hujk--claude-spares-spare-Z2YejH/b3ea5be5-9363-4fcb-a858-a64656a83a4e/scratchpad/gpext/twitter")

    private let logs = LogCollector()

    override func setUp() {
        super.setUp()
        StubTransport.reset()
    }

    private func makeHost(_ fixture: String, storage: KeyValueStore = MemoryKeyValueStore(),
                          overrides: [String: Any] = [:],
                          network: NetworkPolicy = NetworkPolicy(allowedHosts: [HostPattern("api.example.test")]))
        throws -> GopeedExtensionHost {
        let directory = Self.fixtures.appendingPathComponent(fixture)
        return GopeedExtensionHost(directory: directory, manifest: try GopeedManifest.load(from: directory),
                                   settingOverrides: overrides, storage: storage, network: network,
                                   logger: logs.logger, hostVersion: "0.1.0-test", transport: StubTransport())
    }

    func testManifestDecoding() throws {
        let manifest = try GopeedManifest.load(from: Self.fixtures.appendingPathComponent("settings-storage"))
        XCTAssertEqual(manifest.identity, "fixtures@settings-storage")
        XCTAssertEqual(manifest.scripts.first?.match?.labels, ["settings-storage"])
        XCTAssertEqual(manifest.settings.map(\.name), ["quality", "token", "hd", "codec"])
        XCTAssertEqual(manifest.settings[3].options?.last, .init(label: "AV1", value: "av1"))
        let anonymous = try GopeedManifest.load(from: Self.fixtures.appendingPathComponent("message-error"))
        XCTAssertEqual(anonymous.identity, "message-error")
    }

    func testFetchesJSONAndReturnsFiles() async throws {

        StubTransport.stubJSON("https://api.example.test/media/abc.json", """
        {"title": "My/Album", "items": [
          {"name": "../part1.mp4", "dir": "../../videos\\\\hd", "size": 1024, "quality": "1080p",
           "url": "https://media.example.test/v/1.mp4"},
          {"name": "", "dir": "/abs/path", "quality": "720p", "url": "/v/2.mp4"}
        ]}
        """)
        let host = try makeHost("fetch-json")
        XCTAssertTrue(host.matchesResolve(URL(string: "https://video.example.test/watch/abc")!))
        XCTAssertFalse(host.matchesResolve(URL(string: "https://other.example.test/watch/abc")!))

        let request = TaskRequest(url: URL(string: "https://video.example.test/watch/abc")!, labels: ["from": "user"])
        let resource = try await host.resolve(request, timeout: 10)
        let r = try XCTUnwrap(resource)
        XCTAssertEqual(r.name, "My_Album")
        XCTAssertEqual(r.files.count, 2)

        let first = r.files[0]
        XCTAssertEqual(first.name, "_part1.mp4", "separators are replaced, leading dots dropped")
        XCTAssertEqual(first.path, "videos/hd")
        XCTAssertEqual(first.size, 1024)
        XCTAssertEqual(first.request.url.absoluteString, "https://media.example.test/v/1.mp4")
        XCTAssertEqual(first.request.method, "GET")
        XCTAssertEqual(first.request.headers, ["Referer": "https://video.example.test/watch/abc", "User-Agent": "fixture/1.0"])
        XCTAssertEqual(first.request.labels, ["from": "user", "fixtures@fetch-json": "1", "quality": "1080p"])

        let second = r.files[1]
        XCTAssertEqual(second.name, "2.mp4", "empty names fall back to the URL")
        XCTAssertEqual(second.path, "abs/path")
        XCTAssertNil(second.size)
        XCTAssertEqual(second.request.url.absoluteString, "https://video.example.test/v/2.mp4", "relative to ctx.req.url")
        XCTAssertEqual(second.request.labels["quality"], "720p")

        let apiCall = try XCTUnwrap(StubTransport.requests.first)
        XCTAssertEqual(apiCall.headers["x-extension"], "fixtures@fetch-json")
    }

    func testNoMatchReturnsNil() async throws {
        let host = try makeHost("fetch-json")
        let resource = try await host.resolve(TaskRequest(url: URL(string: "https://elsewhere.test/x")!))
        XCTAssertNil(resource)
        XCTAssertTrue(StubTransport.requests.isEmpty)
    }

    func testNetworkDeniedIsANormalError() async throws {
        let host = try makeHost("fetch-json", network: .denyAll)
        do {
            _ = try await host.resolve(TaskRequest(url: URL(string: "https://video.example.test/watch/abc")!))
            XCTFail("expected an error")
        } catch let JSRuntimeError.exception(e) {
            XCTAssertEqual(e.name, "TypeError")
            XCTAssertEqual(e.message, "network permission denied: api.example.test")
        }
        XCTAssertTrue(logs.entries.contains { $0.0 == .error && $0.1.contains("network permission denied") })
    }

    func testMessageErrorBecomesUserFacingError() async throws {
        let host = try makeHost("message-error")
        do {
            _ = try await host.resolve(TaskRequest(url: URL(string: "https://locked.example.test/file")!))
            XCTFail("expected a UserFacingError")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "Please log in first")
        }
    }

    /// `__gopeed_setFingerprint`, `req.proxy` and `req.skipVerifyCert`: all of it is libcurl's.
    func testAFingerprintAProxyAndAnyCertificate() async throws {
        for name in ["plain", "chrome", "plain-again"] { StubTransport.stubJSON("https://api.example.test/\(name)", "{}") }
        var link = TaskRequest(url: URL(string: "https://articles.example.test/1")!)
        link.connection = ConnectionOptions(proxy: "socks5h://10.0.0.1:1080", skipVerify: true)
        let files = try await makeHost("connection").resolve(link)?.files ?? []
        // The user's proxy for this link is the extension's as well.
        var asChrome = link.connection
        asChrome.fingerprint = "chrome"
        XCTAssertEqual(StubTransport.requests.map(\.connection), [link.connection, asChrome, link.connection])
        XCTAssertEqual(files.map(\.request.connection), [
            ConnectionOptions(proxy: "socks5h://me:p%40ss@127.0.0.1:9050"), ConnectionOptions(proxy: "none"), ConnectionOptions(skipVerify: true), link.connection])
        XCTAssertEqual(try files.map { try EngineSelector().select(.auto, for: [$0.request]) }, Array(repeating: .chosen(.libcurl), count: 4))
    }

    func testSettingsAndStorage() async throws {
        let storage = MemoryKeyValueStore(["stale": "x"])
        let host = try makeHost("settings-storage", storage: storage, overrides: ["token": DMCore.JSONValue.string("abc"), "unknown": 1])
        let request = TaskRequest(url: URL(string: "https://dl.files.test/report.pdf")!, method: "POST",
                                  headers: ["Cookie": "a=b"], body: "q=1", labels: ["k": "v"])

        let first = try await host.resolve(request)
        let file = try XCTUnwrap(first?.files.first)
        XCTAssertNil(first?.name)
        XCTAssertEqual(file.name, "q720-hdtrue-h264-abc-run1.bin")
        XCTAssertEqual(file.size, 42)
        XCTAssertEqual(file.request.url, request.url, "files without req inherit ctx.req")
        XCTAssertEqual(file.request.method, "POST")
        XCTAssertEqual(file.request.headers, ["Cookie": "a=b"])
        XCTAssertEqual(file.request.body, "q=1")
        XCTAssertEqual(file.request.labels, ["k": "v", "seen": "yes"])

        let second = try await host.resolve(request)
        XCTAssertEqual(second?.files.first?.name, "q720-hdtrue-h264-abc-run2.bin")
        XCTAssertEqual(storage.get("runs"), "2")
        XCTAssertNil(storage.get("stale"))

        let env = try JSHostValue.parse(XCTUnwrap(storage.get("env")))
        XCTAssertEqual(env["info"], ["identity": "fixtures@settings-storage", "name": "settings-storage",
                                     "author": "fixtures", "title": "settings-storage", "version": "2.0.0"])
        XCTAssertEqual(env["env"], ["version": "0.1.0-test", "os": "ios", "arch": "arm64"])
        XCTAssertEqual(env["keys"], ["env", "runs"])
        XCTAssertEqual(env["webview"], false)
        XCTAssertEqual(env["ffmpeg"], "undefined")
        XCTAssertEqual(env["blob"], "undefined")
        XCTAssertTrue(logs.entries.contains { $0.0 == .info && $0.1.contains(#""quality":720"#) }, "\(logs.entries)")

        // Label matching: a URL that does not match still runs when the request carries the label.
        let byLabel = try await host.resolve(TaskRequest(url: URL(string: "https://nope.test/")!,
                                                         labels: ["settings-storage": "1"]))
        XCTAssertNotNil(byLabel)
    }

    func testTwitterExtensionLoads() async throws {
        let directory = Self.twitterExtension
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("dist/index.js").path) else {
            throw XCTSkip("Twitter extension not found at \(directory.path)")
        }
        let manifest = try GopeedManifest.load(from: directory)
        let host = GopeedExtensionHost(directory: directory, manifest: manifest, storage: MemoryKeyValueStore(),
                                       network: .denyAll, logger: logs.logger, hostVersion: "0.1.0-test")
        XCTAssertEqual(manifest.identity, "monkeyWie@twitter")
        XCTAssertTrue(host.matchesResolve(URL(string: "https://x.com/someone/status/123")!))
        let events = try await host.registeredEvents()
        XCTAssertEqual(events, ["onResolve"])

        // Without network permission the bundled axios (XMLHttpRequest -> fetch) must fail fast and cleanly.
        do {
            _ = try await host.resolve(TaskRequest(url: URL(string: "https://x.com/someone/status/123")!), timeout: 20)
            XCTFail("expected an error without network access")
        } catch let error as UserFacingError {
            XCTAssertFalse(error.message.isEmpty)
        } catch JSRuntimeError.exception(let e) {
            XCTAssertFalse(e.message.isEmpty)
        }
    }
}
