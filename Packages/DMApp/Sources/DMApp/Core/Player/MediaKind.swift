import Foundation

/// What can be played, by a file's name.
struct MediaKind: Equatable {
    var isVideo: Bool
    /// The system reads it by itself; the others go through FFmpeg (`MediaStream`).
    var isNative: Bool

    private static let nativeVideo: Set = ["mp4", "m4v", "mov", "3gp", "3g2"]
    private static let nativeSound: Set = ["mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "caf", "flac"]
    private static let video: Set = ["mkv", "webm", "avi", "ts", "m2ts", "mts", "flv", "wmv", "asf", "mpg", "mpeg", "vob", "ogv", "rmvb", "rm", "divx", "f4v"]
    private static let sound: Set = ["mka", "ogg", "oga", "opus", "wma", "ape", "ac3", "dts", "wv", "tta", "amr"]

    init?(_ name: String) {
        let kind = (name as NSString).pathExtension.lowercased()
        isNative = Self.nativeVideo.contains(kind) || Self.nativeSound.contains(kind)
        isVideo = Self.nativeVideo.contains(kind) || Self.video.contains(kind)
        guard isNative || isVideo || Self.sound.contains(kind) else { return nil }
    }

    var symbol: String { isVideo ? "film" : "music.note" }
}
