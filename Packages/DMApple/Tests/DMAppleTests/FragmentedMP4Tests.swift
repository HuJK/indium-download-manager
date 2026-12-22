import AVFoundation
import DMCore
@testable import DMApple
import DMRuntime
import XCTest

/// Fragmented inputs whose moov still states the total length (YouTube's SABR streams do) must not
/// come out of the merge twice as long.
final class FragmentedMP4Tests: XCTestCase {
    private static let media = TestFixtures.runtime.appendingPathComponent("media", isDirectory: true)

    func testMergeOfInputsWithMoovDurations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fmp4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("video.mp4")
        let audio = root.appendingPathComponent("audio.m4a")
        try writeWithMoovDuration(Self.media.appendingPathComponent("video.m4s"), to: video, seconds: 2)
        try writeWithMoovDuration(Self.media.appendingPathComponent("audio.m4s"), to: audio, seconds: 2)

        let output = root.appendingPathComponent("out.mp4")
        try await MediaMerger.merge(video: video, audio: audio, output: output, args: [], logger: { _, _ in })
        let asset = AVURLAsset(url: output)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 2, accuracy: 0.2)
        let videoTrack = try await XCTUnwrapAsync(try await asset.loadTracks(withMediaType: .video).first)
        let videoSeconds = try await videoTrack.load(.timeRange).duration.seconds
        XCTAssertEqual(videoSeconds, 2, accuracy: 0.2)
    }

    func testLeavesOtherFilesAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fmp4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The fixture's moov durations are already zero.
        let copy = root.appendingPathComponent("video.mp4")
        try FileManager.default.copyItem(at: Self.media.appendingPathComponent("video.m4s"), to: copy)
        let before = try Data(contentsOf: copy)
        XCTAssertFalse(FragmentedMP4.clearMoovDurations(at: copy))
        XCTAssertEqual(try Data(contentsOf: copy), before)
        // Not an MP4 at all.
        let text = root.appendingPathComponent("note.txt")
        try Data("hello world, not a box".utf8).write(to: text)
        XCTAssertFalse(FragmentedMP4.clearMoovDurations(at: text))
    }

    /// Copies a fragmented file and writes `seconds` into mvhd, tkhd and mdhd, as YouTube's streams have.
    private func writeWithMoovDuration(_ source: URL, to target: URL, seconds: UInt32) throws {
        var data = try Data(contentsOf: source)
        func offset(of box: String) throws -> Int {
            try XCTUnwrap(data.range(of: Data(box.utf8))).lowerBound - 4
        }
        func u32(_ at: Int) -> UInt32 { data[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        func put(_ at: Int, _ value: UInt32) {
            for k in 0..<4 { data[at + k] = UInt8((value >> (24 - 8 * k)) & 0xff) }
        }
        let mvhd = try offset(of: "mvhd"), mdhd = try offset(of: "mdhd"), tkhd = try offset(of: "tkhd")
        XCTAssertEqual([data[mvhd + 8], data[mdhd + 8], data[tkhd + 8]], [0, 0, 0], "version 0 headers")
        let movieScale = u32(mvhd + 20), mediaScale = u32(mdhd + 20)
        put(mvhd + 24, movieScale * seconds)
        put(tkhd + 28, movieScale * seconds)
        put(mdhd + 24, mediaScale * seconds)
        try data.write(to: target)
    }
}

private func XCTUnwrapAsync<T>(_ value: @autoclosure () async throws -> T?, file: StaticString = #filePath,
                               line: UInt = #line) async throws -> T {
    let result = try await value()
    return try XCTUnwrap(result, file: file, line: line)
}
