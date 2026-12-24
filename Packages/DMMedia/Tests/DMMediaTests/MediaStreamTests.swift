import AVFoundation
import DMCore
@testable import DMMedia
import Foundation
import XCTest

final class MediaStreamTests: XCTestCase {
    private var root: URL!
    private let core = FFmpeg()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func film(_ name: String, _ more: [String]) async throws -> URL {
        let lines = (0..<12).map { "\($0 + 1)\n00:00:\(String(format: "%02d", $0 * 5 + 1)),000 --> 00:00:\(String(format: "%02d", $0 * 5 + 3)),000\nline \($0)\n" }
        try lines.joined(separator: "\n").write(to: root.appendingPathComponent("t.srt"), atomically: true, encoding: .utf8)
        try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=60", "-f", "lavfi", "-i", "sine=duration=60", "-f", "lavfi", "-i", "sine=frequency=880:duration=60",
                                     "-i", "t.srt"] + more + [name], in: root))
        return root.appendingPathComponent(name)
    }

    private func transport(_ file: URL) throws -> FileTransport {
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber).int64Value
        return FileTransport(size: { size }, open: { from, _ in
            let handle = try FileHandle(forReadingFrom: file)
            try handle.seek(toOffset: UInt64(from))
            return { try handle.read(upToCount: 64 << 10) }
        })
    }

    private func get(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, url.lastPathComponent)
        return data
    }

    /// When the first and the last picture (or sound) of a piece are shown.
    private func times(_ base: URL, _ kind: String, _ number: Int) async throws -> (Double, Double) {
        let name = "\(kind)-\(number).mp4"
        let head = try await get(base.appendingPathComponent("\(kind)/head")), piece = try await get(base.appendingPathComponent("\(kind)/\(number).m4s"))
        try (head + piece).write(to: root.appendingPathComponent(name))
        let text = String(decoding: try await core.run(MediaJob(["-v", "error", "-show_entries", "packet=pts_time", "-of", "csv=p=0", name], tool: .ffprobe, in: root)), as: UTF8.self)
        let all = text.split(whereSeparator: { $0.isNewline || $0 == "," }).compactMap { Double($0) }
        return (try XCTUnwrap(all.min()), try XCTUnwrap(all.max()))
    }

    private static let matroska = ["-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-c:v", "h264_videotoolbox", "-g", "50", "-c:a:0", "aac", "-c:a:1", "libopus", "-c:s", "srt",
                                   "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=jpn", "-metadata:s:s:0", "language=eng"]

    private func matroska() async throws -> URL { try await film("film.mkv", Self.matroska) }

    func testTheIndexSaysWhereAFilmCanBeCut() async throws {
        let file = try await matroska(), data = try Data(contentsOf: file)
        let index = try await MatroskaIndex(size: Int64(data.count)) { data.subdata(in: Int($0)..<min(data.count, Int($0) + $1)) }
        let cuts = try XCTUnwrap(index).cuts
        XCTAssertEqual(cuts.first, 0)
        XCTAssertGreaterThan(cuts.count, 20)
        let nothing = try await MatroskaIndex(size: 100) { _, _ in Data(repeating: 1, count: 12) }
        XCTAssertNil(nothing)
    }

    func testPiecesFitTogetherWhereverThePlayerBegins() async throws {
        let stream = MediaStream(try transport(try await matroska()), core: core, folder: root.appendingPathComponent("pieces"), kept: 1)
        let address = try await stream.open(), base = address.deletingLastPathComponent()
        let film = String(decoding: try await get(address), as: UTF8.self)
        XCTAssertTrue(film.contains("LANGUAGE=\"jpn\"") && film.contains("TYPE=SUBTITLES"), film)
        let list = String(decoding: try await get(base.appendingPathComponent("v/list.m3u8")), as: UTF8.self)
        let lengths = list.components(separatedBy: "#EXTINF:").dropFirst().compactMap { Double($0.prefix { $0 != "," }) }
        XCTAssertEqual(lengths.reduce(0, +), 60, accuracy: 0.2)
        func start(_ number: Int) -> Double { lengths[..<number].reduce(0, +) }
        // From the start, then far on, then back again; the second sound as well, which is encoded.
        for number in [0, 1, 11, 12, 2, 6, 3, 4] {
            let picture = try await times(base, "v", number), sound = try await times(base, "a0", number)
            XCTAssertEqual(picture.0, start(number), accuracy: 0.05, "piece \(number)")
            XCTAssertEqual(picture.1, start(number) + lengths[number], accuracy: 0.1, "piece \(number)")
            XCTAssertEqual(sound.0, start(number), accuracy: 0.15, "sound \(number)")
        }
        let other = try await times(base, "a1", 5)
        XCTAssertEqual(other.0, start(5), accuracy: 0.15)
        let words = String(decoding: try await get(base.appendingPathComponent("s0/6.vtt")), as: UTF8.self)
        XCTAssertTrue(words.hasPrefix("WEBVTT") && words.contains("line"), words)
        await stream.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pieces").path))
    }

    /// The system's own player plays it, from a place in the middle too.
    @MainActor
    private func plays(_ file: URL, sounds: Int, texts: Int) async throws {
        let stream = MediaStream(try transport(file), core: core, folder: root.appendingPathComponent("play-\(file.pathExtension)"))
        let item = AVPlayerItem(url: try await stream.open()), player = AVPlayer(playerItem: item)
        player.isMuted = true
        func wait(_ what: String, _ done: () -> Bool) async throws {
            let end = Date().addingTimeInterval(20)
            while !done() {
                if Date() > end || item.status == .failed { throw MediaError("\(file.lastPathComponent): \(what): \(item.error.map { "\($0)" } ?? "too slow, \(player.currentTime().seconds) s") \(item.errorLog()?.events.map { "\($0.errorStatusCode) \($0.errorComment ?? "")" } ?? [])") }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        player.play()
        try await wait("begins") { player.currentTime().seconds > 0.5 }
        player.seek(to: CMTime(seconds: 40, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        try await wait("goes on from 40 s") { player.currentTime().seconds > 41 }
        XCTAssertEqual(item.duration.seconds, 60, accuracy: 0.5)
        let sound = try await item.asset.loadMediaSelectionGroup(for: .audible)?.options ?? [], text = try await item.asset.loadMediaSelectionGroup(for: .legible)?.options ?? []
        XCTAssertEqual(sound.count, sounds, file.lastPathComponent)
        // The system offers its own translations besides.
        XCTAssertEqual(min(1, text.count), texts, file.lastPathComponent)
        player.replaceCurrentItem(with: nil)
        await stream.stop()
    }

    func testTheSystemsPlayerPlaysAMatroskaFilm() async throws { try await plays(try await matroska(), sounds: 2, texts: 1) }

    private final class Words: NSObject, AVPlayerItemLegibleOutputPushDelegate {
        var seen: [(Double, String)] = []
        func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime time: CMTime) {
            seen += strings.map { (time.seconds, $0.string) }
        }
    }

    /// The words of a film, turned on while it plays, come when they should.
    @MainActor
    func testSubtitlesAreShown() async throws {
        let stream = MediaStream(try transport(try await matroska()), core: core, folder: root.appendingPathComponent("words"), kept: 1)
        let item = AVPlayerItem(url: try await stream.open()), player = AVPlayer(playerItem: item), words = Words()
        player.isMuted = true
        player.appliesMediaSelectionCriteriaAutomatically = false
        let output = AVPlayerItemLegibleOutput()
        output.setDelegate(words, queue: .main)
        item.add(output)
        player.play()
        let group = try await item.asset.loadMediaSelectionGroup(for: .legible)
        while player.currentTime().seconds < 2 { try await Task.sleep(nanoseconds: 50_000_000) }
        item.select(try XCTUnwrap(group?.options.first), in: try XCTUnwrap(group))
        while player.currentTime().seconds < 13 { try await Task.sleep(nanoseconds: 50_000_000) }
        let shown = words.seen.filter { !$0.1.isEmpty }
        XCTAssertTrue(shown.contains { $0.1.contains("line 2") && abs($0.0 - 11) < 0.3 }, "\(words.seen)")
        player.replaceCurrentItem(with: nil)
        await stream.stop()
    }

    func testAFilmInCodecsTheSystemDoesNotKnowIsEncoded() async throws {
        let film = try await film("film.webm", ["-map", "0:v", "-map", "1:a", "-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-c:a", "libopus"])
        try await plays(film, sounds: 1, texts: 0)
    }

    func testAnOldFilmAndSoundAlonePlay() async throws {
        try await plays(try await film("film.avi", ["-map", "0:v", "-map", "1:a", "-c:v", "mpeg4", "-c:a", "libmp3lame"]), sounds: 1, texts: 0)
        try await plays(try await film("sound.ogg", ["-map", "1:a", "-c:a", "libopus"]), sounds: 0, texts: 0)
    }
}
