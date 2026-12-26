import Foundation

/// ffmpeg and ffprobe, run inside the app (docs/architecture-next.md, media core): merging, other containers, other
/// codecs, thumbnails. One core for the app's own work, scripts, wasm modules and Gopeed extensions; DMMedia has it.
public protocol MediaCore: Sendable {
    /// Returns what the tool gave as its result (ffprobe). Throws `MediaError`, or `CancellationError` when cancelled.
    @discardableResult
    func run(_ job: MediaJob) async throws -> Data
}

/// One run: what anybody would write after `ffmpeg` or `ffprobe`. Relative names begin in `folder`, and nothing outside
/// of it can be opened. Web addresses are opened by `transport`, everything else that connects is held to the same rules.
public struct MediaJob: Sendable {
    public enum Tool: String, Sendable { case ffmpeg, ffprobe }

    public var tool: Tool
    public var arguments: [String]
    public var folder: URL
    /// Whose work it is: its plugin's rules and its task's. The app's firewall is asked besides.
    public var policy: NetworkPolicy
    /// Nil: no web addresses.
    public var transport: (any HTTPTransport)?
    /// The login of the plugin, for web addresses.
    public var cookieJar: (any CookieJar)?
    /// A line of its log; true: an error.
    public var log: (@Sendable (String, Bool) -> Void)?
    public var progress: (@Sendable (MediaProgressReport) -> Void)?

    public init(_ arguments: [String], tool: Tool = .ffmpeg, in folder: URL, policy: NetworkPolicy = .denyAll, transport: (any HTTPTransport)? = nil,
                cookieJar: (any CookieJar)? = nil, log: (@Sendable (String, Bool) -> Void)? = nil, progress: (@Sendable (MediaProgressReport) -> Void)? = nil) {
        self.tool = tool
        self.arguments = arguments
        self.folder = folder
        self.policy = policy
        self.transport = transport
        self.cookieJar = cookieJar
        self.log = log
        self.progress = progress
    }
}

/// How far ffmpeg got.
public struct MediaProgressReport: Codable, Hashable, Sendable {
    /// Of the output, so far.
    public var seconds: Double?
    public var bytes: Int64?
    /// Times as fast as playing it.
    public var speed: Double?
    public var frame: Int?

    public init(seconds: Double? = nil, bytes: Int64? = nil, speed: Double? = nil, frame: Int? = nil) {
        self.seconds = seconds
        self.bytes = bytes
        self.speed = speed
        self.frame = frame
    }
}

public struct MediaError: Error, LocalizedError, Hashable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A file, and what is taken of it, in FFmpeg's words: `v:0`, `a?` (every audio, or none).
public struct MediaInput: Hashable, Sendable {
    public var file: URL
    public var streams: [String]
    public init(_ file: URL, _ streams: [String] = ["v?", "a?", "s?"]) { (self.file, self.streams) = (file, streams) }
}

extension MediaCore {
    /// Puts streams into another file as they are, without encoding them again (subtitles take the form the container has).
    /// The container goes by the output's name; `format` says it otherwise.
    public func join(_ inputs: [MediaInput], to output: URL, format: String? = nil, arguments: [String] = [], log: (@Sendable (String, Bool) -> Void)? = nil) async throws {
        let (folder, names) = MediaNames.names(inputs.map(\.file) + [output])
        let container = (format ?? output.pathExtension).lowercased(), isMP4 = ["mp4", "mov", "m4a", "m4v"].contains(container)
        // (-y: what a run that broke off left there.)
        var job = MediaJob(["-y"], in: folder, log: log)
        for name in names.dropLast() { job.arguments += ["-i", name] }
        for (index, input) in inputs.enumerated() { for stream in input.streams { job.arguments += ["-map", "\(index):\(stream)"] } }
        job.arguments += ["-c", "copy", "-c:s", isMP4 ? "mov_text" : container == "webm" ? "webvtt" : "copy"]
        if isMP4 {
            job.arguments += ["-movflags", "+faststart"]
            // Apple's players know HEVC in an MP4 by this name only.
            for (name, input) in zip(names, inputs) where input.streams.contains(where: { $0.hasPrefix("v") }) {
                if try await streams(name, in: folder, log: log).streams.contains(where: { $0.codec_name == "hevc" }) { job.arguments += ["-tag:v", "hvc1"] }
            }
        }
        job.arguments += arguments
        if let format { job.arguments += ["-f", MediaNames.muxer(format)] }
        job.arguments.append(names[inputs.count])
        try await run(job)
    }

    /// The picture and every sound of a segment as a fragmented MP4, without encoding them again. Every frame keeps its time,
    /// and the next segment has the same head, but for the sound's bit rate.
    public func fragment(_ input: URL, to output: URL) async throws {
        let (folder, names) = MediaNames.names([input, output])
        let found = try await streams(names[0], in: folder, log: nil).streams, sounds = found.filter { $0.codec_type == "audio" }
        var job = MediaJob(["-y", "-copyts", "-i", names[0], "-map", "0:v:0?", "-map", "0:a?", "-c", "copy"], in: folder)
        // Apple's players know HEVC in an MP4 by this name only.
        if found.first(where: { $0.codec_type == "video" })?.codec_name == "hevc" { job.arguments += ["-tag:v", "hvc1"] }
        for (index, sound) in sounds.enumerated() where sound.codec_name == "aac" { job.arguments += ["-bsf:a:\(index)", "aac_adtstoasc"] }
        // The head comes after the first frames: only they say what an ADTS sound is.
        job.arguments += ["-map_metadata", "-1", "-avoid_negative_ts", "disabled", "-use_editlist", "0", "-write_btrt", "0",
                          "-movflags", "delay_moov+default_base_moof+frag_keyframe+frag_discont", "-f", "mp4", names[1]]
        try await run(job)
    }

    fileprivate func streams(_ name: String, in folder: URL, log: (@Sendable (String, Bool) -> Void)?) async throws -> MediaStreams {
        try JSONDecoder().decode(MediaStreams.self, from: await run(MediaJob(["-v", "error", "-show_streams", "-show_format", "-of", "json", name], tool: .ffprobe, in: folder, log: log)))
    }
}

public enum MediaNames {
    /// FFmpeg's names of containers.
    public static func muxer(_ format: String) -> String { ["mkv": "matroska", "ts": "mpegts", "m4a": "ipod", "aac": "adts"][format.lowercased()] ?? format.lowercased() }

    /// The folder that holds all of them, and their names in it (`file:` first, so that a colon in a name is a colon).
    public static func names(_ files: [URL]) -> (folder: URL, names: [String]) {
        let paths = files.map { $0.standardizedFileURL.pathComponents }
        var shared = Array(paths.first?.dropLast() ?? ["/"])
        for path in paths { while !path.dropLast().starts(with: shared) { shared.removeLast() } }
        return (URL(fileURLWithPath: NSString.path(withComponents: shared), isDirectory: true),
                paths.map { "file:" + $0.dropFirst(shared.count).joined(separator: "/") })
    }
}

/// Another container and other codecs, by the names people use: h264, hevc, vp8, vp9, copy; aac, mp3, opus, alac, flac, copy.
public struct MediaConversion: Hashable, Sendable {
    public var format: String
    /// Nil: what goes with the container.
    public var video: String?
    public var audio: String?
    /// As FFmpeg writes them: "2M", "128k". Nil: about as good as the original.
    public var videoBitrate: String?
    public var audioBitrate: String?

    public init(format: String, video: String? = nil, audio: String? = nil, videoBitrate: String? = nil, audioBitrate: String? = nil) {
        self.format = format.lowercased()
        self.video = video?.lowercased()
        self.audio = audio?.lowercased()
        self.videoBitrate = videoBitrate
        self.audioBitrate = audioBitrate
    }

    /// Codecs the containers hold when nobody says: the system's encoders where it has them.
    static let usual: [String: (video: String?, audio: String)] = [
        "mp4": ("h264", "aac"), "mov": ("h264", "aac"), "mkv": ("h264", "aac"), "mpegts": ("h264", "aac"), "ts": ("h264", "aac"), "webm": ("vp9", "opus"),
        "mp3": (nil, "mp3"), "m4a": (nil, "aac"), "aac": (nil, "aac"), "opus": (nil, "opus"), "ogg": (nil, "opus"), "flac": (nil, "flac"), "wav": (nil, "pcm_s16le"),
    ]
    /// Where there is only one (h264, hevc: the system's), FFmpeg finds it by the codec's name.
    static let encoders = ["h265": "hevc", "vp8": "libvpx", "vp9": "libvpx-vp9",
                           "mp3": "libmp3lame", "opus": "libopus"]
}

fileprivate struct MediaStreams: Decodable {
    struct Stream: Decodable { var codec_name: String?, codec_type: String?, width: Int?, height: Int?, bit_rate: String?, avg_frame_rate: String?, disposition: [String: Int]? }
    struct Format: Decodable { var bit_rate: String? }
    var streams: [Stream]
    var format: Format?
}

extension MediaCore {
    /// Encodes what has to be encoded: a stream that is already in the codec wanted is taken as it is, unless a bitrate is asked for.
    public func convert(_ input: URL, to output: URL, _ wanted: MediaConversion, arguments: [String] = [], log: (@Sendable (String, Bool) -> Void)? = nil,
                        progress: (@Sendable (MediaProgressReport) -> Void)? = nil) async throws {
        guard let usual = MediaConversion.usual[wanted.format] else { throw MediaError(L("Unsupported format: \(wanted.format)")) }
        let (folder, names) = MediaNames.names([input, output])
        let found = try await streams(names[0], in: folder, log: log)
        // A cover picture is a stream as well, and not the film.
        let film = found.streams.first { $0.codec_type == "video" && $0.disposition?["attached_pic"] != 1 }, sound = found.streams.first { $0.codec_type == "audio" }
        var job = MediaJob(["-y", "-hwaccel", "auto", "-i", names[0]], in: folder, log: log, progress: progress)
        if let codec = usual.video.map({ wanted.video ?? $0 }), let film {
            job.arguments += ["-map", "0:V:0"]
            if codec == "copy" || (codec == film.codec_name && wanted.videoBitrate == nil) {
                job.arguments += ["-c:v", "copy"]
            } else {
                job.arguments += ["-c:v", MediaConversion.encoders[codec] ?? codec, "-b:v", wanted.videoBitrate ?? Self.bitrate(film, found.format, for: codec), "-pix_fmt", "yuv420p"]
                // It does not have to be ready while somebody watches, but this year.
                if codec.hasPrefix("vp") { job.arguments += ["-deadline", "good", "-cpu-used", "5", "-row-mt", "1"] }
            }
            if ["hevc", "h265"].contains(codec == "copy" ? film.codec_name ?? "" : codec), ["mp4", "mov"].contains(wanted.format) { job.arguments += ["-tag:v", "hvc1"] }
        } else {
            job.arguments.append("-vn")
        }
        if let sound {
            let codec = wanted.audio ?? usual.audio
            job.arguments += ["-map", "0:a:0"]
            if codec == "copy" || (codec == sound.codec_name && wanted.audioBitrate == nil) {
                job.arguments += ["-c:a", "copy"]
            } else {
                job.arguments += ["-c:a", MediaConversion.encoders[codec] ?? codec]
                if let bitrate = wanted.audioBitrate ?? (["alac", "flac", "pcm_s16le"].contains(codec) ? nil : "192k") { job.arguments += ["-b:a", bitrate] }
            }
        }
        if ["mp4", "mov", "m4a"].contains(wanted.format) { job.arguments += ["-movflags", "+faststart"] }
        job.arguments += arguments + ["-f", MediaNames.muxer(wanted.format), names[1]]
        try await run(job)
    }

    /// About as good as the original: its own rate, more where the new codec needs more for the same picture.
    private static func bitrate(_ film: MediaStreams.Stream, _ format: MediaStreams.Format?, for codec: String) -> String {
        let need = ["av1": 0.5, "hevc": 0.6, "vp9": 0.6]
        if let rate = (film.bit_rate ?? format?.bit_rate).flatMap(Double.init), rate > 0 {
            return String(Int(rate * max(1, (need[codec] ?? 1) / (need[film.codec_name ?? ""] ?? 1))))
        }
        let rate = (film.avg_frame_rate ?? "").split(separator: "/").compactMap { Double($0) }
        let frames = rate.count == 2 && rate[1] > 0 ? min(max(rate[0] / rate[1], 10), 60) : 30
        return String(Int(max(300_000, Double(film.width ?? 1280) * Double(film.height ?? 720) * frames * 0.09 * (need[codec] ?? 1))))
    }
}
