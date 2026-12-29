import DMCore
#if canImport(DMCurl)
import DMCurl
#endif
import DMMedia
import DMTestSupport
import Foundation
#if canImport(Android)
import Android
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

final class FFmpegTests: XCTestCase {
    private var root: URL!
    private let core = FFmpeg()
    #if canImport(DMCurl)
    private let transport: any HTTPTransport = CurlTransport()
    #else
    private let transport: any HTTPTransport = URLSessionTransport()
    #endif

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    #if canImport(Android)
    /// The system's encoders answer on threads that every app has, and a program of its own has to start.
    override class func setUp() {
        guard let binder = dlopen("libbinder_ndk.so", RTLD_NOW), let start = dlsym(binder, "ABinderProcess_startThreadPool") else { return }
        unsafeBitCast(start, to: (@convention(c) () -> Void).self)()
    }
    #endif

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
                                     "-c:v", "h264", "-b:v", "500k", "-c:a", "aac", "a.mp4"], in: root, progress: { seen.add($0) }))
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
        try await make("a.mp4", "-c:v", "h264", "-c:a", "aac")
        for (name, arguments, codecs) in [
            ("b.webm", ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-c:a", "libopus"], ["vp9", "opus"]),
            ("c.webm", ["-c:v", "libvpx", "-deadline", "realtime", "-c:a", "libopus"], ["vp8", "opus"]),
            ("d.mkv", ["-c", "copy"], ["h264", "aac"]), ("e.ts", ["-c", "copy"], ["h264", "aac"]),
            ("f.mov", ["-c:v", "hevc", "-c:a", "copy"], ["hevc", "aac"]),
            ("g.mp3", ["-vn", "-c:a", "libmp3lame"], ["mp3"]), ("h.m4a", ["-vn", "-c:a", "alac"], ["alac"]), ("i.flac", ["-vn"], ["flac"]),
            ("j.png", ["-frames:v", "1"], ["png"]), ("k.gif", ["-an"], ["gif"]),
        ] {
            try await core.run(MediaJob(["-i", "a.mp4"] + arguments + [name], in: root))
            let made = try await probe(name)
            XCTAssertEqual(made.codecs, codecs, name)
        }
    }

    #if canImport(Darwin)
    func testTheSystemsDecoderReadsWhatItsEncoderWrote() async throws {
        try await make("a.mp4", "-c:v", "h264", "-c:a", "aac")
        let lines = Seen<String>()
        try await core.run(MediaJob(["-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld", "-i", "a.mp4", "-c:v", "hevc", "-c:a", "copy", "b.mp4"], in: root, log: { line, _ in lines.add(line) }))
        let made = try await probe("b.mp4")
        XCTAssertEqual(made.codecs, ["hevc", "aac"], lines.all.joined(separator: "\n"))
        XCTAssertEqual(made.streams[0].nb_read_frames, "30")
    }
    #else
    /// FFmpeg has none of its own: Android's system decodes it, and dav1d on Linux.
    func testDecodesAV1() async throws {
        try XCTUnwrap(Data(base64Encoded: Self.av1)).write(to: root.appendingPathComponent("a.mkv"))
        try await core.run(MediaJob(["-i", "a.mkv", "-c:v", "h264", "b.mp4"], in: root))
        let made = try await probe("b.mp4")
        XCTAssertEqual(made.codecs, ["h264"])
        XCTAssertEqual(made.streams[0].nb_read_frames, "10")
    }
    /// The system's decoder is at its end before it has said what the pictures are like.
    func testDecodesAV1ThatIsOverAtOnce() async throws {
        try XCTUnwrap(Data(base64Encoded: Self.av1)).write(to: root.appendingPathComponent("a.mkv"))
        for count in 1...3 {
            try await core.run(MediaJob(["-t", "\(Double(count) / 10 - 0.05)", "-i", "a.mkv", "-c:v", "h264", "\(count).mp4"], in: root))
            let made = try await probe("\(count).mp4")
            XCTAssertEqual(made.streams.first?.nb_read_frames, "\(count)")
        }
    }
    /// Ten pictures of 128 by 96.
    private static let av1 = """
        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\
        uPs4EAt4r3gQHxggGg8IEJ
        """
    #endif

    /// The tools were made to run once and to end; here they run again and again, side by side, and also after a failure.
    func testRunsAfterEachOtherAndSideBySide() async throws {
        try await make("a.mp4", "-c:v", "h264", "-c:a", "aac")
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
        // The encoder keeps 25 pictures back, and as large as these they take it longer than what is allowed below.
        let work = Task { try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc2=size=2560x1440:rate=60:duration=6000", "-c:v", "libvpx-vp9", "long.webm"], in: root)) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let start = Date()
        work.cancel()
        do { try await work.value; XCTFail("went on") } catch is CancellationError {}
        // (It would take hours, and a busy computer needs seconds to stop it.)
        XCTAssertLessThan(Date().timeIntervalSince(start), 60)
        // And one that waits for a server that says nothing.
        let silent = try TestHTTPServer { _ in Thread.sleep(forTimeInterval: 200); return .init() }
        defer { silent.stop() }
        let url = silent.baseURL + "/a.mp4"
        let waiting = Task { try await core.run(MediaJob(["-i", url, "-c", "copy", "w.mp4"], in: root, policy: .allowAll, transport: transport)) }
        try await Task.sleep(nanoseconds: 300_000_000)
        waiting.cancel()
        do { try await waiting.value; XCTFail("went on") } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 120)
    }

    // MARK: What it may reach

    /// Its own rule: a file that is there stays, unless `-y` says otherwise.
    func testAFileThatIsThereStays() async throws {
        let file = root.appendingPathComponent("a.mkv"), text = Data("the user's".utf8)
        try text.write(to: file)
        do {
            try await make("a.mkv")
            XCTFail("written over")
        } catch { XCTAssertTrue("\(error.localizedDescription)".contains("already exists"), error.localizedDescription) }
        XCTAssertEqual(try Data(contentsOf: file), text)
        try await make("a.mkv", "-y")
        XCTAssertGreaterThan(try Data(contentsOf: file).count, 1000)
        // What the app itself makes begins anew after a run that broke off.
        try text.write(to: root.appendingPathComponent("b.mp4"))
        try await core.join([MediaInput(file)], to: root.appendingPathComponent("b.mp4"))
        let film = try await probe("b.mp4")
        XCTAssertEqual(film.streams.count, 2)
    }

    func testNothingOutsideOfItsFolder() async throws {
        let inside = root.appendingPathComponent("task"), secret = root.appendingPathComponent("secret.mp4")
        try FileManager.default.createDirectory(at: inside.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try await make("secret.mp4", "-c:v", "h264", "-c:a", "aac")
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
        try await make("a.mp4", "-c:v", "h264", "-c:a", "aac", "-movflags", "+faststart")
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
            MediaJob(["-headers", "X-Key: 1\r\n", "-i", address, "-c", "copy", "web.mkv"], in: root, policy: policy, transport: transport, cookieJar: jar)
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
        try await core.run(MediaJob(["-readrate", "3", "-f", "s16le", "-ar", "384000", "-ac", "8", "-i", server.baseURL + "/raw", "-c:a", "pcm_s16le", "-f", "null", "-"], in: root, policy: .allowAll, transport: transport))
        XCTAssertGreaterThan(server.requests.count, 1)
        XCTAssertGreaterThan(server.requests.last?.headers["range"].flatMap { Int($0.dropFirst(6).split(separator: "-")[0]) } ?? 0, 0)
    }

    func testJoiningFilesOfDifferentFolders() async throws {
        #if os(Windows)
        let parts = "parts, 1"
        #else
        let parts = "parts: 1"
        #endif
        try FileManager.default.createDirectory(at: root.appendingPathComponent(parts), withIntermediateDirectories: true)
        try await make("file:\(parts)/v.mp4", "-an", "-c:v", "h264")
        try await make("s.m4a", "-vn", "-c:a", "aac")
        for name in ["all.mp4", "all.mkv", "all.ts"] {
            try await core.join([MediaInput(root.appendingPathComponent("\(parts)/v.mp4"), ["v:0"]), MediaInput(root.appendingPathComponent("s.m4a"), ["a:0"])], to: root.appendingPathComponent(name))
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
