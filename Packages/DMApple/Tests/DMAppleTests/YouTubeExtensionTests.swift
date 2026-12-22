import AVFoundation
import DMCore
@testable import DMApple
import DMRuntime
import XCTest

/// Runs Gopeed's YouTube extension, unmodified, against the real YouTube: installed and converted as
/// the app does, resolved by its operation logic, downloaded by its own engine (onStart, the webview
/// PoToken and the merge in one runtime). Opt-in:
///
///     git clone --depth 1 https://github.com/monkeyWie/gopeed-extension-youtube /tmp/yt
///     DMKIT_YOUTUBE_EXTENSION=/tmp/yt swift test --filter YouTubeExtensionTests
///
/// DMKIT_YOUTUBE_URL picks the video (default: "Me at the zoo", 19 seconds).
@MainActor
final class YouTubeExtensionTests: XCTestCase {
    func testDownloadsAVideo() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["DMKIT_YOUTUBE_EXTENSION"] else {
            throw XCTSkip("set DMKIT_YOUTUBE_EXTENSION to a checkout of gopeed-extension-youtube")
        }
        let video = URL(string: env["DMKIT_YOUTUBE_URL"] ?? "https://www.youtube.com/watch?v=jNQXAC9IVRw")!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("youtube-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = PluginPipeline(root: root, name: "youtube")
        // Installed as the app does: the conversion makes it a task plugin with its own engine.
        let plugin = try pipeline.install(URL(fileURLWithPath: path), settings: ["quality": .string("360p")])
        XCTAssertEqual(plugin.manifest.engine?.modules, ["gopeed"])

        let started = Date()
        let (resolution, ids) = try await pipeline.add(video, limit: 1)
        print("[youtube] resolved: \(resolution.resource.files.map(\.name))")
        let done = try await pipeline.wait(ids)
        let task = try XCTUnwrap(done.first)
        let entry = try XCTUnwrap(task.entries.first)
        XCTAssertEqual(entry.state, .completed, entry.error ?? "")
        XCTAssertEqual(task.engine.id, plugin.id, "the extension's own engine produced the merged file")
        let file = try XCTUnwrap(pipeline.file(entry))
        let asset = AVURLAsset(url: file)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let seconds = try await asset.load(.duration).seconds
        print("[youtube] \(entry.savedPath ?? "") \(entry.receivedBytes) bytes, \(seconds) s, total \(Int(Date().timeIntervalSince(started))) s")
        if let keep = env["DMKIT_YOUTUBE_OUT"] {
            try? FileManager.default.removeItem(atPath: keep)
            try FileManager.default.copyItem(at: file, to: URL(fileURLWithPath: keep))
        }
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertGreaterThan(seconds, 1)
        // A track read at twice its length (fragmented input) would hold the last frame for the rest.
        if let v = videoTracks.first, let a = audioTracks.first {
            let videoSeconds = try await v.load(.timeRange).duration.seconds
            let audioSeconds = try await a.load(.timeRange).duration.seconds
            XCTAssertEqual(videoSeconds, audioSeconds, accuracy: 1)
        }
        for profile in pipeline.usedProfiles {
            await WebDataStores.remove(profile)
        }
    }
}

import WebKit
