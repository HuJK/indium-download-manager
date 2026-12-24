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

/// Media tools that need no platform: XOR stands in for AES so the test can check which key and
/// IV reach each segment; "remuxing" and "merging" write markers around the input.
struct FakeMediaTools: StreamMediaTools {
    func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data {
        Data(data.enumerated().map { $0.element ^ key[$0.offset % 16] ^ iv[$0.offset % 16] })
    }
    func remuxTransportStream(_ input: URL, to output: URL) async throws {
        try (Data("MP4[".utf8) + Data(contentsOf: input) + Data("]".utf8)).write(to: output)
    }
    func merge(video: URL, audio: URL, to output: URL) async throws {
        try (Data("V[".utf8) + Data(contentsOf: video) + Data("]A[".utf8) + Data(contentsOf: audio) + Data("]".utf8)).write(to: output)
    }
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

    private func serve(_ files: [String: Data]) throws {
        let table = files
        server = try TestHTTPServer { request in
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

    private func output(_ task: DownloadTask?) throws -> Data {
        let entry = try XCTUnwrap(task?.entries.first)
        XCTAssertEqual(entry.state, .completed, entry.error ?? "")
        let path = try XCTUnwrap(entry.savedPath)
        return try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(path))
    }

    /// A stream as another task's subtask: its segments are the app's background downloads as always, and the
    /// joined file goes to that task's folder.
    func testAStreamAsASubtask() async throws {
        let asker = ContractEngine(EngineRef(id: "m/p", displayName: "P", backgroundCapable: false), store: store)
        coordinator.register(asker)
        try serve(["/v/show.m3u8": Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST\n".utf8),
                   "/v/a.ts": Data("<a>".utf8), "/v/b.ts": Data("<b>".utf8)])
        let task = DownloadTask(title: "p", kind: .file, engine: asker.ref, entries: [TaskEntry(name: "p", request: TaskRequest(url: URL(string: "https://a.test/")!))])
        coordinator.add(task)
        let request = TaskRequest(url: URL(string: server.baseURL + "/v/show.m3u8")!)
        try coordinator.engine(task.id, create: SubtaskOrder(files: [ResolvedFile(name: "show.mp4", request: request)], engine: "builtin/hls"), handle: nil)
        for _ in 0..<400 where !asker.children.contains(where: { [.finished, .failed].contains($0.kind) }) { try await Task.sleep(nanoseconds: 20_000_000) }
        let done = try XCTUnwrap(asker.children.last)
        XCTAssertEqual(done.kind, .finished, done.subtask.error ?? "")
        XCTAssertEqual(done.subtask.files.map(\.path), ["show.mp4"])
        let made = try Data(contentsOf: coordinator.folder(for: task).appendingPathComponent("show.mp4"))
        XCTAssertTrue(String(decoding: made, as: UTF8.self).contains("<a><b>"))
    }

    func testAnEncryptedTransportStreamIsDecryptedJoinedAndRemuxed() async throws {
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
            "/live/a.ts": encrypt("<seg A>", sequence: 5),
            "/live/b.ts": encrypt("<seg B>", sequence: 6),
            "/live/c.ts": encrypt("<seg C>", sequence: 7),
        ])
        let id = add("/live/show.m3u8")
        let task = await finish(id)
        XCTAssertEqual(String(decoding: try output(task), as: UTF8.self), "MP4[<seg A><seg B><seg C>]")
        XCTAssertEqual(task?.entries.first?.name, "show.mp4")
        XCTAssertNil(task?.engineState)
        // The key was fetched once.
        XCTAssertEqual(server.requests.filter { $0.path == "/keys/1" }.count, 1)
    }

    func testAMasterPlaylistWithSeparateAudioIsMerged() async throws {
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
            "/m/vinit.mp4": Data("VI".utf8), "/m/v1.m4s": Data("v1".utf8), "/m/v2.m4s": Data("v2".utf8),
            "/m/ainit.mp4": Data("AI".utf8), "/m/a1.m4s": Data("a1".utf8),
        ])
        let id = add("/m/master.m3u8", name: "My film.m3u8")
        let task = await finish(id)
        XCTAssertEqual(String(decoding: try output(task), as: UTF8.self), "V[VIv1v2]A[AIa1]")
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
            "/d/init.mp4": Data("I".utf8), "/d/s0.m4s": Data("0".utf8), "/d/s1.m4s": Data("1".utf8), "/d/s2.m4s": Data("2".utf8),
        ])
        for (chosen, saved) in [(nil, "x.mp4"), ("My film", "My film.mp4"), ("Vol. 2", "Vol. 2.mp4"), ("a.mp4", "a.mp4")] {
            let task = await finish(add("/d/x.mpd", chosen: chosen))
            XCTAssertEqual(String(decoding: try output(task), as: UTF8.self), "I012")
            XCTAssertEqual(task?.entries.first?.savedPath, saved)
        }
    }

    func testAMissingSegmentFailsAfterItsTriesAndKeepsWhatArrived() async throws {
        try serve([
            "/f/p.m3u8": Data("#EXTM3U\n#EXTINF:1,\nok.ts\n#EXTINF:1,\ngone.ts\n#EXT-X-ENDLIST\n".utf8),
            "/f/ok.ts": Data("ok".utf8),
        ])
        let task = await finish(add("/f/p.m3u8"))
        XCTAssertEqual(task?.entries.first?.state, .failed)
        XCTAssertTrue(task?.entries.first?.error?.contains("gone.ts") == true, task?.entries.first?.error ?? "")
        XCTAssertEqual(server.requests.filter { $0.path == "/f/gone.ts" }.count, engine.attempts)
        // The plan is saved, with the segment that arrived.
        let plan = try StreamEngine.decode(try XCTUnwrap(task?.engineState))
        XCTAssertTrue(plan.finished.contains("stream-parts/media/000000"))
    }

    func testDeletingATaskTakesItsRecordAndParts() async throws {
        try serve([
            "/g/p.m3u8": Data("#EXTM3U\n#EXTINF:1,\nok.ts\n#EXTINF:1,\ngone.ts\n#EXT-X-ENDLIST\n".utf8),
            "/g/ok.ts": Data("ok".utf8),
        ])
        let id = add("/g/p.m3u8")
        let task = await finish(id)
        let folder = coordinator.folder(for: try XCTUnwrap(task)).appendingPathComponent(StreamEngine.work)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        coordinator.delete(id, deleteFiles: true)
        XCTAssertNil(store.task(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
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
