import DMCore
import Foundation

/// The media port behind `gopeed.runtime.ffmpeg.merge`: puts one video track and one audio track
/// into one file without re-encoding. Each platform implements it (AVFoundation in DMApple).
/// `args` are the plugin's FFmpeg output options; implementations honour the ones they can
/// (`-shortest`, `-metadata key=value`) and log the rest.
public protocol MediaMuxer: Sendable {
    func merge(video: URL, audio: URL, output: URL, args: [String], logger: @escaping PluginLogger) async throws
}
