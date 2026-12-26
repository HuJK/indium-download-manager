import DMCore
import Foundation

/// A film the system's player cannot read itself (Matroska, WebM, AVI, MPEG-TS, ...), made into a stream it can, while it
/// is watched: FFmpeg reads from where the player is and writes pieces of a few seconds, which the player takes from this
/// app (HLS). A picture the system can show is passed on as it is; another one is encoded again, by the hardware.
public actor MediaStream {
    public struct Track: Hashable, Sendable {
        public var index: Int
        public var codec: String
        public var language: String?
        public var title: String?
        public var channels: Int?
        public var isDefault: Bool
        public var isForced: Bool
    }

    enum Kind: Hashable { case picture, sound(Int), text(Int) }

    /// Pieces made before they are asked for, and kept after.
    private static let ahead = 8
    private let kept: Int
    private static let length = 4.0
    /// Nobody asks any more: FFmpeg stops, for others to use it, and begins again when somebody does.
    private static let idle: TimeInterval = 45

    private let transport: FileTransport
    private let core: any MediaCore
    private let folder: URL
    private var server: LoopbackServer?
    /// Where the pieces begin, in seconds; the first is 0.
    private var starts: [Double] = []
    private var duration = 0.0
    private var picture: Picture?
    private var sounds: [Track] = []
    private var texts: [Track] = []
    private struct Picture { var index: Int, width: Int, height: Int, copies: Bool, isHEVC: Bool, frameRate: Double }

    private struct Run {
        var number: Int, first: Int, sounds: Set<Int>
        var folder: URL
        var task: Task<Void, Error>
        /// The last piece it has finished.
        var made: [Kind: Int] = [:]
        var isOver = false
        var error: Error?
    }
    private var run: Run?
    private var runs = 0
    private var pieces: [Kind: [Int: URL]] = [:]
    private var heads: [Kind: Data] = [:]
    /// Pieces FFmpeg came past, so that the words in them are there.
    private var read: Set<Int> = []
    /// Asked for now.
    private var waiting: [UUID: Int] = [:]
    private var last = 0
    private var asked = Date()
    private var stopped = false

    /// - Parameter folder: for the pieces; it is this stream's alone, and goes with it.
    public init(_ transport: FileTransport, core: any MediaCore, folder: URL, kept: Int = 12) { (self.transport, self.core, self.folder, self.kept) = (transport, core, folder, kept) }

    // MARK: Opening

    private struct Probe: Decodable {
        struct Stream: Decodable {
            var index: Int, codec_name: String?, codec_type: String?, width: Int?, height: Int?, pix_fmt: String?, profile: String?, field_order: String?, channels: Int?, avg_frame_rate: String?
            var disposition: [String: Int]?, tags: [String: String]?
        }
        struct Format: Decodable { var duration: String?, start_time: String?, format_name: String? }
        var streams: [Stream], format: Format
    }

    /// Reads what is in the file and returns the address to play.
    public func open() async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let probe = try JSONDecoder().decode(Probe.self, from: try await core.run(MediaJob(["-v", "error", "-show_streams", "-show_format", "-of", "json", FileTransport.address.absoluteString],
                                                                                           tool: .ffprobe, in: folder, policy: FileTransport.policy, transport: transport)))
        guard let duration = probe.format.duration.flatMap(Double.init), duration > 0 else { throw MediaError(L("This file can't be played")) }
        self.duration = duration
        for stream in probe.streams {
            guard let codec = stream.codec_name else { continue }
            func tag(_ name: String) -> String? { stream.tags?.first { $0.key.lowercased() == name }?.value }
            let track = Track(index: stream.index, codec: codec, language: tag("language").flatMap { $0 == "und" ? nil : $0 }, title: tag("title"), channels: stream.channels,
                              isDefault: stream.disposition?["default"] == 1, isForced: stream.disposition?["forced"] == 1)
            switch stream.codec_type {
            case "video" where picture == nil && stream.disposition?["attached_pic"] != 1:
                // What every device of the last years shows: 8 bits of H.264, 8 or 10 of HEVC, whole pictures.
                let format = stream.pix_fmt ?? "", whole = [nil, "progressive", "unknown"].contains(stream.field_order)
                let copies = whole && (codec == "h264" && ["yuv420p", "yuvj420p"].contains(format) || codec == "hevc" && ["yuv420p", "yuvj420p", "yuv420p10le"].contains(format))
                let rate = (stream.avg_frame_rate ?? "").split(separator: "/").compactMap { Double($0) }
                picture = Picture(index: stream.index, width: stream.width ?? 0, height: stream.height ?? 0, copies: copies, isHEVC: codec == "hevc",
                                  frameRate: rate.count == 2 && rate[1] > 0 ? rate[0] / rate[1] : 30)
            case "audio": sounds.append(track)
            case "subtitle" where ["subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text"].contains(codec): texts.append(track)
            default: break
            }
        }
        guard picture != nil || !sounds.isEmpty else { throw MediaError(L("This file can't be played")) }
        starts = stride(from: 0, to: duration, by: Self.length).map { $0 }
        if picture?.copies == true {
            // Only its own index says where a picture can be cut as it is.
            if let cuts = try await index()?.cuts.filter({ $0 < duration }), let first = cuts.first, first < 1 {
                starts = [first]
                for cut in cuts where cut - starts[starts.count - 1] >= Self.length { starts.append(cut) }
            } else { picture?.copies = false }
        }
        let server = LoopbackServer { [weak self] path in await self?.answer(path) ?? .init(status: 404) }
        self.server = server
        let address = try await server.start()
        if stopped { server.stop(); throw CancellationError() }
        return address.appendingPathComponent("film.m3u8")
    }

    private func index() async throws -> MatroskaIndex? {
        let head = try await transport.send(HTTPRequest(url: FileTransport.address, headers: [HTTPHeader("Range", "bytes=0-0")]))
        guard let size = head.value(forHeader: "content-range")?.split(separator: "/").last.flatMap({ Int64($0) }) else { return nil }
        let transport = transport
        return try await MatroskaIndex(size: size) { offset, count in
            try await transport.send(HTTPRequest(url: FileTransport.address, headers: [HTTPHeader("Range", "bytes=\(offset)-\(offset + Int64(count) - 1)")])).body.collect(limit: count)
        }
    }

    public func stop() {
        stopped = true
        run?.task.cancel()
        server?.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: What the player asks

    private func answer(_ path: String) async -> LoopbackServer.Answer {
        let playlist = "application/vnd.apple.mpegurl"
        let parts = path.split(separator: "/").map(String.init)
        guard !stopped, let first = parts.first else { return .init(status: 404) }
        if first == "film.m3u8" { return .init(type: playlist, body: Data(film().utf8)) }
        guard parts.count == 2, let kind = kind(first) else { return .init(status: 404) }
        if parts[1] == "list.m3u8" { return .init(type: playlist, body: Data(list(kind).utf8)) }
        do {
            if parts[1] == "head" {
                if heads[kind] == nil { _ = try await piece(kind, min(last, starts.count - 1)) }
                return .init(type: "video/mp4", body: heads[kind] ?? Data())
            }
            guard let number = Int(parts[1].prefix { $0 != "." }), starts.indices.contains(number) else { return .init(status: 404) }
            if case .text(let text) = kind { return .init(type: "text/vtt", body: try await words(text, number)) }
            return .init(type: "video/mp4", body: try await piece(kind, number))
        } catch { return .init(status: 503) }
    }

    private func kind(_ name: String) -> Kind? {
        if name == "v" { return .picture }
        guard let number = Int(name.dropFirst()) else { return nil }
        if name.hasPrefix("a"), sounds.indices.contains(number) { return .sound(number) }
        return name.hasPrefix("s") && texts.indices.contains(number) ? .text(number) : nil
    }

    private func film() -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"], stream = "#EXT-X-STREAM-INF:BANDWIDTH=\(rate + 200_000),CLOSED-CAPTIONS=NONE"
        func media(_ type: String, _ group: String, _ tracks: [Track], _ letter: String) {
            var names: Set<String> = []
            let chosen = tracks.firstIndex(where: \.isDefault) ?? (type == "AUDIO" ? 0 : nil)
            for (number, track) in tracks.enumerated() {
                let own = track.title ?? track.language.flatMap { Locale.current.localizedString(forLanguageCode: $0) } ?? "\(number + 1)"
                var name = own.replacingOccurrences(of: "\"", with: "'").components(separatedBy: .newlines).joined(separator: " "), more = 2
                while !names.insert(name).inserted { (name, more) = ("\(own) \(more)", more + 1) }
                var line = "#EXT-X-MEDIA:TYPE=\(type),GROUP-ID=\"\(group)\",NAME=\"\(name)\",DEFAULT=\(number == chosen ? "YES" : "NO"),AUTOSELECT=YES"
                if let language = track.language { line += ",LANGUAGE=\"\(language.filter { $0.isLetter || $0 == "-" })\"" }
                if type == "AUDIO" { line += ",CHANNELS=\"\(track.channels ?? 2)\"" } else { line += ",FORCED=\(track.isForced ? "YES" : "NO")" }
                lines.append(line + ",URI=\"\(letter)\(number)/list.m3u8\"")
            }
        }
        guard let picture else { return (lines + [stream, "a0/list.m3u8", ""]).joined(separator: "\n") }
        stream += ",RESOLUTION=\(picture.width)x\(picture.height)"
        if !sounds.isEmpty {
            media("AUDIO", "sound", sounds, "a")
            stream += ",AUDIO=\"sound\""
        }
        if !texts.isEmpty {
            media("SUBTITLES", "text", texts, "s")
            stream += ",SUBTITLES=\"text\""
        }
        return (lines + [stream, "v/list.m3u8", ""]).joined(separator: "\n")
    }

    private func end(_ number: Int) -> Double { number + 1 < starts.count ? starts[number + 1] : max(duration, starts[number] + 0.1) }

    private func list(_ kind: Kind) -> String {
        let longest = starts.indices.map { end($0) - starts[$0] }.max() ?? Self.length
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(Int(longest.rounded(.up)))", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-MEDIA-SEQUENCE:0"]
        var name = "m4s"
        if case .text = kind { name = "vtt" } else { lines.append("#EXT-X-MAP:URI=\"head\"") }
        for number in starts.indices { lines += [String(format: "#EXTINF:%.5f,", end(number) - starts[number]), "\(number).\(name)"] }
        return (lines + ["#EXT-X-ENDLIST", ""]).joined(separator: "\n")
    }

    // MARK: Pieces

    /// Bits per second an encoded picture gets: plenty, as nothing of it is kept.
    private var rate: Int {
        guard let picture else { return 256_000 }
        return min(20_000_000, max(1_500_000, Int(Double(picture.width * picture.height) * min(60, max(24, picture.frameRate)) * 0.12)))
    }

    private func piece(_ kind: Kind, _ number: Int) async throws -> Data {
        let id = UUID()
        waiting[id] = number
        last = number
        asked = Date()
        defer { waiting[id] = nil }
        var failures = 0
        while true {
            try Task.checkCancellation()
            if stopped { throw CancellationError() }
            collect()
            if let file = pieces[kind]?[number], let data = try? Data(contentsOf: file) {
                let (head, rest) = Self.split(data)
                if heads[kind] == nil { heads[kind] = head }
                return rest
            }
            if let run, run.isOver, run.error != nil, reaches(run, kind, number) {
                failures += 1
                if failures > 2 { throw run.error! }
                begin(at: number, kind)
            } else if run.map({ !reaches($0, kind, number) || $0.isOver }) ?? true { begin(at: number, kind) }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
    }

    /// Whether this run will come to a piece before long. One it is past is gone already.
    private func reaches(_ run: Run, _ kind: Kind, _ number: Int) -> Bool {
        if case .sound(let sound) = kind, !run.sounds.contains(sound) { return false }
        if let made = run.made[kind], number <= made { return false }
        return number >= run.first && number <= newest(run) + Self.ahead + 2
    }

    /// The last piece a run has finished, or the one before its first.
    private func newest(_ run: Run) -> Int { (picture == nil ? run.made.values.max() : run.made[.picture]) ?? run.first - 1 }

    /// Takes what the run has finished: a piece is whole once the next one is there.
    private func collect() {
        guard let run, let names = try? FileManager.default.contentsOfDirectory(atPath: run.folder.path) else { return }
        var made: [Kind: [Int]] = [:]
        for name in names where name.hasSuffix(".mp4") {
            let parts = name.dropLast(4).split(separator: "-")
            if parts.count == 2, let kind = kind(String(parts[0])), let number = Int(parts[1]) { made[kind, default: []].append(number) }
        }
        for (kind, numbers) in made {
            let newest = numbers.max() ?? 0
            for number in numbers where number < newest || run.isOver && run.error == nil {
                pieces[kind, default: [:]][number] = run.folder.appendingPathComponent("\(Self.name(kind))-\(number).mp4")
                let before = self.run?.made[kind] ?? number
                self.run?.made[kind] = max(number, before)
                read.insert(number)
            }
            // What was watched goes.
            for (number, file) in pieces[kind] ?? [:] where number < (waiting.values.min() ?? last) - kept || number > last + 4 * Self.ahead {
                pieces[kind]?[number] = nil
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func name(_ kind: Kind) -> String {
        switch kind {
        case .picture: "v"
        case .sound(let number): "a\(number)"
        case .text(let number): "s\(number)"
        }
    }

    private func begin(at number: Int, _ kind: Kind) {
        run?.task.cancel()
        // Sound and picture are asked for one by one, not always for the same place.
        let first = max(0, min(number, waiting.values.filter { number - $0 < Self.ahead }.min() ?? number))
        var sounds = run?.sounds ?? [self.sounds.firstIndex(where: \.isDefault) ?? 0]
        if case .sound(let sound) = kind { sounds = [sound] }
        if self.sounds.isEmpty { sounds = [] }
        // Anything from an earlier run after this place would be in the way of telling how far this one is.
        for kind in pieces.keys {
            for (number, file) in pieces[kind] ?? [:] where number >= first {
                pieces[kind]?[number] = nil
                try? FileManager.default.removeItem(at: file)
            }
        }
        runs += 1
        let mine = runs, folder = folder.appendingPathComponent("\(mine)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let job = MediaJob(arguments(from: first, sounds: sounds), in: folder, policy: FileTransport.policy, transport: transport.paced { [weak self] in try await self?.pace(mine) })
        let task = Task { [core] in _ = try await core.run(job) }
        run = Run(number: mine, first: first, sounds: sounds, folder: folder, task: task)
        Task {
            let result = await task.result
            if case .failure(let error) = result { ended(mine, error) } else { ended(mine, nil) }
        }
    }

    private func ended(_ number: Int, _ error: Error?) {
        guard run?.number == number else { return }
        run?.isOver = true
        run?.error = error
    }

    /// FFmpeg reads on only while it is not far ahead of what is played.
    private func pace(_ number: Int) async throws {
        while !stopped, let run, run.number == number {
            collect()
            if newest(run) < max(last, waiting.values.max() ?? 0) + Self.ahead { return }
            if Date().timeIntervalSince(asked) > Self.idle {
                run.task.cancel()
                self.run = nil
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw CancellationError()
    }

    #if canImport(Network)
    private static let encoder = ["h264_videotoolbox", "-allow_sw", "1", "-realtime", "1"]
    private static let sounds: Set = ["aac", "ac3", "eac3", "alac"]
    #else
    private static let encoder = ["h264"]
    /// Dolby's are not in every device.
    private static let sounds: Set = ["aac"]
    #endif

    private func arguments(from first: Int, sounds: Set<Int>) -> [String] {
        let start = starts[first], copies = picture?.copies == true
        // Looking for a place to begin, FFmpeg goes back a little further when pictures are out of order.
        var out = ["-v", "error"]
        if first > 0 { out += (copies ? ["-noaccurate_seek"] : []) + ["-ss", String(format: "%.3f", copies ? start + 0.135 : start)] }
        out += ["-copyts", "-i", FileTransport.address.absoluteString]
        // Counted from where it begins.
        let cuts = starts[(first + 1)...].map { String(format: "%.3f", $0 - start) }.joined(separator: ",")
        let split = ["-f", "segment", "-segment_format", "mp4", "-segment_start_number", "\(first)", "-segment_times", cuts.isEmpty ? String(format: "%.0f", duration * 2) : cuts,
                     "-segment_format_options", "movflags=+frag_keyframe+delay_moov+default_base_moof+frag_discont+skip_trailer"]
        if let picture {
            out += ["-map", "0:\(picture.index)"]
            if copies { out += ["-c:v", "copy"] + (picture.isHEVC ? ["-tag:v", "hvc1"] : []) } else {
                out += ["-vf", "yadif=deint=interlaced,format=yuv420p", "-c:v"] + Self.encoder + ["-b:v", "\(rate)",
                        "-force_key_frames", starts[first...].map { String(format: "%.3f", $0) }.joined(separator: ",")]
            }
            out += split + ["v-%d.mp4"]
        }
        for number in sounds.sorted() where self.sounds.indices.contains(number) {
            let sound = self.sounds[number]
            out += ["-map", "0:\(sound.index)"] + (Self.sounds.contains(sound.codec) ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", (sound.channels ?? 2) > 2 ? "448k" : "192k"])
                + (picture == nil ? ["-vn"] : []) + split + ["a\(number)-%d.mp4"]
        }
        for (number, text) in texts.enumerated() { out += ["-map", "0:\(text.index)", "-c:s", "webvtt", "-f", "webvtt", "-flush_packets", "1", "s\(number).vtt"] }
        return out
    }

    /// The words of a track that are on the screen during a piece. They stand in the file next to the picture, so they were
    /// read once the picture was.
    private func words(_ text: Int, _ number: Int) async throws -> Data {
        if !read.contains(number) { _ = try await piece(picture == nil ? .sound(0) : .picture, number) }
        var out = "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:0\n\n"
        var seen: Set<String> = []
        let files = (1...max(1, runs)).compactMap { try? String(contentsOf: folder.appendingPathComponent("\($0)/s\(text).vtt"), encoding: .utf8) }
        for block in files.flatMap({ $0.components(separatedBy: "\n\n") }) where seen.insert(block).inserted {
            guard let line = block.split(separator: "\n").first(where: { $0.contains(" --> ") }) else { continue }
            let times = line.components(separatedBy: " --> ").map { Self.seconds($0.prefix { $0 != " " }) }
            if times.count == 2, times[0] < end(number), times[1] > starts[number] { out += block.trimmingCharacters(in: .newlines) + "\n\n" }
        }
        return Data(out.utf8)
    }

    private static func seconds(_ text: Substring) -> Double { text.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) } }

    /// Every piece FFmpeg writes is a file of its own; the player wants its beginning once.
    static func split(_ data: Data) -> (head: Data, rest: Data) {
        var at = data.startIndex
        while at + 8 <= data.endIndex {
            let size = data[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }, type = String(decoding: data[(at + 4)..<(at + 8)], as: UTF8.self)
            if type == "moof" { break }
            guard size >= 8, at + size <= data.endIndex else { break }
            at += size
        }
        return (Data(data[..<at]), Data(data[at...]))
    }
}
