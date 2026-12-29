import Foundation

extension RecordedFile {
    /// Gives a file its index, in place, also one the app was ended over: from here on it is an ordinary MP4. What a source
    /// buffer would have played is what counts: a later segment replaces what it overlaps (the page loaded the same part
    /// again, or switched quality), and parts nobody loaded (the page jumped ahead) are closed up.
    public static func finish(_ url: URL) throws -> Contents {
        let tracks = closeGaps(cut(try RecordedTrack.read(url), to: kept(url))).filter { !$0.frames.isEmpty }.sorted { $0.isVideo && !$1.isVideo }
        guard !tracks.isEmpty else { throw Failure.nothing }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let end = try file.seekToEnd(), index = index(tracks, wide: end > UInt64(UInt32.max))
        do {
            try file.write(contentsOf: index)
            try file.synchronize()
            try file.settle()
        } catch {
            // As it was, for another try.
            try? file.truncate(atOffset: end)
            throw error
        }
        // Everything before the index is media now, the fragments' own heads too.
        var media = Data()
        media.u32(1)
        media.text("mdat")
        media.u64(end - mediaAt)
        try file.seek(toOffset: mediaAt)
        try file.write(contentsOf: media)
        return Contents(bytes: Int64(end) + Int64(index.count), seconds: tracks.map { $0.seconds($0.end) }.max() ?? 0, hasVideo: tracks[0].isVideo)
    }

    /// Beside the file, until it is finished: the part that is wanted, for the app may be ended meanwhile.
    static func note(_ url: URL) -> URL { url.appendingPathExtension("part") }

    private static func kept(_ url: URL) -> Range<Double> {
        let parts = (try? String(contentsOf: note(url), encoding: .utf8))?.split(separator: " ").compactMap { Double($0) } ?? []
        return parts.count == 2 && parts[0] < parts[1] ? parts[0]..<parts[1] : 0..<Double.infinity
    }

    /// Only that part, from the last picture before it that needs no other. Nothing of it here: all that is.
    static func cut(_ tracks: [RecordedTrack], to part: Range<Double>) -> [RecordedTrack] {
        guard part != 0..<Double.infinity else { return tracks }
        var from = part.lowerBound
        if let video = tracks.first(where: \.isVideo) {
            from = video.frames.filter(\.sync).map { video.seconds($0.pts) }.filter { $0 <= from + 0.01 }.max() ?? from
        }
        let out = tracks.map { track in
            var track = track
            let clock = Double(track.timescale)
            track.frames.removeAll { let at = Double($0.pts) / clock; return at < from - 0.001 || at >= part.upperBound }
            return track
        }
        return out.contains { !$0.frames.isEmpty } ? out : tracks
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

    private static func index(_ tracks: [RecordedTrack], wide: Bool) -> Data {
        let clock: Int64 = 1000, layouts = tracks.map(Layout.init)
        let longest = zip(tracks, layouts).map { ($1.empty(clock, $0) + $1.shown(clock, $0)) }.max() ?? 0
        return Box("moov") { moov in
            moov.movieHeader(length: longest, tracks: tracks.count)
            for (i, (track, layout)) in zip(tracks, layouts).enumerated() {
                let empty = layout.empty(clock, track), shown = layout.shown(clock, track)
                moov.track(UInt32(i + 1), track.look, length: layout.length, shown: empty + shown, edits: { edts in
                    edts.box("elst") {
                        $0.u32(0); $0.u32(empty > 0 ? 2 : 1)
                        if empty > 0 { $0.u32(UInt32(clamping: empty)); $0.u32(.max); $0.u32(0x1_0000) }
                        $0.u32(UInt32(clamping: shown)); $0.u32(UInt32(clamping: layout.first)); $0.u32(0x1_0000)
                    }
                }) { layout.write(track, chunks: track.chunks(), wide: wide, to: &$0) }
            }
        }.data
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

    /// `vide0`, `soun0`, ... (`Init.key`).
    var key = ""
    /// Its size is the largest of the qualities played.
    var look: TrackLook
    /// Sample descriptions (`avc1`, `mp4a`... boxes), one per quality.
    var descriptions: [Data] = []
    var frames: [Frame] = []

    var isVideo: Bool { look.isVideo }
    var timescale: Int64 { look.timescale }
    func seconds(_ ticks: Int64) -> Double { Double(ticks) / Double(timescale) }
    /// All it has, holes left out.
    var length: Int64 { frames.reduce(0) { $0 + $1.duration } }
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
        guard let first = batch.first, let last = batch.max(by: { $0.pts + $0.duration < $1.pts + $1.duration }) else { return }
        // Where two fragments meet their times are rounded: up to a quarter of a frame is no overlap. (As long as it is shown: the
        // first ones of a film may be decoded in no time, `piece`.)
        let shown = batch.map(\.pts).sorted(), long = shown.count > 1 ? (shown[1] - shown[0], shown[shown.count - 1] - shown[shown.count - 2]) : (first.duration, 0)
        let from = shown[0] - max(long.0 / 4, 0), to = max(shown[shown.count - 1] + 1, last.pts + last.duration - max(last.duration, long.1) / 4)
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

extension RecordedTrack {
    /// The tracks of a file `RecordedFile` wrote, up to where it was cut off.
    static func read(_ url: URL) throws -> [RecordedTrack] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        func read(_ from: UInt64, _ size: Int) throws -> Bytes {
            try handle.seek(toOffset: from)
            return Bytes(try handle.read(upToCount: size) ?? Data())
        }
        var tracks: [String: RecordedTrack] = [:], order: [String] = [], current: [UInt32: Init] = [:]
        guard length > UInt64(RecordedFile.beginning.count), try read(0, 8).name(4) == "ftyp" else { return [] }
        var at = UInt64(RecordedFile.beginning.count)
        while at + 8 <= length {
            let head = try read(at, 8), size = UInt64(head.u32(0)), name = head.name(4)
            guard size >= 8, size <= length - at else { break }
            if name == "moov" {
                let moov = try read(at, Int(size)), found = try Init.read(moov)
                // The index of a file that was finished before says nothing new.
                if moov.find(["mvex"], in: 8..<moov.count) != nil {
                    current = found
                    for (id, info) in found.sorted(by: { $0.key < $1.key }) {
                        if tracks[info.key] == nil {
                            tracks[info.key] = RecordedTrack(key: info.key, look: TrackLook(isVideo: info.isVideo, timescale: info.timescale, language: info.language,
                                                                             matrix: info.matrix, width: info.width, height: info.height))
                            order.append(info.key)
                        }
                        tracks[info.key]!.look.width = max(tracks[info.key]!.look.width, info.width)
                        tracks[info.key]!.look.height = max(tracks[info.key]!.look.height, info.height)
                        current[id]!.descriptions = info.entries.map { tracks[info.key]!.describe($0) }
                    }
                }
            } else if name == "moof" {
                for fragment in try Fragment.read(try read(at, Int(size)), at: at, inits: current) {
                    guard var track = tracks[fragment.track.key] else { continue }
                    tracks[fragment.track.key] = nil // no copy while it is changed
                    let frames = fragment.samples.filter { $0.at + UInt64($0.size) <= length }.map {
                        Frame(dts: $0.dts, pts: $0.dts + $0.cts, duration: $0.duration, at: $0.at, size: $0.size, sync: $0.sync, description: $0.description)
                    }
                    track.insert(track.isVideo ? frames : heard(frames))
                    tracks[fragment.track.key] = track
                }
            }
            at += size
        }
        return order.compactMap { tracks[$0] }
    }

    /// Sound that begins before 0 has decode times that say nothing (`piece`): it is decoded when it is heard.
    private static func heard(_ frames: [Frame]) -> [Frame] {
        var frames = frames
        for i in frames.indices where frames[i].dts > frames[i].pts {
            let end = i + 1 < frames.count ? frames[i + 1].pts : frames[i].dts + frames[i].duration
            frames[i].dts = frames[i].pts
            frames[i].duration = max(1, end - frames[i].pts)
        }
        return frames
    }

    /// The index of this sample description, added when it is new.
    private mutating func describe(_ entry: Data) -> Int {
        if let known = descriptions.firstIndex(of: entry) { return known }
        descriptions.append(entry)
        return descriptions.count - 1
    }

    /// Frames that lie together in the file, with one description each.
    func chunks() -> [(at: UInt64, count: Int, description: Int)] {
        var out: [(at: UInt64, count: Int, description: Int)] = [], end: UInt64 = 0
        for frame in frames {
            if let last = out.last, frame.at == end, frame.description == last.description { out[out.count - 1].count += 1 } else {
                out.append((frame.at, 1, frame.description))
            }
            end = frame.at + UInt64(frame.size)
        }
        return out
    }
}

/// A track's times in the file: decode times from 0, and how much later each frame is shown.
struct Layout {
    /// How far decode times move back so that no frame is shown before it is decoded.
    let lead: Int64
    let from: Int64
    /// Where the first shown frame is, on the file's clock, and where the last one ends.
    let first: Int64
    let last: Int64
    /// The first shown frame's time in the movie.
    let begins: Int64
    let length: Int64

    init(_ track: RecordedTrack) {
        let frames = track.frames
        lead = max(0, frames.map { $0.dts - $0.pts }.max() ?? 0)
        from = (frames.first?.dts ?? 0) - lead
        begins = frames.map(\.pts).min() ?? 0
        first = begins - from
        last = track.end - from
        length = (frames.last.map { $0.dts + $0.duration } ?? 0) - lead - from
    }

    func empty(_ clock: Int64, _ track: RecordedTrack) -> Int64 { max(0, begins) * clock / track.timescale }
    func shown(_ clock: Int64, _ track: RecordedTrack) -> Int64 { ((last - first) * clock + track.timescale - 1) / track.timescale }

    func write(_ track: RecordedTrack, chunks: [(at: UInt64, count: Int, description: Int)], wide: Bool, to stbl: inout Data) {
        let frames = track.frames
        stbl.box("stsd") { out in out.u32(0); out.u32(UInt32(track.descriptions.count)); track.descriptions.forEach { out.append($0) } }
        func runs(_ values: [Int64]) -> [(count: UInt32, value: UInt32)] {
            var out: [(count: UInt32, value: UInt32)] = []
            for value in values {
                let value = UInt32(clamping: value)
                if out.last?.value == value { out[out.count - 1].count += 1 } else { out.append((1, value)) }
            }
            return out
        }
        func table(_ name: String, _ rows: [(count: UInt32, value: UInt32)]) {
            stbl.box(name) { out in out.u32(0); out.u32(UInt32(rows.count)); rows.forEach { out.u32($0.count); out.u32($0.value) } }
        }
        table("stts", runs(frames.indices.map { $0 + 1 < frames.count ? frames[$0 + 1].dts - frames[$0].dts : frames[$0].duration }))
        let late = frames.map { $0.pts - $0.dts + lead }
        if late.contains(where: { $0 != 0 }) { table("ctts", runs(late)) }
        if frames.contains(where: { !$0.sync }) {
            let alone = frames.indices.filter { frames[$0].sync }
            stbl.box("stss") { out in out.u32(0); out.u32(UInt32(alone.count)); alone.forEach { out.u32(UInt32($0 + 1)) } }
        }
        var rows: [(first: Int, count: Int, description: Int)] = []
        for (i, chunk) in chunks.enumerated() where rows.last.map({ $0.count != chunk.count || $0.description != chunk.description }) ?? true {
            rows.append((i + 1, chunk.count, chunk.description))
        }
        stbl.box("stsc") { out in
            out.u32(0); out.u32(UInt32(rows.count))
            rows.forEach { out.u32(UInt32($0.first)); out.u32(UInt32($0.count)); out.u32(UInt32($0.description + 1)) }
        }
        stbl.box("stsz") { out in out.u32(0); out.u32(0); out.u32(UInt32(frames.count)); frames.forEach { out.u32(UInt32($0.size)) } }
        stbl.box(wide ? "co64" : "stco") { out in
            out.u32(0); out.u32(UInt32(chunks.count))
            chunks.forEach { if wide { out.u64($0.at) } else { out.u32(UInt32($0.at)) } }
        }
    }
}

/// What a track is, besides its frames.
struct TrackLook: Sendable {
    let isVideo: Bool
    /// Ticks per second.
    let timescale: Int64
    let language: UInt16
    let matrix: Data
    /// 16.16 fixed point.
    var width: UInt32
    var height: UInt32
}

/// A box under construction.
struct Box {
    let data: Data

    init(_ name: String, _ body: (inout Data) -> Void) {
        var data = Data()
        data.box(name, body)
        self.data = data
    }
}

extension Data {
    fileprivate static let identity: Data = {
        var data = Data()
        [0x1_0000, 0, 0, 0, 0x1_0000, 0, 0, 0, 0x4000_0000].forEach { data.u32($0) }
        return data
    }()

    mutating func u16(_ value: UInt16) { append(contentsOf: [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]) }
    mutating func u32(_ value: UInt32) { u16(UInt16(value >> 16)); u16(UInt16(truncatingIfNeeded: value)) }
    mutating func u64(_ value: UInt64) { u32(UInt32(value >> 32)); u32(UInt32(truncatingIfNeeded: value)) }
    mutating func text(_ value: String) { append(contentsOf: value.utf8) }

    mutating func box(_ name: String, _ body: (inout Data) -> Void) {
        let at = count
        u32(0)
        text(name)
        body(&self)
        let size = UInt32(count - at)
        for i in 0..<4 { self[startIndex + at + i] = UInt8(truncatingIfNeeded: size >> UInt32(24 - 8 * i)) }
    }

    /// `mvhd`; its clock has 1000 ticks a second.
    mutating func movieHeader(length: Int64, tracks: Int) {
        box("mvhd") { box in
            box.u32(0); box.u32(0); box.u32(0); box.u32(1000); box.u32(UInt32(clamping: length))
            box.u32(0x1_0000); box.u16(0x100); box.u16(0); box.u64(0)
            box.append(Data.identity)
            box.append(Data(count: 24))
            box.u32(UInt32(tracks + 1))
        }
    }

    /// - Parameters:
    ///   - length: on the track's clock.
    ///   - shown: on the movie's.
    mutating func track(_ id: UInt32, _ look: TrackLook, length: Int64, shown: Int64, edits: ((inout Data) -> Void)? = nil, _ stbl: (inout Data) -> Void) {
        box("trak") { trak in
            trak.box("tkhd") {
                $0.u32(7); $0.u32(0); $0.u32(0); $0.u32(id); $0.u32(0); $0.u32(UInt32(clamping: shown))
                $0.u64(0); $0.u16(0); $0.u16(0); $0.u16(look.isVideo ? 0 : 0x100); $0.u16(0)
                $0.append(look.matrix.count == 36 ? look.matrix : Data.identity)
                $0.u32(look.width); $0.u32(look.height)
            }
            if let edits { trak.box("edts", edits) }
            trak.box("mdia") { mdia in
                mdia.box("mdhd") {
                    $0.u32(0x100_0000); $0.u64(0); $0.u64(0); $0.u32(UInt32(look.timescale)); $0.u64(UInt64(length))
                    $0.u16(look.language); $0.u16(0)
                }
                mdia.box("hdlr") {
                    $0.u32(0); $0.u32(0); $0.text(look.isVideo ? "vide" : "soun"); $0.append(Data(count: 12))
                    $0.text(look.isVideo ? "VideoHandler\0" : "SoundHandler\0")
                }
                mdia.box("minf") { minf in
                    if look.isVideo { minf.box("vmhd") { $0.u32(1); $0.u64(0) } } else { minf.box("smhd") { $0.u32(0); $0.u32(0) } }
                    minf.box("dinf") { dinf in
                        dinf.box("dref") { dref in dref.u32(0); dref.u32(1); dref.box("url ") { $0.u32(1) } }
                    }
                    minf.box("stbl", stbl)
                }
            }
        }
    }
}
