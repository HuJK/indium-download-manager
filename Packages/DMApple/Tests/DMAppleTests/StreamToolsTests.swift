import AVFoundation
import XCTest
@testable import DMApple
@testable import DMCore
import DMMedia
import DMTestSupport

/// `builtin/hls` with the real platform tools, on streams ffmpeg made (Fixtures/hls):
/// `aes` is H.264 with B-frames + AAC stereo, AES-128 encrypted; `hevc` is HEVC + AAC mono.
final class StreamToolsTests: XCTestCase {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/hls", isDirectory: true)
    var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("streamtools-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if ProcessInfo.processInfo.environment["KEEP_STREAM_TEST"] == nil { try? FileManager.default.removeItem(at: root) } else { print("kept \(root.path)") }
    }

    private func joined(_ folder: String, count: Int, key: Data?) throws -> URL {
        let tools = AppleStreamTools(media: FFmpeg())
        var all = Data()
        for i in 0..<count {
            let data = try Data(contentsOf: Self.fixtures.appendingPathComponent("\(folder)/seg\(i).ts"))
            all += try key.map { try tools.decryptAES128CBC(data, key: $0, iv: Data(count: 16)) } ?? data
        }
        let ts = root.appendingPathComponent("\(folder).ts")
        try all.write(to: ts)
        return ts
    }

    private func assertPlayable(_ url: URL, video: CMVideoCodecType, seconds: Double,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1, file: file, line: line)
        XCTAssertEqual(audioTracks.count, 1, file: file, line: line)
        let formats = try await videoTracks[0].load(.formatDescriptions)
        XCTAssertEqual(formats.first.map(CMFormatDescriptionGetMediaSubType), video, file: file, line: line)
        let size = try await videoTracks[0].load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 160, height: 120), file: file, line: line)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, seconds, accuracy: 0.25, file: file, line: line)
        // Every frame decodes.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: videoTracks[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading(), file: file, line: line)
        var frames = 0
        while let sample = output.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(sample) != nil { frames += 1 } }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "", file: file, line: line)
        XCTAssertEqual(Double(frames), seconds * 25, accuracy: 2, file: file, line: line)
    }

    func testAnEncryptedH264StreamBecomesAnMP4() async throws {
        let key = try Data(contentsOf: Self.fixtures.appendingPathComponent("aes/key.bin"))
        let ts = try joined("aes", count: 3, key: key)
        let mp4 = root.appendingPathComponent("aes.mp4")
        try await AppleStreamTools(media: FFmpeg()).remuxTransportStream(ts, to: mp4)
        try await assertPlayable(mp4, video: kCMVideoCodecType_H264, seconds: 3)
    }

    func testAnHEVCStreamBecomesAnMP4() async throws {
        let ts = try joined("hevc", count: 2, key: nil)
        let mp4 = root.appendingPathComponent("hevc.mp4")
        try await AppleStreamTools(media: FFmpeg()).remuxTransportStream(ts, to: mp4)
        try await assertPlayable(mp4, video: kCMVideoCodecType_HEVC, seconds: 2)
    }

    func testAWrongKeyIsAnError() throws {
        let data = try Data(contentsOf: Self.fixtures.appendingPathComponent("aes/seg0.ts"))
        // A wrong key fails the padding check or gives bytes that are not a transport stream.
        if let wrong = try? AppleStreamTools(media: FFmpeg()).decryptAES128CBC(data, key: Data(repeating: 7, count: 16), iv: Data(count: 16)) {
            XCTAssertNotEqual(wrong.first, 0x47)
        }
        XCTAssertThrowsError(try AppleStreamTools(media: FFmpeg()).decryptAES128CBC(data, key: Data(count: 5), iv: Data(count: 16)))
    }

    func testOtherFilesAreNotTransportStreams() async throws {
        let junk = root.appendingPathComponent("junk.ts")
        try Data(repeating: 1, count: 4000).write(to: junk)
        do {
            try await AppleStreamTools(media: FFmpeg()).remuxTransportStream(junk, to: root.appendingPathComponent("j.mp4"))
            XCTFail("should throw")
        } catch {}
    }

    /// The whole engine against a local server serving the ffmpeg playlist.
    @MainActor
    func testTheEngineSavesTheEncryptedPlaylistAsAnMP4() async throws {
        let folder = Self.fixtures.appendingPathComponent("aes")
        let server = try TestHTTPServer { request in
            let name = String(request.path.dropFirst())
            guard !name.contains("/"), let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return .init(status: 404) }
            return .init(body: data)
        }
        defer { server.stop() }
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        let engine = StreamEngine(store: store, tools: AppleStreamTools(media: FFmpeg()))
        engine.coordinator = coordinator
        coordinator.register(engine)
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: layout.supportRoot.appendingPathComponent("t.json")),
                                                    transport: URLSessionTransport.shared, stagingDir: layout.stagingDir)
        let request = TaskRequest(url: URL(string: server.baseURL + "/index.m3u8")!)
        let task = DownloadTask(title: "clip", kind: .file, engine: .hls, entries: [TaskEntry(name: "clip.m3u8", request: request)],
                                descriptor: TaskDescriptor(engine: EngineRef.hls.id, name: "clip.m3u8", requests: [.request(request)]))
        coordinator.add(task)
        for _ in 0..<500 {
            if let t = store.task(task.id), t.entries.allSatisfy({ [.completed, .failed].contains($0.state) }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let entry = try XCTUnwrap(store.task(task.id)?.entries.first)
        XCTAssertEqual(entry.state, .completed, entry.error ?? "")
        XCTAssertEqual(entry.savedPath, "clip.mp4")
        let saved = layout.downloadsRoot.appendingPathComponent("clip.mp4")
        try await assertPlayable(saved, video: kCMVideoCodecType_H264, seconds: 3)
        // No working files left behind.
        let working = try FileManager.default.subpathsOfDirectory(atPath: layout.downloadsRoot.path)
        XCTAssertFalse(working.contains { $0.contains("stream-parts") }, "\(working)")
    }
}
