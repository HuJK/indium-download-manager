import AVFoundation
import DMCore
import DMRuntime
import Foundation

/// `gopeed.runtime.ffmpeg.merge` on Apple platforms: puts one video track and one audio track into
/// an MP4 with AVFoundation, without re-encoding. Inputs must be containers AVFoundation reads
/// (MP4 / fragmented MP4 / M4A / MOV) with codecs MP4 can carry (H.264, HEVC, AAC...).
/// WebM / Matroska inputs are not supported.
/// The media port on Apple platforms.
public struct AVFoundationMuxer: MediaMuxer {
    public init() {}

    public func merge(video: URL, audio: URL, output: URL, args: [String], logger: @escaping PluginLogger) async throws {
        try await MediaMerger.merge(video: video, audio: audio, output: output, args: args, logger: logger)
    }
}

enum MediaMerger {
    static func merge(video: URL, audio: URL, output: URL, args: [String], logger: PluginLogger) async throws {
        let options = Options(args, logger: logger)
        // The inputs are our own temporary copies; see FragmentedMP4 for why they may need patching.
        if FragmentedMP4.clearMoovDurations(at: video) { logger(.debug, "ffmpeg.merge: cleared moov durations of the video input") }
        if FragmentedMP4.clearMoovDurations(at: audio) { logger(.debug, "ffmpeg.merge: cleared moov durations of the audio input") }
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        let composition = AVMutableComposition()
        do {
            guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
                throw unsupported("影片輸入沒有視訊軌")
            }
            guard let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else {
                throw unsupported("音訊輸入沒有音訊軌")
            }
            let videoRange = try await videoTrack.load(.timeRange)
            let audioRange = try await audioTrack.load(.timeRange)
            var duration = max(videoRange.duration, audioRange.duration)
            if options.shortest { duration = min(videoRange.duration, audioRange.duration) }

            guard let v = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let a = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw unsupported("無法建立輸出音軌") }
            try v.insertTimeRange(CMTimeRange(start: videoRange.start, duration: min(videoRange.duration, duration)),
                                  of: videoTrack, at: .zero)
            try a.insertTimeRange(CMTimeRange(start: audioRange.start, duration: min(audioRange.duration, duration)),
                                  of: audioTrack, at: .zero)
            v.preferredTransform = try await videoTrack.load(.preferredTransform)
            if let language = try? await audioTrack.load(.languageCode) { a.languageCode = language }
        } catch let error as JSHostError {
            throw error
        } catch {
            throw unsupported(error.localizedDescription)
        }

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw unsupported("無法建立匯出工作")
        }
        export.metadata = options.metadata
        export.shouldOptimizeForNetworkUse = true
        try await run(export, to: output)
    }

    private static func run(_ export: AVAssetExportSession, to output: URL) async throws {
        if #available(iOS 18, macOS 15, *) {
            do {
                try await export.export(to: output, as: .mp4)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw unsupported(error.localizedDescription)
            }
            return
        }
        export.outputURL = output
        export.outputFileType = .mp4
        await withTaskCancellationHandler {
            await export.export()
        } onCancel: {
            export.cancelExport()
        }
        switch export.status {
        case .completed:
            return
        case .cancelled:
            throw CancellationError()
        default:
            throw unsupported(export.error?.localizedDescription ?? "匯出失敗")
        }
    }

    private static func unsupported(_ detail: String) -> JSHostError {
        JSHostError("Error", "iOS 無法合併這兩個檔案（只支援 MP4/M4A/MOV 內的 H.264、HEVC、AAC 等格式）：\(detail)")
    }

    /// The subset of FFmpeg output options that means something here. Others are ignored with a log line.
    struct Options {
        var shortest = false
        var metadata: [AVMetadataItem] = []

        init(_ args: [String], logger: PluginLogger) {
            var i = 0
            var ignored: [String] = []
            while i < args.count {
                let arg = args[i]
                switch arg {
                case "-shortest":
                    shortest = true
                case "-metadata" where i + 1 < args.count:
                    i += 1
                    let pair = args[i].split(separator: "=", maxSplits: 1).map(String.init)
                    if pair.count == 2, let identifier = Self.identifiers[pair[0].lowercased()] {
                        let item = AVMutableMetadataItem()
                        item.identifier = identifier
                        item.value = pair[1] as NSString
                        item.extendedLanguageTag = "und"
                        metadata.append(item)
                    }
                default:
                    ignored.append(arg)
                }
                i += 1
            }
            if !ignored.isEmpty { logger(.debug, "ffmpeg.merge: ignoring options \(ignored.joined(separator: " "))") }
        }

        /// iTunes-style tags (©nam, ©ART...), which most MP4 players and ffprobe read.
        private static let identifiers: [String: AVMetadataIdentifier] = [
            "title": .iTunesMetadataSongName,
            "artist": .iTunesMetadataArtist,
            "album": .iTunesMetadataAlbum,
            "comment": .iTunesMetadataUserComment,
            "description": .iTunesMetadataDescription,
            "date": .iTunesMetadataReleaseDate,
        ]
    }
}
