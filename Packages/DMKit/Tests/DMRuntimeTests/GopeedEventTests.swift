import DMCore
@testable import DMRuntime
import DMTestSupport
import XCTest

final class ReadableStreamTests: XCTestCase {
    private var host: JSRuntimeHost!

    override func setUp() {
        super.setUp()
        host = JSRuntimeHost(configuration: JSRuntimeConfiguration(defaultTimeout: 10))
    }

    override func tearDown() {
        host.close()
        super.tearDown()
    }

    func testPushPullCancelAndIteration() async throws {
        let value = try await host.evaluate("""
        (async () => {
          const out = [];
          // push: everything enqueued in start()
          const pushed = new ReadableStream({ start(c) { c.enqueue(1); c.enqueue(2); c.close(); } });
          const r = pushed.getReader();
          out.push(pushed.locked);
          for (;;) { const { value, done } = await r.read(); if (done) break; out.push(value); }
          // pull: one chunk per read
          let n = 0;
          const pulled = new ReadableStream({ pull(c) { n++; if (n > 3) c.close(); else c.enqueue(n * 10); } });
          for await (const v of pulled) out.push(v);
          // cancel reaches the source
          let reason = null;
          const cancelled = new ReadableStream({ pull(c) { c.enqueue('x'); }, cancel(why) { reason = why; } });
          await cancelled.cancel('stop');
          out.push(reason);
          // errors reject reads
          const broken = new ReadableStream({ pull() { throw new TypeError('boom'); } });
          try { await broken.getReader().read(); } catch (e) { out.push(e.message); }
          // Blob.stream and ReadableStream.from
          const text = await new Response('').text(); // fetch API untouched
          const chunks = [];
          for await (const c of new Blob(['ab', 'cd']).stream()) chunks.push(new TextDecoder().decode(c));
          out.push(chunks.join(''));
          for await (const v of ReadableStream.from(['p', 'q'])) out.push(v);
          return out.concat([text]);
        })()
        """)
        XCTAssertEqual(value, [true, 1, 2, 10, 20, 30, "stop", "boom", "abcd", "p", "q", ""])
    }
}

final class GopeedEventTests: XCTestCase {
    static let fixtures = sourceFile(#filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)
    private let logs = LogCollector()
    var tempRoot: URL!

    override func setUp() {
        super.setUp()
        StubTransport.reset()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("gopeed-events-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    func makeHost(_ fixture: String, hosts: [String], storage: KeyValueStore = MemoryKeyValueStore(),
                          blobs: GopeedBlobRegistry? = nil, media: (any MediaCore)? = RecordingMedia()) throws -> GopeedExtensionHost {
        let directory = Self.fixtures.appendingPathComponent(fixture)
        return GopeedExtensionHost(directory: directory, manifest: try GopeedManifest.load(from: directory),
                                   storage: storage,
                                   network: NetworkPolicy(allowedHosts: hosts.map { HostPattern($0) }),
                                   logger: logs.logger, hostVersion: "0.2.0-test",
                                   transport: StubTransport(), blobs: blobs, media: media)
    }

    func stubMedia() throws { try Self.stubMedia() }

    static func stubMedia() throws {
        let media = Self.fixtures.appendingPathComponent("media")
        for (name, type) in [("video", "video/mp4"), ("audio", "audio/mp4")] {
            let body = try Data(contentsOf: media.appendingPathComponent("\(name).m4s"))
            StubTransport.stub("https://media.example.test/\(name).m4s",
                                 .init(headers: ["Content-Type": type, "Content-Length": "\(body.count)"], body: body))
        }
    }

    // MARK: onStart / onError / onDone

    func testOnStartRewritesTheRequest() async throws {

        StubTransport.stubJSON("https://api.example.test/link?id=a", #"{"url":"https://cdn.example.test/a?sig=expired"}"#)
        let host = try makeHost("task-events", hosts: ["api.example.test"])
        let resource = try await host.resolve(TaskRequest(url: URL(string: "https://files.example.test/page/1")!))
        let request = try XCTUnwrap(resource?.files.first?.request)
        XCTAssertEqual(request.labels["fixtures@task-events"], "1")
        XCTAssertTrue(host.handles(event: "onStart", request: request))
        XCTAssertFalse(host.handles(event: "onStart", request: TaskRequest(url: request.url)))

        let result = try await host.runTaskEvent("onStart", task: GopeedTaskSnapshot(
            id: "1", name: "a.bin", status: "running", request: request))
        let updated = try XCTUnwrap(result).request
        XCTAssertEqual(updated.url.absoluteString, "https://cdn.example.test/a?sig=expired")
        XCTAssertEqual(updated.headers["x-token"] ?? updated.headers["X-Token"], "abc")
        XCTAssertEqual(updated.labels["started"], "1")
        XCTAssertEqual(updated.labels["id"], "a")
        XCTAssertEqual(result?.continued, false)
    }

    func testOnErrorCanContinueAndOnDoneRuns() async throws {
        let storage = MemoryKeyValueStore()
        let host = try makeHost("task-events", hosts: [], storage: storage)
        let request = TaskRequest(url: URL(string: "https://cdn.example.test/a?sig=expired")!,
                                  labels: ["fixtures@task-events": "1"])
        let snapshot = GopeedTaskSnapshot(id: "1", name: "a.bin", status: "error", request: request)

        let renewed = try await host.runTaskEvent("onError", task: snapshot, error: "HTTP 403")
        XCTAssertEqual(renewed?.continued, true)
        XCTAssertEqual(renewed?.request.url.absoluteString, "https://cdn.example.test/a?sig=fresh")
        XCTAssertEqual(renewed?.request.headers, ["X-Token": "renewed"])

        let other = try await host.runTaskEvent("onError", task: snapshot, error: "timed out")
        XCTAssertEqual(other?.continued, false)
        XCTAssertEqual(other?.request, request)

        _ = try await host.runTaskEvent("onDone", task: snapshot)
        XCTAssertEqual(storage.get("done"), "https://cdn.example.test/a?sig=expired")
    }

    // MARK: blob + ffmpeg

    func testBlobRuntimeIsMissingWithoutRegistry() async throws {
        let host = try makeHost("blob-merge", hosts: ["media.example.test"])
        do {
            _ = try await host.resolve(TaskRequest(url: URL(string: "https://media.example.test/watch/1")!))
            XCTFail("expected an error")
        } catch let error as UserFacingError {
            XCTAssertEqual(error.message, "no blob runtime")
        }
    }

    func testBlobsStreamAndMerge() async throws {

        try stubMedia()
        let blobs = GopeedBlobRegistry(directory: tempRoot.appendingPathComponent("blobs"))
        let host = try makeHost("blob-merge", hosts: ["media.example.test"], blobs: blobs)
        let resource = try await host.resolve(TaskRequest(url: URL(string: "https://media.example.test/watch/1")!))
        let files = try XCTUnwrap(resource?.files)
        XCTAssertEqual(files.map(\.name), ["video.mp4", "note.txt", "factory.mp4"])
        XCTAssertTrue(files.allSatisfy { $0.request.isBlob && blobs.contains($0.request.url) })
        XCTAssertEqual(files[0].request.rawURL?.absoluteString, "https://media.example.test/watch/1")
        XCTAssertEqual(blobs.liveRuntimeCount, 1, "the resolve runtime stays alive for its blob URLs")

        let note = try await blobs.open(files[1].request.url)
        XCTAssertEqual(try String(contentsOf: note.file, encoding: .utf8), "hello world")
        XCTAssertEqual(note.contentType, "text/plain")

        let progress = ProgressRecorder()
        let merged = try await blobs.open(files[0].request.url) { progress.add($0) }
        try assertMergedMedia(merged.file, title: "Fixture")
        XCTAssertGreaterThan(progress.last?.received ?? 0, 10_000)
        XCTAssertNotNil(progress.last?.expected)
        let referers = StubTransport.requests.filter { $0.url.path.hasSuffix(".m4s") }.map { $0.headers["referer"] }
        XCTAssertEqual(referers, ["https://media.example.test/", "https://media.example.test/"])

        let factory = try await blobs.open(files[2].request.url)
        try assertMergedMedia(factory.file, title: nil)
    }

    /// `merge` into other containers with subtitles, and `convert`, as FFmpeg is asked for them.
    func testMergeAndConvertAskTheMediaCore() async throws {
        try stubMedia()
        StubTransport.stub("https://media.example.test/subtitle.srt", .init(body: Data("1".utf8)))
        let blobs = GopeedBlobRegistry(directory: tempRoot.appendingPathComponent("blobs")), media = RecordingMedia()
        let host = try makeHost("blob-convert", hosts: ["media.example.test"], blobs: blobs, media: media)
        let files = try await host.resolve(TaskRequest(url: URL(string: "https://media.example.test/convert/1")!))?.files ?? []
        XCTAssertEqual(files.map(\.name), ["all.mkv", "film.webm", "sound.mp3", "refused.txt"])
        var asked: [[String]] = []
        for file in files.prefix(3) {
            _ = try await blobs.open(file.request.url)
            asked.append(try XCTUnwrap(media.jobs.last { $0.tool == .ffmpeg }).arguments)
        }
        func has(_ list: [String], _ words: String...) -> Bool { list.indices.contains { list[$0...].starts(with: words) } }
        XCTAssertTrue(has(asked[0], "-map", "0:v:0", "-map", "1:a:0", "-map", "2:s:0", "-c", "copy") && has(asked[0], "-metadata", "title=All", "-f", "matroska"), "\(asked[0])")
        XCTAssertTrue(has(asked[1], "-c:v", "libvpx-vp9") && has(asked[1], "-c:a", "libopus") && has(asked[1], "-f", "webm"), "\(asked[1])")
        XCTAssertTrue(has(asked[2], "-vn") && has(asked[2], "-c:a", "libmp3lame", "-b:a", "320k") && has(asked[2], "-f", "mp3"), "\(asked[2])")
        let refused = try await blobs.open(files[3].request.url)
        XCTAssertEqual(try String(contentsOf: refused.file, encoding: .utf8), "TypeError,TypeError")
    }

    func testMergeWithoutAMediaCoreFails() async throws {

        try stubMedia()
        let blobs = GopeedBlobRegistry(directory: tempRoot.appendingPathComponent("blobs"))
        let host = try makeHost("blob-merge", hosts: ["media.example.test"], blobs: blobs, media: nil)
        let resource = try await host.resolve(TaskRequest(url: URL(string: "https://media.example.test/watch/1")!))
        let files = try XCTUnwrap(resource?.files)
        do {
            _ = try await blobs.open(files[0].request.url)
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue("\(error)".contains("ffmpeg is not available"), "\(error)")
        }
    }

    func testOnStartRefreshReplacesTheBlobAndReleasesTheOldRuntime() async throws {
        try stubMedia()
        let blobs = GopeedBlobRegistry(directory: tempRoot.appendingPathComponent("blobs"))
        let host = try makeHost("blob-merge", hosts: ["media.example.test"], blobs: blobs)
        let resolved = try await host.resolve(TaskRequest(url: URL(string: "https://media.example.test/watch/1")!))
        let files = try XCTUnwrap(resolved?.files)
        let old = files[0].request

        let started = try await host.runTaskEvent("onStart", task: GopeedTaskSnapshot(
            id: "v", name: "video.mp4", status: "running", request: old))
        let fresh = try XCTUnwrap(started).request
        XCTAssertNotEqual(fresh.url, old.url)
        XCTAssertTrue(fresh.isBlob)
        XCTAssertEqual(fresh.labels["refreshed"], "1")
        XCTAssertFalse(blobs.contains(old.url), "onStart revoked the old URL")
        XCTAssertTrue(blobs.contains(fresh.url))
        XCTAssertEqual(blobs.liveRuntimeCount, 2)

        // Once the other URLs of the resolve runtime go, that runtime closes.
        blobs.release(owner: host.manifest.identity)
        XCTAssertEqual(blobs.liveRuntimeCount, 0)
        XCTAssertFalse(blobs.contains(fresh.url))
    }

    // MARK: helpers

    /// The file is what RecordingMuxer wrote for the fixture's video.m4s and audio.m4s.
    func assertMergedMedia(_ url: URL, title: String?, file: StaticString = #filePath,
                                   line: UInt = #line) throws {
        let media = Self.fixtures.appendingPathComponent("media")
        let video = try Data(contentsOf: media.appendingPathComponent("video.m4s")).count
        let audio = try Data(contentsOf: media.appendingPathComponent("audio.m4s")).count
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("merged \(video)+\(audio)"), text, file: file, line: line)
        if let title { XCTAssertTrue(text.contains("title=\(title)"), text, file: file, line: line) }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MediaProgress] = []
    func add(_ p: MediaProgress) { lock.withLock { items.append(p) } }
    var last: MediaProgress? { lock.withLock { items.last } }
}

/// Stands in for the media core: writes the sizes of the inputs and the arguments into the output.
final class RecordingMedia: MediaCore, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [MediaJob] = []
    var jobs: [MediaJob] { lock.withLock { list } }
    /// What ffprobe says.
    var probe = #"{"streams":[{"codec_name":"h264","codec_type":"video","bit_rate":"1000000"},{"codec_name":"aac","codec_type":"audio"}]}"#

    func run(_ job: MediaJob) async throws -> Data {
        lock.withLock { list.append(job) }
        guard job.tool == .ffmpeg else { return Data(probe.utf8) }
        func file(_ name: String) -> URL { job.folder.appendingPathComponent(name.hasPrefix("file:") ? String(name.dropFirst(5)) : name) }
        let sizes = try job.arguments.indices.filter { job.arguments[$0] == "-i" }.map { try Data(contentsOf: file(job.arguments[$0 + 1])).count }
        if job.arguments.contains("fail") { throw MediaError("Invalid data found") }
        job.progress?(MediaProgressReport(seconds: 1.5, bytes: 10, speed: 2, frame: 3))
        try await Task.sleep(nanoseconds: job.arguments.contains("slow") ? 20_000_000_000 : job.arguments.contains("later") ? 2_500_000_000 : 1_000_000)
        try Data((["merged " + sizes.map(String.init).joined(separator: "+")] + job.arguments).joined(separator: " ").utf8).write(to: file(job.arguments.last!))
        return Data()
    }
}
