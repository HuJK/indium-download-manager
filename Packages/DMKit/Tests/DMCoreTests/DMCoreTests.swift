import XCTest
import DMTestSupport
@testable import DMCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class MatchPatternTests: XCTestCase {
    func testSchemesHostsAndPaths() {
        let p = MatchPattern("*://*.bilibili.com/video/*")!
        XCTAssertTrue(p.matches(URL(string: "https://www.bilibili.com/video/BV1xx")!))
        XCTAssertTrue(p.matches(URL(string: "http://bilibili.com/video/x?p=2")!))
        XCTAssertFalse(p.matches(URL(string: "https://evilbilibili.com/video/x")!))
        XCTAssertFalse(p.matches(URL(string: "ftp://www.bilibili.com/video/x")!))
        XCTAssertFalse(p.matches(URL(string: "https://www.bilibili.com/audio/x")!))

        let q = MatchPattern("*://youtube.com/playlist*")!
        XCTAssertTrue(q.matches(URL(string: "https://youtube.com/playlist?list=1")!))

        // Like Gopeed: the path only, a missing trailing slash ignored (the YouTube extension's patterns).
        let watch = MatchPattern("*://www.youtube.com/watch/*")!
        XCTAssertTrue(watch.matches(URL(string: "https://www.youtube.com/watch?v=jNQXAC9IVRw")!))
        XCTAssertTrue(watch.matches(URL(string: "https://www.youtube.com/watch/")!))
        XCTAssertFalse(watch.matches(URL(string: "https://www.youtube.com/watchlater")!))
        XCTAssertTrue(MatchPattern("https://a.test/exact")!.matches(URL(string: "https://a.test/exact/?q=1")!))
        XCTAssertFalse(MatchPattern("https://a.test/exact")!.matches(URL(string: "https://a.test/exact/more")!))
        XCTAssertFalse(MatchPattern("https://a.test/x?y=*")!.matches(URL(string: "https://a.test/x?y=1")!),
                       "the query is not part of the match")

        let magnet = MatchPattern("magnet:?xt=urn:btih:*")!
        XCTAssertTrue(magnet.matches(URL(string: "magnet:?xt=urn:btih:abc&dn=x")!))
        XCTAssertFalse(magnet.matches(URL(string: "https://a.test/?xt=urn:btih:abc")!))
        XCTAssertTrue(MatchPattern("idk:*")!.matches(URL(string: "idk:?a")!))
        XCTAssertNil(MatchPattern("localhost:8080/*"))
        XCTAssertTrue(MatchPattern("<all_urls>")!.matches(URL(string: "https://a.b/c")!))
        XCTAssertNil(MatchPattern("https://a*b.com/"))
        XCTAssertNil(MatchPattern("no-scheme"))
    }

    func testNetworkPolicy() {
        let policy = NetworkPolicy(allowedHosts: [HostPattern("*.example.com"), HostPattern("api.test")])
        XCTAssertTrue(policy.allows(URL(string: "https://example.com/x")!))
        XCTAssertTrue(policy.allows(URL(string: "https://cdn.example.com/x")!))
        XCTAssertTrue(policy.allows(URL(string: "http://api.test/")!))
        XCTAssertFalse(policy.allows(URL(string: "https://other.test/")!))
        XCTAssertFalse(policy.allows(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(NetworkPolicy.denyAll.allows(URL(string: "https://example.com")!))
        XCTAssertTrue(NetworkPolicy.allowAll.allows(URL(string: "https://anything.example")!))
    }
}

final class FileNameTests: XCTestCase {
    func testSanitize() {
        XCTAssertEqual(FileNames.sanitize("../a/b:c"), "_a_b_c")
        XCTAssertEqual(FileNames.sanitize("   "), "file")
        XCTAssertEqual(FileNames.sanitizePath("../x/./y//z"), "x/y/z")
        XCTAssertEqual(FileNames.name(from: URL(string: "https://h/a%20b.zip?x=1")!), "a b.zip")
    }

    /// Chosen by the app from a title: cut so that the disk takes it, with its ending and with room for " (2)".
    func testALongNameIsCut() {
        let long = String(repeating: "\u{4e2d}", count: 150)
        let linux = FolderAbilities(type: "ext4", caseSensitive: true, normalized: false, forbidden: "", reserved: false, countsBytes: true, sparse: true, permissions: true)
        let apple = FolderAbilities(type: "apfs", caseSensitive: false, normalized: true, forbidden: ":", reserved: false, sparse: true, permissions: true)
        XCTAssertThrowsError(try linux.check(long))
        XCTAssertEqual(linux.fitting(long + ".tar.gz"), String(repeating: "\u{4e2d}", count: 80) + ".tar.gz")
        XCTAssertNoThrow(try linux.check(linux.fitting(long)))
        XCTAssertEqual(apple.fitting(long + ".mp4"), long + ".mp4")
        XCTAssertEqual(linux.fitting("a.mp4"), "a.mp4")
    }

    func testUnique() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.zip")
        XCTAssertEqual(FileNames.unique(file), file)
        try Data().write(to: file)
        XCTAssertEqual(FileNames.unique(file).lastPathComponent, "a (1).zip")
    }
}

final class TaskModelTests: XCTestCase {
    @MainActor
    func testFilesToATask() {
        let req = TaskRequest(url: URL(string: "https://h/a.bin")!)
        let single = DownloadTask.made(of: [ResolvedFile(name: "a.bin", request: req)])
        XCTAssertEqual(single.kind, .file)
        XCTAssertEqual(single.title, "a.bin")

        let folder = DownloadTask.made(of: [ResolvedFile(name: "1.mp3", request: req), ResolvedFile(name: "2.mp3", path: "cd2", request: req)], named: "../Album")
        XCTAssertEqual(folder.kind, .folder)
        XCTAssertEqual(folder.folderName, "_Album")
        XCTAssertEqual(folder.entries.count, 2)
        XCTAssertEqual(folder.state, .queued)
        XCTAssertNil(folder.fractionCompleted)
    }

    @MainActor
    func testStorePersists() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = TaskStore(fileURL: file)
        let task = DownloadTask(title: "t", kind: .file, engine: .http,
                                entries: [TaskEntry(name: "t", request: TaskRequest(url: URL(string: "https://h/t")!))])
        store.add(task)
        store.updateEntry(task: task.id, entry: task.entries[0].id) { $0.state = .completed }
        store.saveNow()
        let reloaded = TaskStore(fileURL: file)
        XCTAssertEqual(reloaded.tasks.count, 1)
        XCTAssertEqual(reloaded.tasks[0].state, .completed)
        XCTAssertNotNil(reloaded.tasks[0].completedAt)
    }

}

final class PluginManifestTests: XCTestCase {
    func testSynthesizedFromGopeed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let gopeed = """
        {"name":"twitter","author":"someone","title":"Twitter","version":"1.0.0",
         "scripts":[{"event":"onResolve","match":{"urls":["*://x.com/*"]},"entry":"dist/index.js"}],
         "settings":[{"name":"cookie","title":"Cookie","type":"string","value":""}]}
        """
        try gopeed.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let manifest = try PluginManifest.load(from: dir)
        XCTAssertEqual(manifest.id, "someone.twitter")
        XCTAssertTrue(manifest.isGopeedCompat)
        XCTAssertEqual(manifest.settings?.first?.name, "cookie")
        XCTAssertTrue(NetworkPolicy(layers: [manifest.permissions.rules]).allows(URL(string: "https://any.example/")!))
    }
}

final class BrowserRequestTests: XCTestCase {
    private func cookie(_ name: String, _ domain: String, path: String = "/", secure: Bool = false,
                        expires: Date? = nil) -> HTTPCookie {
        var props: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "v-\(name)", .domain: domain, .path: path]
        if secure { props[.secure] = "TRUE" }
        if let expires { props[.expires] = expires }
        return HTTPCookie(properties: props)!
    }

    func testCookieMatching() {
        let cookies = [
            cookie("host", "drive.example.com"),
            cookie("domain", ".example.com"),
            cookie("other", ".other.com"),
            cookie("deep", ".example.com", path: "/files"),
            cookie("wrongpath", ".example.com", path: "/admin"),
            cookie("secure", ".example.com", secure: true),
            cookie("expired", ".example.com", expires: Date(timeIntervalSinceNow: -60)),
        ]
        let header = BrowserRequest.cookieHeader(for: URL(string: "https://drive.example.com/files/x.zip")!, from: cookies)
        XCTAssertEqual(header, "deep=v-deep; host=v-host; domain=v-domain; secure=v-secure")

        let plain = BrowserRequest.cookieHeader(for: URL(string: "http://cdn.example.com/x")!, from: cookies)
        XCTAssertEqual(plain, "domain=v-domain")
    }

    func testRequestCarriesBrowserContext() {
        let request = BrowserRequest.makeRequest(url: URL(string: "https://a.example.com/f")!,
                                                 referer: URL(string: "https://a.example.com/page"),
                                                 userAgent: "UA/1", cookies: [cookie("s", ".example.com")])
        XCTAssertEqual(request.headers["Cookie"], "s=v-s")
        XCTAssertEqual(request.headers["User-Agent"], "UA/1")
        XCTAssertEqual(request.headers["Referer"], "https://a.example.com/page")
        XCTAssertEqual(BrowserRequest.refererValue(URL(string: "https://u:p@a.example.com/page?q=1#top")!),
                       "https://a.example.com/page?q=1")
        XCTAssertNil(BrowserRequest.refererValue(URL(string: "file:///tmp/x.html")!))
        XCTAssertTrue(BrowserRequest.canReplay(URLRequest(url: URL(string: "https://a/b")!)))
        var post = URLRequest(url: URL(string: "https://a/b")!)
        post.httpMethod = "POST"
        XCTAssertFalse(BrowserRequest.canReplay(post))
        XCTAssertFalse(BrowserRequest.canReplay(URLRequest(url: URL(string: "blob:https://a/1")!)))
    }
}
