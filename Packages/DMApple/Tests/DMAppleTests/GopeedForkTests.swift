import AVFoundation
import DMCore
@testable import DMApple
import DMRuntime
import WebKit
import XCTest

/// Runs the Gopeed extensions forked into the indium-app market, unmodified, against the real
/// sites: install and convert, resolve, choose the engine like the app does, download through the
/// real engines (URLSession, or the extension's own engine with onStart / onError / onDone and
/// delegated transfers) and check the files.
/// They are the app's compatibility checks, so each should pass. Opt-in, needs the network:
///
///     for r in youtube twitter pixiv telegram baiduwp; do
///       git clone --depth 1 https://github.com/indium-app/gopeed-extension-$r /tmp/forks/$r
///     done
///     DMKIT_GOPEED_FORKS=/tmp/forks swift test --filter GopeedForkTests
///
/// The sample links can be replaced with DMKIT_<NAME>_URL (DMKIT_PIXIV_URL ...).
@MainActor
final class GopeedForkTests: XCTestCase {
    private struct Outcome {
        var tasks: [DownloadTask]
        var files: [URL]
        /// The engine every task used (the tests resolve one kind of file each).
        var engine: EngineRef? { TaskTotals(tasks).commonEngine }
    }

    private var root: URL!
    /// Website data stores an extension's pages actually used. WebKit crashes when asked to remove
    /// one it never created, so only these are removed.
    private var usedProfiles: [UUID] = []
    private var lastPlugin: InstalledPlugin?

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("forks-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        for id in usedProfiles {
            await WebDataStores.remove(id)
        }
    }

    private func directory(_ name: String) throws -> URL {
        guard let base = ProcessInfo.processInfo.environment["DMKIT_GOPEED_FORKS"] else {
            throw XCTSkip("set DMKIT_GOPEED_FORKS to a folder with the forked extensions")
        }
        let dir = URL(fileURLWithPath: base).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) else {
            throw XCTSkip("\(name) not found in \(base)")
        }
        return dir
    }

    private func sample(_ name: String, _ fallback: String) -> URL {
        URL(string: ProcessInfo.processInfo.environment["DMKIT_\(name.uppercased())_URL"] ?? fallback)!
    }

    /// Install, resolve, then download the first `limit` files the way `AppModel.addURL` does.
    private func run(_ name: String, url: URL, settings: [String: JSONValue] = [:], limit: Int = 3,
                     engine expected: EngineRef? = nil) async throws -> Outcome {
        let pipeline = PluginPipeline(root: root.appendingPathComponent(name), name: name)
        let plugin = try pipeline.install(try directory(name), settings: settings)
        lastPlugin = plugin
        defer { usedProfiles.append(contentsOf: pipeline.usedProfiles) }

        let started = Date()
        let (resolution, ids) = try await pipeline.add(url, limit: limit)
        print("[\(name)] resolved in \(Int(Date().timeIntervalSince(started))) s: \(resolution.resource.name ?? "-") \(resolution.resource.files.map(\.name))")
        XCTAssertFalse(ids.isEmpty, "\(name): no files")
        let done = try await pipeline.wait(ids)
        if let expected { XCTAssertTrue(done.allSatisfy { $0.engine == expected }) }
        XCTAssertEqual(done.count, ids.count)
        var files: [URL] = []
        for task in done {
            for entry in task.entries {
                XCTAssertEqual(entry.state, .completed, "\(name) \(entry.name): \(entry.error ?? "")")
                guard let file = pipeline.file(entry) else { continue }
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
                print("[\(name)] \(entry.savedPath ?? ""): \(size) bytes, engine \(task.engine.id)")
                XCTAssertGreaterThan(size, 0, "\(name) \(entry.savedPath ?? "") is empty")
                files.append(file)
            }
        }
        print("[\(name)] total \(Int(Date().timeIntervalSince(started))) s")
        return Outcome(tasks: done, files: files)
    }

    private func kind(_ file: URL) -> String {
        guard let head = try? FileHandle(forReadingFrom: file).read(upToCount: 12) else { return "?" }
        let b = [UInt8](head)
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpeg" }
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if b.starts(with: Array("GIF8".utf8)) { return "gif" }
        if b.count >= 12, Array(b[4..<8]) == Array("ftyp".utf8) { return "mp4" }
        if b.starts(with: Array("RIFF".utf8)), b.count >= 12, Array(b[8..<12]) == Array("WEBP".utf8) { return "webp" }
        if b.starts(with: [0x3C]) || b.starts(with: [0x7B]) { return "text" }
        return "other"
    }

    private func assertMedia(_ outcome: Outcome, _ allowed: Set<String>, _ name: String) {
        XCTAssertFalse(outcome.files.isEmpty, "\(name): nothing downloaded")
        for file in outcome.files {
            XCTAssertTrue(allowed.contains(kind(file)), "\(name) \(file.lastPathComponent) is \(kind(file))")
        }
    }

    func testYouTube() async throws {
        let outcome = try await run("youtube", url: sample("youtube", "https://www.youtube.com/watch?v=jNQXAC9IVRw"),
                                    settings: ["quality": .string("360p")], limit: 1)
        XCTAssertEqual(outcome.engine?.id, lastPlugin?.id, "the merged file comes from the extension's own engine")
        let file = try XCTUnwrap(outcome.files.first)
        let asset = AVURLAsset(url: file)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
    }

    func testTwitter() async throws {
        let outcome = try await run("twitter", url: sample("twitter", "https://x.com/bbcchinese/status/1734145541599383880"))
        assertMedia(outcome, ["jpeg", "png", "mp4", "gif", "webp"], "twitter")
    }

    func testPixiv() async throws {
        // A two-page work from the daily ranking on 2026-12-20; the images need pixiv's Referer.
        let outcome = try await run("pixiv", url: sample("pixiv", "https://www.pixiv.net/en/artworks/153406509"),
                                    engine: .http)
        assertMedia(outcome, ["jpeg", "png", "gif"], "pixiv")
    }

    func testTelegram() async throws {
        // A photo post on the official channel, read from the web preview: no Bot Token needed.
        let outcome = try await run("telegram", url: sample("telegram", "https://t.me/telegram/458"))
        assertMedia(outcome, ["jpeg", "png", "mp4", "webp", "other"], "telegram")
    }

    /// A video post: Telegram's CDN links expire, so onStart fetches a fresh one before the download.
    func testTelegramVideo() async throws {
        let outcome = try await run("telegram", url: sample("telegram_video", "https://t.me/telegram/459"), limit: 1)
        assertMedia(outcome, ["mp4"], "telegram")
    }

    /// A post without media: the extension's own message must reach the user.
    func testTelegramReportsPostsWithoutMedia() async throws {
        let folder = try directory("telegram")
        let pipeline = PluginPipeline(root: root.appendingPathComponent("telegram"), name: "telegram")
        let host = try XCTUnwrap(pipeline.host(try pipeline.install(folder)))
        defer { usedProfiles.append(contentsOf: pipeline.usedProfiles) }
        do {
            _ = try await host.resolve(TaskRequest(url: URL(string: "https://t.me/durov/583")!), timeout: 60)
            XCTFail("the post has no media")
        } catch {
            print("[telegram] error type \(type(of: error)): \(error)")
            let message = (error as? UserFacingError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("媒体"), message)
        }
    }

    /// Without the user's Baidu open-platform app (client id, secret, refresh token) the extension can
    /// only refuse, and it must do so with its own message instead of hanging.
    func testBaiduPanFailsCleanlyWithoutAnAccount() async throws {
        let folder = try directory("baiduwp")
        let pipeline = PluginPipeline(root: root.appendingPathComponent("baiduwp"), name: "baiduwp")
        let host = try XCTUnwrap(pipeline.host(try pipeline.install(folder)))
        defer { usedProfiles.append(contentsOf: pipeline.usedProfiles) }
        do {
            _ = try await host.resolve(TaskRequest(url: URL(string: "https://pan.baidu.com/s/1WsmMhDHLyt6e2-oPNv7TvQ?pwd=gty8")!),
                                       timeout: 60)
            XCTFail("share links are refused by the extension")
        } catch let error as UserFacingError {
            XCTAssertTrue(error.message.contains("分享链接"), error.message)
        }
        let started = Date()
        do {
            _ = try await host.resolve(TaskRequest(url: URL(string: "https://pan.baidu.com/disk/main#/index?category=all&path=%2Fapk")!),
                                       timeout: 60)
            XCTFail("no account, so the file list cannot be read")
        } catch {
            print("[baiduwp] without an account: \(error.localizedDescription.prefix(300))")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 59, "failed by timing out, not by an error")
    }
}
