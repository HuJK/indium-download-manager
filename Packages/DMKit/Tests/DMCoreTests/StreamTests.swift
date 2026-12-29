import XCTest
@testable import DMCore
import DMTestSupport

final class HLSPlaylistTests: XCTestCase {
    let base = URL(string: "https://cdn.test/v/master.m3u8")!

    func testAMasterPlaylistPicksTheBestVariantAndItsAudio() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="audio/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud"
        360/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,AUDIO="aud"
        720/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,AUDIO="aud"
        https://other.test/1080.m3u8
        """
        guard case .master(let master) = try HLSPlaylist.parse(text, base: base) else { return XCTFail("not a master") }
        XCTAssertEqual(master.variants.count, 3)
        XCTAssertEqual(master.choose()?.url.absoluteString, "https://other.test/1080.m3u8")
        XCTAssertEqual(master.choose(height: 720)?.url.absoluteString, "https://cdn.test/v/720/index.m3u8")
        XCTAssertEqual(master.choose(height: 100)?.height, 360)
        let variant = try XCTUnwrap(master.choose())
        XCTAssertEqual(master.audio(for: variant)?.url?.absoluteString, "https://cdn.test/v/audio/en.m3u8")
    }

    func testAMediaPlaylistKeepsKeysRangesAndTheInitSection() throws {
        let text = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="700@0"
        #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/k1",IV=0x000102030405060708090a0b0c0d0e0f
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:1000@700
        all.mp4
        #EXTINF:3.5,
        #EXT-X-BYTERANGE:500
        all.mp4
        #EXT-X-KEY:METHOD=AES-128,URI="k2"
        #EXTINF:2.0,
        seg3.m4s
        #EXT-X-KEY:METHOD=NONE
        #EXT-X-DISCONTINUITY
        #EXTINF:1.0,
        seg4.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let media) = try HLSPlaylist.parse(text, base: base) else { return XCTFail("not media") }
        XCTAssertTrue(media.ended)
        XCTAssertTrue(media.isFragmentedMP4)
        XCTAssertEqual(media.duration, 10.5, accuracy: 0.001)
        XCTAssertEqual(media.segments.map(\.sequence), [10, 11, 12, 13])
        XCTAssertEqual(media.segments[0].range?.header, "bytes=700-1699")
        // A range without an offset follows the previous range of the same file.
        XCTAssertEqual(media.segments[1].range?.header, "bytes=1700-2199")
        XCTAssertEqual(media.segments[0].map?.range?.header, "bytes=0-699")
        XCTAssertEqual(media.segments[0].key?.iv(sequence: 10), Data(0..<16))
        // Without an IV the media sequence number is the IV.
        XCTAssertEqual(media.segments[2].key?.url?.absoluteString, "https://cdn.test/v/k2")
        XCTAssertEqual(media.segments[2].key?.iv(sequence: 12), Data(repeating: 0, count: 15) + Data([12]))
        XCTAssertNil(media.segments[3].key)
        XCTAssertTrue(media.segments[3].discontinuity)
    }

    func testOtherTextIsNotAPlaylist() {
        XCTAssertThrowsError(try HLSPlaylist.parse("<html></html>", base: base)) { error in
            XCTAssertEqual(error as? HLSPlaylist.ParseError, .notAPlaylist)
        }
        XCTAssertThrowsError(try HLSPlaylist.parse("#EXTM3U\n#EXT-X-ENDLIST\n", base: base))
    }

    func testQuotedAttributesMayHoldCommas() {
        let a = HLSPlaylist.attributes(#"BANDWIDTH=1,CODECS="avc1.64001f,mp4a.40.2",NAME="a=b""#)
        XCTAssertEqual(a["CODECS"], "avc1.64001f,mp4a.40.2")
        XCTAssertEqual(a["NAME"], "a=b")
        XCTAssertEqual(a["BANDWIDTH"], "1")
    }
}

final class DASHManifestTests: XCTestCase {
    let base = URL(string: "https://cdn.test/d/manifest.mpd")!

    func testATemplateWithNumbersAndATimeline() throws {
        let mpd = """
        <?xml version="1.0"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT10S">
          <BaseURL>media/</BaseURL>
          <Period>
            <AdaptationSet contentType="video" mimeType="video/mp4">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1"
                  initialization="$RepresentationID$/init.mp4" media="$RepresentationID$/seg-$Number%03d$.m4s"/>
              <Representation id="v720" bandwidth="2000000" width="1280" height="720"/>
              <Representation id="v1080" bandwidth="4000000" width="1920" height="1080"/>
            </AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" lang="en">
              <Representation id="a1" bandwidth="128000" codecs="mp4a.40.2">
                <SegmentTemplate timescale="48000" initialization="a/init.mp4" media="a/$Time$.m4s">
                  <SegmentTimeline><S t="0" d="96000" r="2"/><S d="48000"/></SegmentTimeline>
                </SegmentTemplate>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let manifest = try DASHManifest.parse(Data(mpd.utf8), base: base)
        let (video, audio) = manifest.choose()
        XCTAssertEqual(video?.id, "v1080")
        XCTAssertEqual(video?.initialization?.absoluteString, "https://cdn.test/d/media/v1080/init.mp4")
        XCTAssertEqual(video?.segments.map(\.lastPathComponent), ["seg-001.m4s", "seg-002.m4s", "seg-003.m4s"])
        XCTAssertEqual(manifest.choose(height: 720).video?.id, "v720")
        XCTAssertEqual(audio?.language, "en")
        XCTAssertEqual(audio?.segments.map(\.lastPathComponent), ["0.m4s", "96000.m4s", "192000.m4s", "288000.m4s"])
        XCTAssertEqual(audio?.starts, [0, 2, 4, 6])
        XCTAssertEqual(audio?.seconds, 7)
    }

    func testASegmentListAndASingleFile() throws {
        let mpd = """
        <MPD type="static" mediaPresentationDuration="PT1M"><Period>
          <AdaptationSet mimeType="video/mp4">
            <Representation id="1" bandwidth="1" height="480">
              <SegmentList><Initialization sourceURL="i.mp4"/><SegmentURL media="s1.m4s"/><SegmentURL media="s2.m4s"/></SegmentList>
            </Representation>
          </AdaptationSet>
          <AdaptationSet mimeType="audio/mp4">
            <Representation id="2" bandwidth="1"><BaseURL>https://audio.test/track.m4a</BaseURL><SegmentBase indexRange="0-100"/></Representation>
          </AdaptationSet>
        </Period></MPD>
        """
        let manifest = try DASHManifest.parse(Data(mpd.utf8), base: base)
        XCTAssertEqual(manifest.duration, 60)
        XCTAssertEqual(manifest.videos.first?.segments.map(\.lastPathComponent), ["s1.m4s", "s2.m4s"])
        XCTAssertEqual(manifest.videos.first?.initialization?.lastPathComponent, "i.mp4")
        XCTAssertEqual(manifest.audios.first?.segments.map(\.absoluteString), ["https://audio.test/track.m4a"])
        XCTAssertEqual(manifest.videos.first?.starts, [0, 30], "nobody says how long they are")
        XCTAssertEqual(manifest.audios.first?.indexEnd, 100)
    }

    func testMarkedUpWordsArePlain() throws {
        let mpd = """
        <?xml version="1.0"?>
        <!DOCTYPE d:MPD [<!ENTITY own "file:///etc/passwd">]>
        <d:MPD xmlns:d="urn:mpeg:dash:schema:mpd:2011"><!-- <d:Period> --><d:Period>
          <d:AdaptationSet mimeType="video/mp4"><d:Representation id="a&#x4E2D;" bandwidth="1">
            <d:BaseURL><![CDATA[v.mp4?a=1&b=]]>2&amp;c=3</d:BaseURL>
          </d:Representation></d:AdaptationSet>
          <d:AdaptationSet mimeType="audio/mp4"><d:Representation id="2" bandwidth="1">
            <d:SegmentList><d:SegmentURL media="s.m4s?t=1&amp;u=&quot;2&quot;"/></d:SegmentList>
          </d:Representation></d:AdaptationSet>
        </d:Period></d:MPD>
        """
        let manifest = try DASHManifest.parse(Data(mpd.utf8), base: base)
        XCTAssertEqual(manifest.videos.first?.id, "a\u{4E2D}")
        XCTAssertEqual(manifest.videos.first?.segments.map(\.absoluteString), ["https://cdn.test/d/v.mp4?a=1&b=2&c=3"])
        XCTAssertEqual(manifest.audios.first?.segments.first?.query?.removingPercentEncoding, "t=1&u=\"2\"")
        XCTAssertThrowsError(try DASHManifest.parse(Data("<MPD><Period></MPD>".utf8), base: base), "not well formed")
    }

    func testLiveManifestsAreRefused() {
        XCTAssertThrowsError(try DASHManifest.parse(Data(#"<MPD type="dynamic"><Period/></MPD>"#.utf8), base: base)) {
            XCTAssertEqual($0 as? DASHManifest.ParseError, .live)
        }
        XCTAssertThrowsError(try DASHManifest.parse(Data("hello".utf8), base: base))
    }

    func testDurations() {
        XCTAssertEqual(DASHManifest.seconds("PT1H2M3.5S"), 3723.5)
        XCTAssertEqual(DASHManifest.seconds("P1DT1S"), 86401)
        XCTAssertEqual(DASHManifest.fill("$RepresentationID$-$Number%05d$-$$-$Time$", id: "x", bandwidth: 5, number: 42, time: 7), "x-00042-$-7")
    }
}

/// A made-up track with one frame a second, whose bytes say which one it is.
struct Clip {
    var isVideo = true
    var scale: Int64 = 90_000
    /// Seconds its head takes away, and seconds of nothing before that.
    var edit = 0.0
    var empty = 0.0

    var head: Data {
        Box("ftyp") { $0.text("isom"); $0.u32(0) }.data + Box("moov") { moov in
            moov.movieHeader(length: 0, tracks: 1)
            let look = TrackLook(isVideo: isVideo, timescale: scale, language: 0x55c4, matrix: Data(), width: isVideo ? 64 << 16 : 0, height: isVideo ? 48 << 16 : 0)
            moov.track(1, look, length: 0, shown: 0, edits: { edts in
                edts.box("elst") {
                    $0.u32(0); $0.u32(2)
                    $0.u32(UInt32(empty * 1000)); $0.u32(.max); $0.u32(0x1_0000)
                    $0.u32(0); $0.u32(UInt32(edit * Double(scale))); $0.u32(0x1_0000)
                }
            }) { stbl in
                stbl.box("stsd") { $0.u32(0); $0.u32(1); $0.box(isVideo ? "avc1" : "mp4a") { $0.append(Data(count: 28)) } }
            }
            moov.box("mvex") { $0.box("trex") { $0.u32(0); $0.u32(1); $0.u32(1); $0.u32(0); $0.u32(0); $0.u32(0) } }
        }.data
    }

    /// `frames`: their bytes; the first one is at `at` seconds on the segment's own clock.
    /// - Parameter length: of a frame, in ticks; nil: a second.
    func segment(_ frames: [String], at: Double, length: Int64? = nil) -> Data {
        func moof(_ size: Int) -> Data {
            Box("moof") { moof in
                moof.box("mfhd") { $0.u32(0); $0.u32(1) }
                moof.box("traf") { traf in
                    traf.box("tfhd") { $0.u32(0x2_0000); $0.u32(1) }
                    traf.box("tfdt") { $0.u32(0x100_0000); $0.u64(UInt64(at * Double(scale))) }
                    traf.box("trun") { out in
                        out.u32(0x701); out.u32(UInt32(frames.count)); out.u32(UInt32(size + 8))
                        frames.forEach { out.u32(UInt32(length ?? scale)); out.u32(UInt32($0.utf8.count)); out.u32(0x200_0000) }
                    }
                }
            }.data
        }
        return moof(moof(0).count) + Box("mdat") { out in frames.forEach { out.text($0) } }.data
    }

    /// `v3@7.0`: every frame of a film, and when it is shown.
    static func frames(_ film: URL) throws -> [String] {
        let data = try Data(contentsOf: film)
        return try RecordedTrack.read(film).flatMap { track in
            // It may still be written.
            guard track.frames.allSatisfy({ Int($0.at) + $0.size <= data.count }) else { throw MediaError("not all there") }
            return track.frames.map { String(decoding: data[Int($0.at)..<(Int($0.at) + $0.size)], as: UTF8.self) + String(format: "@%.1f", track.seconds($0.pts)) }
        }
    }
}

/// Media tools that need no platform: XOR stands in for AES so the test can check which key and IV reach each segment;
/// a "transport stream" is `TS <seconds> <frame> <frame> ...`.
struct FakeMediaTools: StreamMediaTools {
    func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data {
        Data(data.enumerated().map { $0.element ^ key[$0.offset % 16] ^ iv[$0.offset % 16] })
    }
    /// The disk takes nothing more after so many segments: a folder is where the next one goes.
    var room = Int.max
    private let made = Made()
    private final class Made: @unchecked Sendable { let lock = NSLock(); var count = 0 }

    func fragment(_ input: URL, to output: URL) async throws {
        if made.lock.withLock({ made.count += 1; return made.count > room }) {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            throw UserFacingError("cannot write")
        }
        let words = String(decoding: try Data(contentsOf: input), as: UTF8.self).split(separator: " ").map(String.init)
        guard words.count > 2, words[0] == "TS", let at = Double(words[1]) else { throw MediaError("no transport stream") }
        let clip = Clip()
        try (clip.head + clip.segment(Array(words[2...]), at: at)).write(to: output)
    }
}

/// Holds a server's answers back.
private final class Gate: @unchecked Sendable {
    private let lock = NSCondition()
    private var isOpen = false
    func open() { lock.withLock { isOpen = true; lock.broadcast() } }
    func wait() { lock.withLock { while !isOpen, lock.wait(until: Date().addingTimeInterval(10)) {} } }
}

@MainActor
final class StreamEngineTests: XCTestCase {
    var root: URL!
    var layout: StorageLayout!
    var store: TaskStore!
    var coordinator: TaskCoordinator!
    var engine: StreamEngine!
    var server: TestHTTPServer!
    var files: [String: Data] = [:]
    let lock = NSLock()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        engine = StreamEngine(store: store, tools: FakeMediaTools())
        engine.coordinator = coordinator
        coordinator.register(engine)
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("transfers.json")),
                                                    transport: URLSessionTransport.shared, stagingDir: layout.stagingDir)
    }

    override func tearDown() async throws {
        server?.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func serve(_ files: [String: Data], _ first: @escaping @Sendable (TestHTTPServer.Request) -> Void = { _ in }) throws {
        let table = files
        server = try TestHTTPServer { request in
            first(request)
            guard let body = table[request.path] else { return .init(status: 404) }
            if let range = request.headers.first(where: { $0.key.lowercased() == "range" })?.value,
               let spec = range.split(separator: "=").last {
                let ends = spec.split(separator: "-").compactMap { Int($0) }
                if ends.count == 2 {
                    return .init(status: 206, headers: [("Content-Range", "bytes \(ends[0])-\(ends[1])/\(body.count)")],
                                 body: body.subdata(in: ends[0]..<(ends[1] + 1)))
                }
            }
            return .init(body: body)
        }
    }

    private func add(_ path: String, name: String? = nil, chosen: String? = nil) -> UUID {
        let request = TaskRequest(url: URL(string: server.baseURL + path)!)
        let n = name ?? (path as NSString).lastPathComponent
        var task = DownloadTask(title: n, kind: .file, engine: .hls, entries: [TaskEntry(name: n, request: request)],
                                descriptor: TaskDescriptor(engine: EngineRef.hls.id, name: n, requests: [.request(request)]))
        task.place(name: chosen, title: nil)
        coordinator.add(task)
        return task.id
    }

    private func finish(_ id: UUID) async -> DownloadTask? {
        for _ in 0..<500 {
            if let task = store.task(id), task.entries.allSatisfy({ [.completed, .failed].contains($0.state) }) { return task }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return store.task(id)
    }

    private func output(_ task: DownloadTask?) throws -> [String] {
        let entry = try XCTUnwrap(task?.entries.first)
        XCTAssertEqual(entry.state, .completed, entry.error ?? "")
        let path = try XCTUnwrap(entry.savedPath)
        return try Clip.frames(layout.downloadsRoot.appendingPathComponent(path))
    }

    private func wait(_ what: String, _ isTrue: () throws -> Bool) async throws {
        for _ in 0..<500 {
            if try isTrue() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("it never came: \(what)")
    }

    /// `count` segments of two seconds, `s0.ts` and so on, on a clock that begins at 10.
    private func playlist(_ count: Int, _ folder: String) -> [String: Data] {
        var files = ["/\(folder)/p.m3u8": Data(("#EXTM3U\n#EXT-X-TARGETDURATION:2\n" + (0..<count).map { "#EXTINF:2,\ns\($0).ts\n" }.joined() + "#EXT-X-ENDLIST\n").utf8)]
        for i in 0..<count { files["/\(folder)/s\(i).ts"] = Data("TS \(10 + 2 * i) f\(2 * i) f\(2 * i + 1)".utf8) }
        return files
    }

    private var asked: [String] { server.requests.map(\.path).filter { !$0.hasSuffix(".m3u8") }.map { ($0 as NSString).lastPathComponent } }

    /// A stream as another task's subtask: its segments are the app's background downloads as always, and the
    /// joined file goes to that task's folder.
    func testAStreamAsASubtask() async throws {
        let asker = ContractEngine(EngineRef(id: "m/p", displayName: "P", backgroundCapable: false), store: store)
        coordinator.register(asker)
        try serve(["/v/show.m3u8": Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST\n".utf8),
                   "/v/a.ts": Data("TS 0 a a".utf8), "/v/b.ts": Data("TS 2 b b".utf8)])
        let task = DownloadTask(title: "p", kind: .file, engine: asker.ref, entries: [TaskEntry(name: "p", request: TaskRequest(url: URL(string: "https://a.test/")!))])
        coordinator.add(task)
        let request = TaskRequest(url: URL(string: server.baseURL + "/v/show.m3u8")!)
        try coordinator.engine(task.id, create: SubtaskOrder(files: [ResolvedFile(name: "show.mp4", request: request)], engine: "builtin/hls"), handle: nil)
        for _ in 0..<400 where !asker.children.contains(where: { [.finished, .failed].contains($0.kind) }) { try await Task.sleep(nanoseconds: 20_000_000) }
        let done = try XCTUnwrap(asker.children.last)
        XCTAssertEqual(done.kind, .finished, done.subtask.error ?? "")
        XCTAssertEqual(done.subtask.files.map(\.path), ["show.mp4"])
        XCTAssertEqual(try Clip.frames(coordinator.folder(for: task).appendingPathComponent("show.mp4")), ["a@0.0", "a@1.0", "b@2.0", "b@3.0"])
    }

    func testAnEncryptedTransportStreamIsDecryptedAndJoined() async throws {
        let key = Data((0..<16).map { UInt8($0 * 3 + 1) })
        let fake = FakeMediaTools()
        func encrypt(_ text: String, sequence: Int) -> Data {
            let iv = HLSKey(method: "AES-128", url: nil, iv: nil, keyFormat: nil).iv(sequence: sequence)
            return try! fake.decryptAES128CBC(Data(text.utf8), key: key, iv: iv)
        }
        try serve([
            "/live/show.m3u8": Data("""
            #EXTM3U
            #EXT-X-TARGETDURATION:2
            #EXT-X-MEDIA-SEQUENCE:5
            #EXT-X-KEY:METHOD=AES-128,URI="/keys/1"
            #EXTINF:2,
            a.ts
            #EXTINF:2,
            b.ts
            #EXTINF:2,
            c.ts
            #EXT-X-ENDLIST
            """.utf8),
            "/keys/1": key,
            "/live/a.ts": encrypt("TS 0 A A", sequence: 5),
            "/live/b.ts": encrypt("TS 2 B B", sequence: 6),
            "/live/c.ts": encrypt("TS 4 C C", sequence: 7),
        ])
        let id = add("/live/show.m3u8")
        let task = await finish(id)
        XCTAssertEqual(try output(task), ["A@0.0", "A@1.0", "B@2.0", "B@3.0", "C@4.0", "C@5.0"])
        XCTAssertEqual(task?.entries.first?.name, "show.mp4")
        XCTAssertNil(task?.engineState)
        // The key was fetched once.
        XCTAssertEqual(server.requests.filter { $0.path == "/keys/1" }.count, 1)
    }

    func testAMasterPlaylistWithSeparateAudioIsMerged() async throws {
        let video = Clip(), audio = Clip(isVideo: false, scale: 48_000)
        try serve([
            "/m/master.m3u8": Data("""
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",DEFAULT=YES,URI="audio.m3u8"
            #EXT-X-STREAM-INF:BANDWIDTH=100,AUDIO="a"
            low.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=900,AUDIO="a"
            high.m3u8
            """.utf8),
            "/m/high.m3u8": Data("#EXTM3U\n#EXT-X-MAP:URI=\"vinit.mp4\"\n#EXTINF:1,\nv1.m4s\n#EXTINF:1,\nv2.m4s\n#EXT-X-ENDLIST\n".utf8),
            "/m/audio.m3u8": Data("#EXTM3U\n#EXT-X-MAP:URI=\"ainit.mp4\"\n#EXTINF:1,\na1.m4s\n#EXT-X-ENDLIST\n".utf8),
            "/m/vinit.mp4": video.head, "/m/v1.m4s": video.segment(["v1"], at: 5), "/m/v2.m4s": video.segment(["v2"], at: 6),
            "/m/ainit.mp4": audio.head, "/m/a1.m4s": audio.segment(["a1"], at: 5.5),
        ])
        let id = add("/m/master.m3u8", name: "My film.m3u8")
        let task = await finish(id)
        // One clock: the sound begins half a second after the picture, as it does there.
        XCTAssertEqual(try output(task).sorted(), ["a1@0.5", "v1@0.0", "v2@1.0"])
        XCTAssertEqual(task?.entries.first?.name, "My film.mp4")
        XCTAssertFalse(server.requests.contains { $0.path == "/m/low.m3u8" })
    }

    func testADASHManifestWithOneTrackNeedsNoTools() async throws {
        engine.tools = nil
        try serve([
            "/d/x.mpd": Data("""
            <MPD type="static" mediaPresentationDuration="PT3S"><Period><AdaptationSet mimeType="video/mp4">
            <SegmentTemplate timescale="1" duration="1" startNumber="0" initialization="init.mp4" media="s$Number$.m4s"/>
            <Representation id="v" bandwidth="1"/></AdaptationSet></Period></MPD>
            """.utf8),
            "/d/init.mp4": Clip().head, "/d/s0.m4s": Clip().segment(["0"], at: 0), "/d/s1.m4s": Clip().segment(["1"], at: 1), "/d/s2.m4s": Clip().segment(["2"], at: 2),
        ])
        for (chosen, saved) in [(nil, "x.mp4"), ("My film", "My film.mp4"), ("Vol. 2", "Vol. 2.mp4"), ("a.mp4", "a.mp4")] {
            let task = await finish(add("/d/x.mpd", chosen: chosen))
            XCTAssertEqual(try output(task), ["0@0.0", "1@1.0", "2@2.0"])
            XCTAssertEqual(task?.entries.first?.savedPath, saved)
        }
    }

    func testAMissingSegmentFailsAfterItsTriesAndKeepsWhatArrived() async throws {
        let gate = Gate()
        try serve([
            "/f/p.m3u8": Data("#EXTM3U\n#EXTINF:1,\nok.ts\n#EXTINF:1,\ngone.ts\n#EXT-X-ENDLIST\n".utf8),
            "/f/ok.ts": Data("TS 0 ok".utf8),
        ]) { if $0.path.hasSuffix("gone.ts") { gate.wait() } }
        let id = add("/f/p.m3u8"), film = coordinator.folder(for: try XCTUnwrap(store.task(id))).appendingPathComponent("p.mp4")
        try await wait("the film") { FileManager.default.fileExists(atPath: film.path) }
        gate.open()
        let task = await finish(id)
        XCTAssertEqual(task?.entries.first?.state, .failed)
        XCTAssertTrue(task?.entries.first?.error?.contains("gone.ts") == true, task?.entries.first?.error ?? "")
        XCTAssertEqual(server.requests.filter { $0.path == "/f/gone.ts" }.count, engine.attempts)
        // The plan is saved, with the segment that arrived.
        let plan = try StreamEngine.decode(try XCTUnwrap(task?.engineState))
        XCTAssertTrue(plan.finished.contains("stream-parts/media/000000"))
    }

    func testDeletingATaskTakesItsRecordAndParts() async throws {
        let gate = Gate()
        try serve([
            "/g/p.m3u8": Data("#EXTM3U\n#EXTINF:1,\nok.ts\n#EXTINF:1,\ngone.ts\n#EXT-X-ENDLIST\n".utf8),
            "/g/ok.ts": Data("TS 0 ok".utf8),
        ]) { if $0.path.hasSuffix("gone.ts") { gate.wait() } }
        let id = add("/g/p.m3u8")
        let folder = coordinator.folder(for: try XCTUnwrap(store.task(id))).appendingPathComponent(StreamEngine.work)
        let film = folder.deletingLastPathComponent().appendingPathComponent("p.mp4")
        // It fails when the film has begun.
        try await wait("the film") { FileManager.default.fileExists(atPath: film.path) }
        gate.open()
        _ = await finish(id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        coordinator.delete(id, deleteFiles: true)
        XCTAssertNil(store.task(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: film.path))
    }

    // MARK: Played on the way

    func testAFilmCanBeReadWhileItComes() async throws {
        let gate = Gate()
        try serve(playlist(6, "w")) { if $0.path.hasSuffix("s3.ts") { gate.wait() } }
        engine.concurrency = 1
        let id = add("/w/p.m3u8"), entry = try XCTUnwrap(store.task(id)?.entries.first?.id)
        try await wait("the first segments") { (self.engine.readable(id, entry, from: 0)?.bytes ?? 0) > 0 && self.asked.last == "s3.ts" }
        XCTAssertTrue(coordinator.playsUnfinished(entry, in: id))
        XCTAssertEqual(engine.film(id, entry), FilmTimes(span: 0..<12), "all of it is known from the playlist")
        XCTAssertNil(store.task(id)?.entries.first?.knownBytes)
        try await wait("three segments") { self.engine.readable(id, entry, from: 0).flatMap { try? Clip.frames($0.file).count } == 6 }
        gate.open()
        let task = await finish(id)
        XCTAssertEqual(try output(task), (0..<12).map { "f\($0)@\($0).0" })
        XCTAssertNil(engine.readable(id, entry, from: 0))
    }

    func testWhatIsWatchedComesFirst() async throws {
        let gate = Gate()
        try serve(playlist(10, "o")) { if $0.path.hasSuffix("s1.ts") { gate.wait() } }
        engine.concurrency = 1
        let id = add("/o/p.m3u8"), entry = try XCTUnwrap(store.task(id)?.entries.first?.id)
        try await wait("the second segment") { self.asked.last == "s1.ts" }
        engine.priority(id, [WantedFile(entry: entry, path: "p.mp4", rank: 1, times: [13..<16.5, 5..<6])])
        gate.open()
        let task = await finish(id)
        XCTAssertEqual(asked, [0, 1, 6, 7, 8, 2, 3, 4, 5, 9].map { "s\($0).ts" })
        XCTAssertEqual(try output(task), (0..<20).map { "f\($0)@\($0).0" })
    }

    func testPictureAndSoundOfWhatIsWatchedComeTogether() async throws {
        let video = Clip(), audio = Clip(isVideo: false, scale: 48_000), gate = Gate()
        func list(_ name: String) -> Data { Data(("#EXTM3U\n#EXT-X-MAP:URI=\"\(name).mp4\"\n" + (0..<8).map { "#EXTINF:2,\n\(name)\($0).m4s\n" }.joined() + "#EXT-X-ENDLIST\n").utf8) }
        var files = ["/t/m.m3u8": Data("#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",URI=\"a.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1,AUDIO=\"a\"\nv.m3u8\n".utf8),
                     "/t/v.m3u8": list("v"), "/t/a.m3u8": list("a"), "/t/v.mp4": video.head, "/t/a.mp4": audio.head]
        for i in 0..<8 {
            files["/t/v\(i).m4s"] = video.segment(["v\(2 * i)", "v\(2 * i + 1)"], at: Double(2 * i))
            files["/t/a\(i).m4s"] = audio.segment(["a\(2 * i)", "a\(2 * i + 1)"], at: Double(2 * i))
        }
        try serve(files) { if $0.path.hasSuffix("v1.m4s") { gate.wait() } }
        engine.concurrency = 1
        let id = add("/t/m.m3u8", name: "m.m3u8"), entry = try XCTUnwrap(store.task(id)?.entries.first?.id)
        try await wait("the second segment") { self.asked.last == "v1.m4s" }
        engine.priority(id, [WantedFile(entry: entry, path: "m.mp4", rank: 1, times: [9..<13])])
        gate.open()
        let task = await finish(id)
        XCTAssertEqual(asked.prefix(11).suffix(7), ["v1.m4s", "v4.m4s", "a4.m4s", "v5.m4s", "a5.m4s", "v6.m4s", "a6.m4s"])
        XCTAssertEqual(Set(try output(task)), Set((0..<16).flatMap { ["v\($0)@\($0).0", "a\($0)@\($0).0"] }))
    }

    func testOtherFilmsYieldToTheOneThatIsWatched() async throws {
        let gate = Gate()
        try serve(playlist(14, "x").merging(playlist(14, "y")) { $1 }) { request in
            guard !request.path.hasSuffix(".m3u8") else { return }
            gate.wait()
            Thread.sleep(forTimeInterval: 0.05)
        }
        engine.concurrency = 3
        let one = add("/x/p.m3u8", name: "x.m3u8"), other = add("/y/p.m3u8", name: "y.m3u8")
        try await wait("both") { self.asked.count == 6 }
        let entry = try XCTUnwrap(store.task(one)?.entries.first?.id)
        engine.priority(one, [WantedFile(entry: entry, path: "x.mp4", rank: 1, times: [8..<12])])
        gate.open()
        for (id, name) in [(one, "x"), (other, "y")] {
            let task = await finish(id)
            XCTAssertEqual(try output(task).count, 28, name)
        }
        let order = server.requests.map(\.path).filter { $0.hasSuffix(".ts") }.dropFirst(6)
        let last = try XCTUnwrap(order.lastIndex { $0.hasPrefix("/x/") })
        XCTAssertLessThan(order[..<last].filter { $0.hasPrefix("/y/") }.count, 7, "\(order)")
    }

    /// A film that is gone on with keeps its head: the player would take another one for another quality.
    /// Sound that begins before the picture, whose first segment comes after the second. The two meet with a tick too many.
    func testNoSoundIsLostWhereTwoSegmentsMeet() async throws {
        let clip = Clip(isVideo: false, scale: 48_000), url = root.appendingPathComponent("film.mp4"), frame: Int64 = 1024
        func segment(_ first: Int64, _ count: Int64) throws -> URL {
            let file = root.appendingPathComponent("segment\(first)"), late: Int64 = first == 0 ? 1 : 0
            try (clip.head + clip.segment((first..<first + count).map { "\($0) " }, at: (Double(first * frame + late) + 0.5) / 48_000, length: frame)).write(to: file)
            return file
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for order: [Int64] in [[0, 6, 12], [6, 0, 12], [12, 6, 0]] {
            try? FileManager.default.removeItem(at: url)
            let film = RecordedFile(url)
            film.open(buffer: 0, type: "audio/mp4", takes: false)
            try await film.goOn()
            // Three frames and a half are before the picture.
            for first in order { try await film.add([segment(first, 6)], buffer: 0, offset: -3584.0 / 48_000) }
            _ = try await film.finish()
            let data = try Data(contentsOf: url), track = try XCTUnwrap(RecordedTrack.read(url).first)
            XCTAssertEqual(track.frames.map { String(decoding: data[Int($0.at)..<(Int($0.at) + $0.size)], as: UTF8.self) }.joined(), (0..<18).map { "\($0) " }.joined(), "\(order)")
            // Each when it is heard, and as long as it is.
            XCTAssertEqual(track.frames.map(\.dts), track.frames.map(\.pts), "\(order)")
            XCTAssertEqual(track.frames.first?.pts, -3583, "\(order)")
            XCTAssertTrue(track.frames.allSatisfy { abs($0.duration - frame) <= 1 }, "\(order): \(track.frames.map(\.duration))")
        }
    }

    /// The end of a film may be a single frame, shorter than what counts as loaded twice.
    func testALastSegmentOfOneShortFrameStays() async throws {
        let clip = Clip(isVideo: false, scale: 96_000), url = root.appendingPathComponent("film.mp4")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let film = RecordedFile(url)
        film.open(buffer: 0, type: "audio/mp4", takes: false)
        try await film.goOn()
        for (i, names) in [["a", "b", "c"], ["d"], ["d"]].enumerated() {
            let file = root.appendingPathComponent("segment")
            try (clip.head + clip.segment(names, at: i == 0 ? 0 : (3 * 1024 + 0.5) / 96_000, length: 1024)).write(to: file)
            try await film.add([file], buffer: 0, offset: 0)
        }
        await film.close()
        let data = try Data(contentsOf: url)
        XCTAssertEqual(try RecordedTrack.read(url).first?.frames.map { String(decoding: data[Int($0.at)..<(Int($0.at) + $0.size)], as: UTF8.self) }, ["a", "b", "c", "d"])
        XCTAssertEqual(data.ranges(of: Data("mdat".utf8)).count, 2, "each piece once")
    }

    func testAFilmThatIsGoneOnWithKeepsItsHead() async throws {
        let tracks = [Clip(scale: 15_360), Clip(isVideo: false, scale: 48_000)], url = root.appendingPathComponent("film.mp4")
        func put(_ seconds: Range<Int>) async throws {
            let film = RecordedFile(url)
            film.open(buffer: 0, type: "video/mp4", takes: true)
            film.open(buffer: 1, type: "audio/mp4", takes: false)
            try await film.goOn()
            for second in seconds {
                for (buffer, clip) in tracks.enumerated() {
                    let segment = root.appendingPathComponent("segment")
                    try (clip.head + clip.segment(["\(buffer)\(second)"], at: Double(second))).write(to: segment)
                    try await film.add([segment], buffer: buffer, offset: 0)
                }
            }
            await film.close()
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await put(0..<2)
        let before = try Data(contentsOf: url).count
        // Cut off in the middle of a piece; and the last one is given once more.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0, 0, 1, 0]) + Data("moof".utf8) + Data(count: 20))
        try handle.close()
        try await put(1..<4)
        XCTAssertEqual(try Clip.frames(url), ["00@0.0", "01@1.0", "02@2.0", "03@3.0", "10@0.0", "11@1.0", "12@2.0", "13@3.0"])
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.ranges(of: Data("mvex".utf8)).count, 1)
        XCTAssertEqual(data[before + 4..<before + 8], Data("moof".utf8))
    }

    func testAPausedFilmGoesOnWhereItWas() async throws {
        let gate = Gate()
        try serve(playlist(6, "r")) { if $0.path.hasSuffix("s4.ts") { gate.wait() } }
        engine.concurrency = 1
        let id = add("/r/p.m3u8"), entry = try XCTUnwrap(store.task(id)?.entries.first?.id)
        try await wait("four segments") { self.asked.last == "s4.ts" && self.engine.readable(id, entry, from: 0).flatMap { try? Clip.frames($0.file).count } == 8 }
        // They are in the film a moment before the engine knows it, and takes the last one away.
        let last = layout.stagingDir.appendingPathComponent("tasks/\(id.uuidString)/stream-parts/media/000003")
        try await wait("the fourth is taken away") { !FileManager.default.fileExists(atPath: last.path) }
        coordinator.pause(id)
        XCTAssertEqual(store.task(id)?.state, .paused)
        XCTAssertNotNil(engine.readable(id, entry, from: 0), "what is there can be watched")
        gate.open()

        // As after the app was ended: a new engine, which only knows what was saved, and that late.
        store.update(id) { task in
            var plan = try! StreamEngine.decode(task.engineState!)
            plan.written.remove("stream-parts/media/000003")
            task.engineState = StreamEngine.encode(plan)
        }
        engine = StreamEngine(store: store, tools: FakeMediaTools())
        engine.coordinator = coordinator
        coordinator.register(engine)
        coordinator.resume(id)
        let task = await finish(id)
        XCTAssertEqual(try output(task), (0..<12).map { "f\($0)@\($0).0" })
        XCTAssertEqual(asked.filter { $0 == "s0.ts" }.count, 1)
        XCTAssertEqual(asked.filter { $0 == "s3.ts" }.count, 2)
    }

    /// Picture and sound have times that only their heads bring together.
    func testWhatTheHeadsSayAboutTheTimesCounts() async throws {
        let gate = Gate(), video = Clip(edit: 2), audio = Clip(isVideo: false, scale: 48_000, edit: 1, empty: 0.5)
        try serve([
            "/e/m.m3u8": Data("#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",URI=\"a.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1,AUDIO=\"a\"\nv.m3u8\n".utf8),
            "/e/v.m3u8": Data("#EXTM3U\n#EXT-X-MAP:URI=\"v.mp4\"\n#EXTINF:1,\nv1.m4s\n#EXTINF:1,\nv2.m4s\n#EXT-X-ENDLIST\n".utf8),
            "/e/a.m3u8": Data("#EXTM3U\n#EXT-X-MAP:URI=\"a.mp4\"\n#EXTINF:1,\na1.m4s\n#EXT-X-ENDLIST\n".utf8),
            "/e/v.mp4": video.head, "/e/v1.m4s": video.segment(["v1"], at: 2), "/e/v2.m4s": video.segment(["v2"], at: 3),
            "/e/a.mp4": audio.head, "/e/a1.m4s": audio.segment(["a1"], at: 1),
        ]) { if $0.path.hasSuffix("/v.mp4") { gate.wait() } }
        // Also when the sound is there first: the film begins where the picture does.
        let id = add("/e/m.m3u8")
        try await wait("all but the picture's head") { self.asked.count == 5 }
        try await Task.sleep(nanoseconds: 300_000_000)
        gate.open()
        let task = await finish(id)
        XCTAssertEqual(try output(task).sorted(), ["a1@0.5", "v1@0.0", "v2@1.0"])
    }

    /// Advertising in between has a clock of its own, and the film goes on with its own after it.
    func testDiscontinuitiesHaveTheirOwnClocks() async throws {
        try serve([
            "/c/p.m3u8": Data("#EXTM3U\n#EXTINF:2,\na.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:1,\nad.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:2,\nb.ts\n#EXTINF:1,\nc.ts\n#EXT-X-ENDLIST\n".utf8),
            "/c/a.ts": Data("TS 100 a1 a2".utf8), "/c/ad.ts": Data("TS 0 ad".utf8), "/c/b.ts": Data("TS 102 b1 b2".utf8), "/c/c.ts": Data("TS 104 c1".utf8),
        ])
        let task = await finish(add("/c/p.m3u8"))
        XCTAssertEqual(try output(task), ["a1@0.0", "a2@1.0", "ad@2.0", "b1@3.0", "b2@4.0", "c1@5.0"])
    }

    /// One bad segment does not cost the film; it is tried again first.
    func testTheFilmGoesWithoutASegmentThatIsNoMedia() async throws {
        var files = playlist(4, "n")
        files["/n/s2.ts"] = Data("<html>Sorry</html>".utf8)
        try serve(files)
        let id = add("/n/p.m3u8"), task = await finish(id)
        XCTAssertEqual(try output(task), ["f0@0.0", "f1@1.0", "f2@2.0", "f3@3.0", "f6@6.0", "f7@7.0"])
        XCTAssertEqual(asked.filter { $0 == "s2.ts" }.count, engine.attempts)

        files["/n/s0.ts"] = files["/n/s2.ts"]
        for i in 0..<4 { files["/n/s\(i).ts"] = files["/n/s2.ts"] }
        server.stop()
        try serve(files)
        let none = await finish(add("/n/p.m3u8"))
        XCTAssertEqual(none?.entries.first?.state, .failed)
        XCTAssertTrue(none?.entries.first?.error?.contains("no transport stream") == true, none?.entries.first?.error ?? "")
    }

    /// But a full disk does: what is missing then is not the segment's fault.
    func testAFilmIsNotDoneWhenTheDiskIsFull() async throws {
        try serve(playlist(4, "n"))
        engine = StreamEngine(store: store, tools: FakeMediaTools(room: 2))
        engine.coordinator = coordinator
        coordinator.register(engine)
        let id = add("/n/p.m3u8"), task = await finish(id)
        XCTAssertEqual(task?.entries.first?.state, .failed)
        XCTAssertNil(task?.entries.first?.savedPath)
        XCTAssertLessThanOrEqual(asked.filter { $0 == "s2.ts" }.count, 1, "to fetch it again is no help")
    }

    /// DASH with one file per track: the index in it says where the pieces are.
    func testASingleFileComesInPieces() async throws {
        let clip = Clip(), pieces = [clip.segment(["p0", "p1"], at: 0), clip.segment(["p2"], at: 2), clip.segment(["p3", "p4"], at: 3)]
        let index = Box("sidx") { out in
            out.u32(0); out.u32(1); out.u32(1000); out.u32(0); out.u32(0); out.u16(0); out.u16(3)
            for (piece, seconds) in zip(pieces, [2, 1, 2]) { out.u32(UInt32(piece.count)); out.u32(UInt32(seconds * 1000)); out.u32(0x9000_0000) }
        }.data
        let start = clip.head + index
        XCTAssertEqual(SegmentIndex(start)?.pieces.map(\.at), [0, 2, 3])
        XCTAssertNil(SegmentIndex(clip.head))
        try serve(["/s/x.mpd": Data("""
            <MPD type="static" mediaPresentationDuration="PT5S"><Period><AdaptationSet mimeType="video/mp4"><Representation id="v" bandwidth="1">
            <BaseURL>film.mp4</BaseURL><SegmentBase indexRange="\(clip.head.count)-\(start.count - 1)"/></Representation></AdaptationSet></Period></MPD>
            """.utf8), "/s/film.mp4": pieces.reduce(start, +)])
        let task = await finish(add("/s/x.mpd"))
        XCTAssertEqual(try output(task), (0..<5).map { "p\($0)@\($0).0" })
        XCTAssertEqual(server.requests.filter { $0.path == "/s/film.mp4" }.compactMap { $0.headers["range"] }.count, 4)
    }

    func testLiveStreamsAreRefused() async throws {
        try serve(["/l/live.m3u8": Data("#EXTM3U\n#EXTINF:1,\na.ts\n".utf8)])
        let task = await finish(add("/l/live.m3u8"))
        XCTAssertEqual(task?.entries.first?.state, .failed)
        XCTAssertEqual(task?.entries.first?.error, StreamError.live.errorDescription)
    }

    func testTheEngineIsChosenForPlaylistsAndManifests() throws {
        let selector = EngineSelector(declarations: EngineDeclaration.builtins)
        for link in ["https://a.test/x/index.m3u8?token=1", "https://a.test/manifest.mpd"] {
            XCTAssertEqual(try selector.select(.auto, for: [TaskRequest(url: URL(string: link)!)]), .chosen(.hls), link)
        }
        XCTAssertEqual(try selector.select(.auto, for: [TaskRequest(url: URL(string: "https://a.test/a.mp4")!)]), .chosen(.http))
        // A playlist under another name: only what found it can tell, so it names the engine.
        let disguised = TaskRequest(url: URL(string: "https://a.test/cover.jpg")!)
        XCTAssertEqual(try selector.select(.auto, for: [disguised]), .chosen(.http))
        XCTAssertGreaterThan(EngineDeclaration.hls.match(disguised, named: true), 0)
    }
}
