import DMCore
import DMMedia
import DMTestSupport
import Foundation
import XCTest

final class FFmpegTests: XCTestCase {
    private var root: URL!
    private let core = FFmpeg()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// A film of three seconds: test pattern and a tone.
    private func make(_ name: String, _ more: String...) async throws {
        try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc=size=320x180:rate=10:duration=3", "-f", "lavfi", "-i", "sine=duration=3"] + more + [name], in: root))
    }

    private struct Probe: Decodable {
        struct Stream: Decodable { var codec_name: String?, codec_type: String?, width: Int?, nb_read_frames: String? }
        struct Format: Decodable { var format_name: String, duration: String? }
        var streams: [Stream], format: Format
        var codecs: [String] { streams.compactMap(\.codec_name) }
    }
    private func probe(_ name: String, _ more: [String] = []) async throws -> Probe {
        try JSONDecoder().decode(Probe.self, from: try await core.run(MediaJob(["-v", "error", "-show_streams", "-show_format", "-count_frames", "-of", "json"] + more + [name], tool: .ffprobe, in: root)))
    }

    func testEncodesWithTheSystemsEncodersAndReportsHowFarItIs() async throws {
        let seen = Seen<MediaProgressReport>()
        try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc=size=320x180:rate=30:duration=5", "-f", "lavfi", "-i", "sine=duration=5",
                                     "-c:v", "h264_videotoolbox", "-b:v", "500k", "-c:a", "aac", "a.mp4"], in: root, progress: { seen.add($0) }))
        let film = try await probe("a.mp4")
        XCTAssertEqual(film.codecs, ["h264", "aac"])
        XCTAssertEqual(film.streams[0].nb_read_frames, "150")
        XCTAssertEqual(try XCTUnwrap(seen.all.last?.seconds), 5, accuracy: 0.1)
        XCTAssertEqual(seen.all.last?.frame, 150)
        XCTAssertGreaterThan(seen.all.last?.bytes ?? 0, 10_000)
    }

    /// Should it end the app, it is known for whom it worked.
    func testItIsKnownForWhomItWorks() async throws {
        let seen = Seen<[RunLabel]>(), mine = RunLabel("ffmpeg", plugin: "market/mine")
        try await RunLabel.$current.withValue(mine) {
            _ = try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc=size=320x180:rate=10:duration=1", "a.mkv"], in: root, log: { _, _ in seen.add(CrashRecorder.running) }))
        }
        XCTAssertTrue(seen.all.first?.contains(mine) == true, "\(seen.all)")
        XCTAssertFalse(CrashRecorder.running.contains(mine))
    }

    /// What Gopeed's `convert` can make.
    func testEveryCodecAndContainerThereIs() async throws {
        try await make("a.mp4", "-c:v", "h264_videotoolbox", "-c:a", "aac")
        for (name, arguments, codecs) in [
            ("b.webm", ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-c:a", "libopus"], ["vp9", "opus"]),
            ("c.webm", ["-c:v", "libvpx", "-deadline", "realtime", "-c:a", "libopus"], ["vp8", "opus"]),
            ("d.mkv", ["-c", "copy"], ["h264", "aac"]), ("e.ts", ["-c", "copy"], ["h264", "aac"]),
            ("f.mov", ["-c:v", "hevc_videotoolbox", "-c:a", "copy"], ["hevc", "aac"]),
            ("g.mp3", ["-vn", "-c:a", "libmp3lame"], ["mp3"]), ("h.m4a", ["-vn", "-c:a", "alac"], ["alac"]), ("i.flac", ["-vn"], ["flac"]),
            ("j.png", ["-frames:v", "1"], ["png"]), ("k.gif", ["-an"], ["gif"]),
        ] {
            try await core.run(MediaJob(["-i", "a.mp4"] + arguments + [name], in: root))
            let made = try await probe(name)
            XCTAssertEqual(made.codecs, codecs, name)
        }
    }

    func testTheSystemsDecoderReadsWhatItsEncoderWrote() async throws {
        try await make("a.mp4", "-c:v", "h264_videotoolbox", "-c:a", "aac")
        let lines = Seen<String>()
        try await core.run(MediaJob(["-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld", "-i", "a.mp4", "-c:v", "hevc_videotoolbox", "-c:a", "copy", "b.mp4"], in: root, log: { line, _ in lines.add(line) }))
        let made = try await probe("b.mp4")
        XCTAssertEqual(made.codecs, ["hevc", "aac"], lines.all.joined(separator: "\n"))
        XCTAssertEqual(made.streams[0].nb_read_frames, "30")
    }

    /// The tools were made to run once and to end; here they run again and again, side by side, and also after a failure.
    func testRunsAfterEachOtherAndSideBySide() async throws {
        try await make("a.mp4", "-c:v", "h264_videotoolbox", "-c:a", "aac")
        for name in ["none.mp4", "a.mp4"] {
            do {
                try await core.run(MediaJob(["-i", name, "-c", "copy", "-bsf:v", "nonsense", "x.mkv"], in: root))
                XCTFail("worked")
            } catch let error as MediaError { XCTAssertFalse(error.message.isEmpty) }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask { [core, root] in
                    try await core.run(MediaJob(["-i", "a.mp4", "-c", "copy", "copy-\(index).mkv"], in: root!))
                    let out = try await core.run(MediaJob(["-v", "error", "-show_entries", "format=format_name", "-of", "default=nk=1:nw=1", "copy-\(index).mkv"], tool: .ffprobe, in: root!))
                    XCTAssertEqual(String(decoding: out, as: UTF8.self), "matroska,webm\n")
                }
            }
            try await group.waitForAll()
        }
    }

    func testStopping() async throws {
        let core = core, root = root!
        let work = Task { try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc=size=1920x1080:rate=60:duration=6000", "-c:v", "libvpx-vp9", "long.webm"], in: root)) }
        try await Task.sleep(nanoseconds: 700_000_000)
        let start = Date()
        work.cancel()
        do { try await work.value; XCTFail("went on") } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        // And one that waits for a server that says nothing.
        let silent = try TestHTTPServer { _ in Thread.sleep(forTimeInterval: 20); return .init() }
        defer { silent.stop() }
        let url = silent.baseURL + "/a.mp4"
        let waiting = Task { try await core.run(MediaJob(["-i", url, "-c", "copy", "w.mp4"], in: root, policy: .allowAll, transport: URLSessionTransport())) }
        try await Task.sleep(nanoseconds: 300_000_000)
        waiting.cancel()
        do { try await waiting.value; XCTFail("went on") } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
    }

    // MARK: What it may reach

    func testNothingOutsideOfItsFolder() async throws {
        let inside = root.appendingPathComponent("task"), secret = root.appendingPathComponent("secret.mp4")
        try FileManager.default.createDirectory(at: inside.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try await make("secret.mp4", "-c:v", "h264_videotoolbox", "-c:a", "aac")
        try FileManager.default.createSymbolicLink(at: inside.appendingPathComponent("link.mp4"), withDestinationURL: secret)
        try Data("ffconcat version 1.0\nfile '\(secret.path)'\n".utf8).write(to: inside.appendingPathComponent("list.txt"))
        try Data("#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3,\nfile://\(secret.path)\n#EXT-X-ENDLIST\n".utf8).write(to: inside.appendingPathComponent("list.m3u8"))
        for arguments in [["-i", secret.path], ["-i", "../secret.mp4"], ["-i", "sub/../../secret.mp4"], ["-i", "link.mp4"], ["-f", "concat", "-safe", "0", "-i", "list.txt"],
                          ["-allowed_extensions", "ALL", "-i", "list.m3u8"], ["-f", "lavfi", "-i", "movie=\(secret.path)"]] {
            do {
                try await core.run(MediaJob(arguments + ["-c", "copy", "out.mkv"], in: inside))
                XCTFail("opened \(arguments)")
            } catch is MediaError {}
        }
        try FileManager.default.copyItem(at: secret, to: inside.appendingPathComponent("sub/own.mp4"))
        for output in ["/tmp/indium-media-\(UUID().uuidString).mkv", "../out.mkv", root.appendingPathComponent("out.mkv").path] {
            do {
                try await core.run(MediaJob(["-i", "sub/own.mp4", "-c", "copy", output], in: inside))
                XCTFail("wrote \(output)")
            } catch is MediaError {}
        }
        try await core.run(MediaJob(["-i", "sub/own.mp4", "-c", "copy", "sub/out.mkv"], in: inside))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["secret.mp4", "task"])
    }

    func testWebAddressesGoThroughTheAppAndRawConnectionsThroughItsFirewall() async throws {
        try await make("a.mp4", "-c:v", "h264_videotoolbox", "-c:a", "aac", "-movflags", "+faststart")
        let film = try Data(contentsOf: root.appendingPathComponent("a.mp4"))
        let server = try TestHTTPServer { request in
            if request.path == "/moved" { return .init(status: 302, headers: [("Location", "/a.mp4")]) }
            guard request.headers["x-key"] == "1", request.headers["cookie"] == "sid=ok" else { return .init(status: 403) }
            guard let range = request.headers["range"], let from = Int(range.dropFirst(6).split(separator: "-")[0]) else { return .init(headers: [("Accept-Ranges", "bytes")], body: film) }
            return .init(status: 206, headers: [("Content-Range", "bytes \(from)-\(film.count - 1)/\(film.count)")], body: film.dropFirst(from))
        }
        defer { server.stop() }
        let port = try XCTUnwrap(URL(string: server.baseURL)?.port)
        let jar = MemoryCookieJar([HTTPCookie(properties: [.name: "sid", .value: "ok", .domain: "127.0.0.1", .path: "/"])!])
        func job(_ address: String, _ policy: NetworkPolicy) -> MediaJob {
            MediaJob(["-headers", "X-Key: 1\r\n", "-i", address, "-c", "copy", "web.mkv"], in: root, policy: policy, transport: URLSessionTransport(), cookieJar: jar)
        }
        let here = NetworkPolicy(allowedHosts: [HostPattern("127.0.0.1")])
        try await core.run(job(server.baseURL + "/moved", here))
        let made = try await probe("web.mkv")
        XCTAssertEqual(made.streams[0].nb_read_frames, "30")

        do {
            try await core.run(job(server.baseURL + "/a.mp4", NetworkPolicy(allowedHosts: [HostPattern("elsewhere.test")])))
            XCTFail("went through")
        } catch let error as MediaError { XCTAssertTrue(error.message.contains("firewall"), error.message) }
        // FFmpeg's own sockets: the address is asked about, and the name before it is looked up.
        for (address, policy, works) in [("tcp://127.0.0.1:\(port)", here, true), ("tcp://127.0.0.1:\(port)", NetworkPolicy.denyAll, false), ("tcp://localhost:\(port)", NetworkPolicy(allowedHosts: [HostPattern("elsewhere.test")]), false)] {
            do {
                try await core.run(MediaJob(["-rw_timeout", "500000", "-f", "rawvideo", "-video_size", "16x16", "-i", address, "-t", "0.01", "-f", "null", "-"], in: root, policy: policy))
                XCTAssertTrue(works, address)
            } catch let error as MediaError { XCTAssertEqual(error.message.contains("firewall"), !works, error.message) }
        }
    }

    /// Much more than is kept: the connection is let go and taken up again.
    func testAFastServerAndASlowReader() async throws {
        let size = 60 << 20
        let server = try TestHTTPServer { request in
            let from = request.headers["range"].flatMap { Int($0.dropFirst(6).split(separator: "-")[0]) } ?? 0
            return .init(status: 206, headers: [("Content-Range", "bytes \(from)-\(size - 1)/\(size)")], body: Data(count: size - from))
        }
        defer { server.stop() }
        try await core.run(MediaJob(["-f", "s16le", "-ar", "48000", "-ac", "2", "-i", server.baseURL + "/raw", "-c:a", "flac", "-f", "null", "-"], in: root, policy: .allowAll, transport: URLSessionTransport()))
        XCTAssertGreaterThan(server.requests.count, 1)
        XCTAssertGreaterThan(server.requests.last?.headers["range"].flatMap { Int($0.dropFirst(6).split(separator: "-")[0]) } ?? 0, 0)
    }

    func testJoiningFilesOfDifferentFolders() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("parts: 1"), withIntermediateDirectories: true)
        try await make("file:parts: 1/v.mp4", "-an", "-c:v", "h264_videotoolbox")
        try await make("s.m4a", "-vn", "-c:a", "aac")
        for name in ["all.mp4", "all.mkv", "all.ts"] {
            try await core.join([MediaInput(root.appendingPathComponent("parts: 1/v.mp4"), ["v:0"]), MediaInput(root.appendingPathComponent("s.m4a"), ["a:0"])], to: root.appendingPathComponent(name))
            let made = try await probe(name)
            XCTAssertEqual(made.codecs, ["h264", "aac"], name)
            XCTAssertEqual(try XCTUnwrap(made.format.duration.flatMap(Double.init)), 3, accuracy: 0.2)
        }
    }
}

private final class Seen<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [T] = []
    var all: [T] { lock.withLock { list } }
    func add(_ item: T) { lock.withLock { list.append(item) } }
}
