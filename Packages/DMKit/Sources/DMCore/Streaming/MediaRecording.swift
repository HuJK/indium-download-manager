import Foundation

/// What a page fed its media source (MSE), kept as it came: one file per source buffer with the
/// appended bytes, and a log that says how each append was to be read. `RecordedMovie` makes MP4
/// files of it afterwards. Writing is append-only, so what was recorded survives the app's end.
public final class MediaRecordingWriter: @unchecked Sendable {
    /// How the page's source buffer was set when it got the bytes.
    public struct Placement: Hashable, Sendable {
        /// `timestampOffset`, `appendWindowStart` and `appendWindowEnd` (nil: no end), in seconds.
        public var offset: Double
        public var start: Double
        public var end: Double?
        /// `mode === "sequence"`: the media follows what came before, whatever its own times say.
        public var sequence: Bool

        public init(offset: Double = 0, start: Double = 0, end: Double? = nil, sequence: Bool = false) {
            self.offset = offset
            self.start = start
            self.end = end
            self.sequence = sequence
        }
    }

    struct Entry: Codable {
        /// `open`, `data` or `reset`.
        var kind: String
        var buffer: Int
        var source: Int?
        var type: String?
        var size: Int?
        var offset: Double?
        var start: Double?
        var end: Double?
        var sequence: Bool?
    }

    static let logName = "log.jsonl"
    static func fileName(_ buffer: Int) -> String { "buffer-\(buffer).bin" }

    public let folder: URL
    private let queue = DispatchQueue(label: "indium.media-recording")
    private var files: [Int: FileHandle] = [:]
    private var log: FileHandle?
    private var failure: (any Error)?
    private let onFailure: @Sendable (any Error) -> Void

    /// `onFailure` hears once that the disk refused (full, usually); nothing is written after that.
    public init(folder: URL, onFailure: @escaping @Sendable (any Error) -> Void = { _ in }) {
        self.folder = folder
        self.onFailure = onFailure
    }

    /// A source buffer the page added to one of its media sources.
    public func open(buffer: Int, source: Int, type: String) {
        write(Entry(kind: "open", buffer: buffer, source: source, type: type))
    }

    public func append(_ data: Data, buffer: Int, placement: Placement = Placement()) {
        write(Entry(kind: "data", buffer: buffer, size: data.count, offset: placement.offset, start: placement.start,
                    end: placement.end, sequence: placement.sequence ? true : nil), data)
    }

    /// `abort()`: a segment that is not complete yet is given up.
    public func reset(buffer: Int) {
        write(Entry(kind: "reset", buffer: buffer))
    }

    /// Waits until everything is on disk.
    public func close() async {
        await withCheckedContinuation { done in
            queue.async { [self] in
                files.values.forEach { try? $0.close() }
                try? log?.close()
                files = [:]
                log = nil
                done.resume()
            }
        }
    }

    private func write(_ entry: Entry, _ data: Data? = nil) {
        queue.async { [self] in
            guard failure == nil else { return }
            do {
                if let data { try file(entry.buffer).write(contentsOf: data) }
                // The log comes second: it never speaks of bytes that are not there.
                try logFile().write(contentsOf: JSONEncoder().encode(entry) + Data("\n".utf8))
            } catch {
                failure = error
                onFailure(error)
            }
        }
    }

    private func file(_ buffer: Int) throws -> FileHandle {
        if let file = files[buffer] { return file }
        let file = try Self.handle(folder, Self.fileName(buffer))
        files[buffer] = file
        return file
    }

    private func logFile() throws -> FileHandle {
        if let log { return log }
        let file = try Self.handle(folder, Self.logName)
        log = file
        return file
    }

    private static func handle(_ folder: URL, _ name: String) throws -> FileHandle {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }
}

/// One media source of a recording, as the MP4 file it becomes: the frames as they are, nothing is
/// encoded again. What a source buffer would have played is what counts: a later append replaces what
/// it overlaps (the page loaded the same part again, or switched quality), and parts nobody loaded
/// (the user jumped ahead) are closed up.
public struct RecordedMovie: Sendable {
    public enum Failure: Error, Equatable, LocalizedError {
        case protected
        case unsupported(String)
        case nothing

        public var errorDescription: String? {
            switch self {
            case .protected: return "這個影片有 DRM 保護，錄下來的內容無法播放"
            case .unsupported(let type): return "這個網頁用的格式不能存成 MP4：\(type)"
            case .nothing: return "還沒有錄到任何內容"
            }
        }
    }

    /// Which media source of the page it was, in the order they appeared.
    public let source: Int
    let tracks: [RecordedTrack]

    public var hasVideo: Bool { tracks.contains { $0.isVideo } }
    /// Seconds.
    public var duration: Double { tracks.map { $0.seconds($0.end) }.max() ?? 0 }

    /// The movies of a recording's folder. Media sources that never got a whole segment are left out.
    public static func read(_ folder: URL) throws -> [RecordedMovie] {
        guard let log = try? Data(contentsOf: folder.appendingPathComponent(MediaRecordingWriter.logName)) else { throw Failure.nothing }
        // The last line may be cut off (the app was ended while writing).
        let entries = log.split(separator: UInt8(ascii: "\n")).compactMap { try? JSONDecoder().decode(MediaRecordingWriter.Entry.self, from: $0) }
        var sources: [Int: [RecordedTrack]] = [:], buffers: [Int: (source: Int, type: String)] = [:], order: [Int] = []
        for entry in entries where entry.kind == "open" && buffers[entry.buffer] == nil {
            buffers[entry.buffer] = (entry.source ?? 0, entry.type ?? "")
            order.append(entry.buffer)
        }
        var problem: Failure?
        for buffer in order {
            guard let (source, type) = buffers[buffer] else { continue }
            let file = folder.appendingPathComponent(MediaRecordingWriter.fileName(buffer))
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            do {
                sources[source, default: []] += try RecordedTrack.read(file, entries: entries.filter { $0.buffer == buffer }, type: type)
            } catch let failure as Failure {
                problem = failure // another media source may still be fine
            }
        }
        let movies = sources.keys.sorted().compactMap { source -> RecordedMovie? in
            let tracks = closeGaps(sources[source] ?? []).filter { !$0.frames.isEmpty }.sorted { $0.isVideo && !$1.isVideo }
            return tracks.isEmpty ? nil : RecordedMovie(source: source, tracks: tracks)
        }
        if movies.isEmpty { throw problem ?? .nothing }
        return movies
    }

    /// A hole all tracks have, longer than this (seconds), is closed up.
    static let gap = 0.3

    /// Moves everything to start at 0 and closes the holes no track fills, the same for all tracks.
    static func closeGaps(_ tracks: [RecordedTrack]) -> [RecordedTrack] {
        var spans = tracks.flatMap { track in track.spans().map { (track.seconds($0.lowerBound), track.seconds($0.upperBound)) } }
        spans.sort { $0.0 < $1.0 }
        var cuts: [(from: Double, removed: Double)] = [], covered = 0.0, removed = 0.0
        for (i, span) in spans.enumerated() {
            if i == 0 || span.0 > covered + gap {
                removed += span.0 - covered
                cuts.append((span.0, removed))
                covered = span.1
            } else {
                covered = max(covered, span.1)
            }
        }
        return tracks.map { track in
            var track = track
            var cut = 0
            // Frames are in decode order, which is nearly the order they are shown in.
            for i in track.frames.indices {
                let shown = track.seconds(track.frames[i].pts)
                while cut + 1 < cuts.count, cuts[cut + 1].from <= shown + 1e-6 { cut += 1 }
                while cut > 0, cuts[cut].from > shown + 1e-6 { cut -= 1 }
                let shift = Int64((cuts[cut].removed * Double(track.timescale)).rounded())
                track.frames[i].pts -= shift
                track.frames[i].dts -= shift
            }
            track.straighten()
            return track
        }
    }
}

/// A track's frames, in decode order, with where their bytes are.
struct RecordedTrack: Sendable {
    struct Frame: Sendable {
        var dts: Int64
        var pts: Int64
        var duration: Int64
        var at: UInt64
        var size: Int
        var sync: Bool
        /// Index into `descriptions`.
        var description: Int
    }

    let file: URL
    let isVideo: Bool
    /// Ticks per second.
    let timescale: Int64
    let language: UInt16
    let matrix: Data
    /// 16.16 fixed point, the largest of the qualities played.
    var width: UInt32
    var height: UInt32
    /// Sample descriptions (`avc1`, `mp4a`… boxes), one per quality.
    var descriptions: [Data] = []
    var frames: [Frame] = []

    func seconds(_ ticks: Int64) -> Double { Double(ticks) / Double(timescale) }
    var end: Int64 { frames.map { $0.pts + $0.duration }.max() ?? 0 }

    /// What is shown, as spans without holes (a tiny one from rounding does not count).
    func spans() -> [Range<Int64>] {
        var out: [Range<Int64>] = []
        let slack = max(1, timescale / 100)
        for (from, to) in frames.map({ ($0.pts, $0.pts + max(1, $0.duration)) }).sorted(by: { $0.0 < $1.0 }) {
            if let last = out.last, from <= last.upperBound + slack {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, to)
            } else {
                out.append(from..<to)
            }
        }
        return out
    }

    /// Decode times must rise; where two qualities meet they may not.
    mutating func straighten() {
        for i in frames.indices.dropFirst() where frames[i].dts <= frames[i - 1].dts {
            frames[i].dts = frames[i - 1].dts + 1
        }
    }

    /// Puts one fragment's frames in, replacing what they overlap, as a source buffer does.
    mutating func insert(_ batch: [Frame]) {
        guard let first = batch.first else { return }
        let slack = max(first.duration / 4, 0)
        let from = batch.map(\.pts).min()! - slack, to = batch.map { $0.pts + $0.duration }.max()! - slack
        // Usually it simply goes on.
        if let last = frames.last, last.dts < first.dts, last.pts < from, !frames.suffix(32).contains(where: { $0.pts >= from }) {
            frames += batch
            return
        }
        var kept: [Frame] = []
        kept.reserveCapacity(frames.count + batch.count)
        var broken = false
        for frame in frames {
            if frame.pts >= from, frame.pts < to { broken = true; continue }
            // Frames that needed a replaced one go too, up to the next one that stands alone.
            if broken, !frame.sync { continue }
            broken = false
            kept.append(frame)
        }
        // A fragment that starts alone goes where it is shown; one that goes on, by its decode time.
        let place = first.sync ? (kept.lastIndex { $0.pts < from }.map { $0 + 1 } ?? 0)
                               : (kept.firstIndex { $0.dts > first.dts } ?? kept.count)
        kept.insert(contentsOf: batch, at: place)
        frames = kept
    }
}

// MARK: - Reading what was appended

extension RecordedTrack {
    /// The tracks in one source buffer's file (usually one; some pages feed sound and picture together).
    static func read(_ url: URL, entries: [MediaRecordingWriter.Entry], type: String) throws -> [RecordedTrack] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        // Appends between two resets are one byte stream; segments may be cut anywhere.
        var runs: [(from: UInt64, to: UInt64, entries: [(from: UInt64, entry: MediaRecordingWriter.Entry)])] = [(0, 0, [])]
        var at: UInt64 = 0
        for entry in entries {
            switch entry.kind {
            case "data":
                runs[runs.count - 1].entries.append((at, entry))
                at = min(length, at + UInt64(max(0, entry.size ?? 0)))
                runs[runs.count - 1].to = at
            case "reset":
                runs.append((at, at, []))
            default:
                break
            }
        }
        var tracks: [String: RecordedTrack] = [:], order: [String] = []
        var current: [UInt32: Init] = [:]
        var sawBox = false

        func read(_ from: UInt64, _ size: Int) throws -> Data {
            try handle.seek(toOffset: from)
            return try handle.read(upToCount: size) ?? Data()
        }

        for run in runs {
            var at = run.from, index = 0
            while at + 8 <= run.to {
                let head = Bytes(try read(at, 16))
                guard head.count >= 8 else { break }
                var size = UInt64(head.u32(0)), header: UInt64 = 8
                let name = head.name(4)
                if size == 1, head.count >= 16 { size = head.u64(8); header = 16 }
                guard size >= header, name.allSatisfy({ $0.isASCII }) else { break }
                let whole = size <= run.to - at
                switch name {
                case "moov":
                    guard whole, size <= 64 << 20 else { break }
                    sawBox = true
                    current = try Init.read(Bytes(try read(at, Int(size))))
                    for (id, info) in current.sorted(by: { $0.key < $1.key }) {
                        if tracks[info.key] == nil {
                            // A coarse clock would round other qualities' times too much.
                            let scale = info.timescale >= 10_000 ? info.timescale : info.timescale * (10_000 / info.timescale + 1)
                            tracks[info.key] = RecordedTrack(file: url, isVideo: info.isVideo, timescale: scale, language: info.language,
                                                             matrix: info.matrix, width: info.width, height: info.height)
                            order.append(info.key)
                        }
                        tracks[info.key]!.width = max(tracks[info.key]!.width, info.width)
                        tracks[info.key]!.height = max(tracks[info.key]!.height, info.height)
                        current[id]!.descriptions = info.entries.map { tracks[info.key]!.describe($0) }
                    }
                case "moof":
                    guard whole, size <= 64 << 20 else { break }
                    sawBox = true
                    while index + 1 < run.entries.count, run.entries[index + 1].from <= at { index += 1 }
                    let entry = run.entries.isEmpty ? nil : run.entries[index].entry
                    for fragment in try Fragment.read(Bytes(try read(at, Int(size))), at: at, inits: current) {
                        guard var track = tracks[fragment.track.key] else { continue }
                        tracks[fragment.track.key] = nil // no copy while it is changed
                        track.insert(track.placed(fragment, entry: entry, limit: run.to))
                        tracks[fragment.track.key] = track
                    }
                default:
                    sawBox = sawBox || ["ftyp", "styp", "sidx", "mdat", "free", "emsg", "prft", "uuid"].contains(name)
                }
                guard whole else { break }
                at += size
            }
        }
        if !sawBox, length > 0 { throw RecordedMovie.Failure.unsupported(type) }
        return order.compactMap { tracks[$0] }
    }

    /// The index of this sample description, added when it is new.
    private mutating func describe(_ entry: Data) -> Int {
        if let known = descriptions.firstIndex(of: entry) { return known }
        descriptions.append(entry)
        return descriptions.count - 1
    }

    /// A fragment's frames on this track's clock: moved by the buffer's offset, cut at its window.
    private func placed(_ fragment: Fragment, entry: MediaRecordingWriter.Entry?, limit: UInt64) -> [Frame] {
        let scale = Double(timescale) / Double(fragment.track.timescale)
        let exact = timescale % fragment.track.timescale == 0 ? timescale / fragment.track.timescale : nil
        func ticks(_ value: Int64) -> Int64 { exact.map { value * $0 } ?? Int64((Double(value) * scale).rounded()) }
        var shift = Int64(((entry?.offset ?? 0) * Double(timescale)).rounded())
        if entry?.sequence == true, let first = fragment.samples.map({ $0.dts + $0.cts }).min() {
            shift = (frames.isEmpty ? shift : end) - ticks(first)
        }
        let from = Int64(((entry?.start ?? 0) * Double(timescale)).rounded())
        let to = entry?.end.map { $0 * Double(timescale) }.flatMap { $0 < Double(Int64.max / 4) ? Int64($0.rounded()) : nil }
        var out: [Frame] = [], waiting = false
        for sample in fragment.samples {
            let dts = ticks(sample.dts), pts = ticks(sample.dts + sample.cts)
            let frame = Frame(dts: dts + shift, pts: pts + shift, duration: max(1, ticks(sample.dts + sample.duration) - dts),
                              at: sample.at, size: sample.size, sync: sample.sync, description: sample.description)
            // Outside the window, or its bytes never came: gone, and so is what builds on it.
            guard frame.pts >= from, to.map({ frame.pts + frame.duration <= $0 + 1 }) ?? true,
                  sample.at + UInt64(sample.size) <= limit else { waiting = true; continue }
            if waiting, !frame.sync { continue }
            waiting = false
            out.append(frame)
        }
        return out
    }
}

/// Big-endian reads from a box's bytes; out of range reads 0.
private struct Bytes {
    let data: Data
    let base: Int
    init(_ data: Data) {
        self.data = data
        base = data.startIndex
    }

    var count: Int { data.count }
    func u8(_ at: Int) -> UInt8 { at >= 0 && at < count ? data[base + at] : 0 }
    func u16(_ at: Int) -> UInt16 { UInt16(u8(at)) << 8 | UInt16(u8(at + 1)) }
    func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) << 16 | UInt32(u16(at + 2)) }
    func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) << 32 | UInt64(u32(at + 4)) }
    func name(_ at: Int) -> String { String(decoding: (0..<4).map { u8(at + $0) }, as: UTF8.self) }
    func slice(_ range: Range<Int>) -> Data {
        let low = min(max(0, range.lowerBound), count), high = min(max(low, range.upperBound), count)
        return Data(data[(base + low)..<(base + high)])
    }

    /// The boxes in a range: name, and where their content is.
    func boxes(_ range: Range<Int>) -> [(name: String, box: Range<Int>, body: Range<Int>)] {
        var out: [(String, Range<Int>, Range<Int>)] = []
        var at = range.lowerBound
        while at + 8 <= range.upperBound {
            var size = Int(u32(at)), header = 8
            if size == 1 { size = Int(clamping: u64(at + 8)); header = 16 }
            if size == 0 { size = range.upperBound - at }
            guard size >= header, size <= range.upperBound - at else { break }
            out.append((name(at + 4), at..<at + size, at + header..<at + size))
            at += size
        }
        return out
    }

    func find(_ path: [String], in range: Range<Int>) -> Range<Int>? {
        var range = range
        for name in path {
            guard let next = boxes(range).first(where: { $0.name == name }) else { return nil }
            range = next.body
        }
        return range
    }
}

/// An initialization segment's track.
private struct Init {
    var key: String
    var isVideo: Bool
    var timescale: Int64
    var language: UInt16
    var matrix: Data
    var width: UInt32
    var height: UInt32
    var entries: [Data]
    /// Where `entries` are in the recorded track.
    var descriptions: [Int] = []
    // `trex`: what fragments leave out.
    var descriptionIndex: UInt32 = 1
    var duration: UInt32 = 0
    var size: UInt32 = 0
    var flags: UInt32 = 0

    static func read(_ moov: Bytes) throws -> [UInt32: Init] {
        var out: [UInt32: Init] = [:], counts: [String: Int] = [:]
        let top = 8..<moov.count
        for trak in moov.boxes(top) where trak.name == "trak" {
            guard let tkhd = moov.find(["tkhd"], in: trak.body), let mdhd = moov.find(["mdia", "mdhd"], in: trak.body),
                  let hdlr = moov.find(["mdia", "hdlr"], in: trak.body),
                  let stsd = moov.find(["mdia", "minf", "stbl", "stsd"], in: trak.body) else { continue }
            let handler = moov.name(hdlr.lowerBound + 8)
            guard handler == "vide" || handler == "soun" else { continue }
            let entries = moov.boxes(stsd.lowerBound + 8..<stsd.upperBound)
            if entries.contains(where: { $0.name == "encv" || $0.name == "enca" }) { throw RecordedMovie.Failure.protected }
            let wideTrack = moov.u8(tkhd.lowerBound) == 1, wideMedia = moov.u8(mdhd.lowerBound) == 1
            let id = moov.u32(tkhd.lowerBound + (wideTrack ? 20 : 12))
            let rest = tkhd.lowerBound + (wideTrack ? 36 : 24) // after the duration
            let scale = moov.u32(mdhd.lowerBound + (wideMedia ? 20 : 12))
            guard scale > 0, !entries.isEmpty else { continue }
            let n = counts[handler, default: 0]
            counts[handler] = n + 1
            out[id] = Init(key: handler + String(n), isVideo: handler == "vide", timescale: Int64(scale),
                           language: moov.u16(mdhd.lowerBound + (wideMedia ? 32 : 20)), matrix: moov.slice(rest + 16..<rest + 52),
                           width: moov.u32(rest + 52), height: moov.u32(rest + 56), entries: entries.map { moov.slice($0.box) })
        }
        for mvex in moov.boxes(top) where mvex.name == "mvex" {
            for trex in moov.boxes(mvex.body) where trex.name == "trex" {
                let at = trex.body.lowerBound + 4, id = moov.u32(at)
                out[id]?.descriptionIndex = moov.u32(at + 4)
                out[id]?.duration = moov.u32(at + 8)
                out[id]?.size = moov.u32(at + 12)
                out[id]?.flags = moov.u32(at + 16)
            }
        }
        return out
    }
}

/// One track's part of a media segment (`traf`).
private struct Fragment {
    struct Sample {
        var dts: Int64
        var cts: Int64
        var duration: Int64
        var at: UInt64
        var size: Int
        var sync: Bool
        var description: Int
    }

    var track: Init
    var samples: [Sample]

    static func read(_ moof: Bytes, at offset: UInt64, inits: [UInt32: Init]) throws -> [Fragment] {
        var out: [Fragment] = []
        // Without an offset of its own a run starts with the data, right after the `moof`.
        var next = offset + UInt64(moof.count) + 8
        for traf in moof.boxes(8..<moof.count) where traf.name == "traf" {
            guard let tfhd = moof.find(["tfhd"], in: traf.body) else { continue }
            guard let track = inits[moof.u32(tfhd.lowerBound + 4)] ?? (inits.count == 1 ? inits.first?.value : nil) else { continue }
            let flags = moof.u32(tfhd.lowerBound) & 0xff_ffff
            var at = tfhd.lowerBound + 8
            func field(_ flag: UInt32, _ fallback: UInt32) -> UInt32 {
                guard flags & flag != 0 else { return fallback }
                defer { at += 4 }
                return moof.u32(at)
            }
            if flags & 1 != 0 { at += 8 } // a base data offset: media source segments cannot use one
            let index = field(2, track.descriptionIndex), duration = field(8, track.duration)
            let size = field(0x10, track.size), sampleFlags = field(0x20, track.flags)
            let description = track.descriptions.indices.contains(Int(index) - 1) ? track.descriptions[Int(index) - 1] : track.descriptions.first ?? 0
            var time: Int64 = 0
            if let tfdt = moof.find(["tfdt"], in: traf.body) {
                time = moof.u8(tfdt.lowerBound) == 1 ? Int64(clamping: moof.u64(tfdt.lowerBound + 4)) : Int64(moof.u32(tfdt.lowerBound + 4))
            }
            var samples: [Sample] = []
            for trun in moof.boxes(traf.body) where trun.name == "trun" {
                let flags = moof.u32(trun.body.lowerBound) & 0xff_ffff, signed = moof.u8(trun.body.lowerBound) != 0
                let count = Int(moof.u32(trun.body.lowerBound + 4))
                var at = trun.body.lowerBound + 8
                if flags & 1 != 0 {
                    next = UInt64(clamping: Int64(offset) + Int64(Int32(bitPattern: moof.u32(at))))
                    at += 4
                }
                var firstFlags: UInt32?
                if flags & 4 != 0 { firstFlags = moof.u32(at); at += 4 }
                let row = [0x100, 0x200, 0x400, 0x800].reduce(0) { $0 + (flags & UInt32($1) != 0 ? 4 : 0) }
                guard row == 0 ? count <= 1 << 20 : count <= (trun.body.upperBound - at) / row else { break }
                for i in 0..<count {
                    var length = duration, bytes = size, own = i == 0 ? firstFlags ?? sampleFlags : sampleFlags, cts: Int64 = 0
                    if flags & 0x100 != 0 { length = moof.u32(at); at += 4 }
                    if flags & 0x200 != 0 { bytes = moof.u32(at); at += 4 }
                    if flags & 0x400 != 0 { own = moof.u32(at); at += 4 }
                    if flags & 0x800 != 0 { cts = signed ? Int64(Int32(bitPattern: moof.u32(at))) : Int64(moof.u32(at)); at += 4 }
                    samples.append(Sample(dts: time, cts: cts, duration: Int64(length), at: next, size: Int(bytes),
                                          sync: !track.isVideo || own & 0x1_0000 == 0, description: description))
                    time += Int64(length)
                    next += UInt64(bytes)
                }
            }
            out.append(Fragment(track: track, samples: samples))
        }
        return out
    }
}
