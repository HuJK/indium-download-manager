import Foundation

extension RecordedMovie {
    /// Writes the movie as an ordinary MP4: the index first, then sound and picture interleaved.
    public func write(to url: URL) throws {
        let chunks = plan()
        let bytes = chunks.reduce(UInt64(0)) { $0 + $1.size }
        // The index says where each chunk is, and its own length decides that: sized first, then filled in.
        let type = Box("ftyp") { $0.text("isom"); $0.u32(0x200); $0.text("isomiso2avc1mp41") }.data
        let wide = bytes > UInt64(UInt32.max) - (64 << 20)
        let head: UInt64 = wide ? 16 : 8
        let length = moov(chunks, start: 0, wide: wide).count
        let index = moov(chunks, start: UInt64(type.count + length) + head, wide: wide)

        let fm = FileManager.default
        try? fm.removeItem(at: url)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        var mdat = Data()
        mdat.u32(wide ? 1 : UInt32(bytes + 8))
        mdat.text("mdat")
        if wide { mdat.u64(bytes + 16) }
        try out.write(contentsOf: type + index + mdat)

        var inputs: [URL: FileHandle] = [:]
        defer { inputs.values.forEach { try? $0.close() } }
        for chunk in chunks {
            try Task.checkCancellation()
            let track = tracks[chunk.track]
            if inputs[track.file] == nil { inputs[track.file] = try FileHandle(forReadingFrom: track.file) }
            let input = inputs[track.file]!
            var data = Data(capacity: Int(chunk.size)), i = chunk.frames.lowerBound
            while i < chunk.frames.upperBound {
                // Frames that lie together are read together.
                let from = track.frames[i].at
                var to = from
                while i < chunk.frames.upperBound, track.frames[i].at == to { to += UInt64(track.frames[i].size); i += 1 }
                try input.seek(toOffset: from)
                guard to > from else { continue }
                guard let part = try input.read(upToCount: Int(to - from)), part.count == Int(to - from) else { throw CocoaError(.fileReadCorruptFile) }
                data.append(part)
            }
            try out.write(contentsOf: data)
        }
    }

    /// Frames of one track that lie together in the file; one sample description each.
    struct Chunk {
        var track: Int
        var frames: Range<Int>
        var size: UInt64
    }

    /// About half a second of each track in turn.
    func plan() -> [Chunk] {
        var chunks: [(time: Double, chunk: Chunk)] = []
        for (t, track) in tracks.enumerated() {
            var from = 0
            for i in 0...track.frames.count where i > from {
                guard i == track.frames.count || track.frames[i].description != track.frames[from].description
                        || track.seconds(track.frames[i].dts - track.frames[from].dts) >= 0.5 else { continue }
                let size = track.frames[from..<i].reduce(UInt64(0)) { $0 + UInt64($1.size) }
                chunks.append((track.seconds(track.frames[from].dts), Chunk(track: t, frames: from..<i, size: size)))
                from = i
            }
        }
        return chunks.sorted { ($0.time, $0.chunk.track) < ($1.time, $1.chunk.track) }.map(\.chunk)
    }

    private func moov(_ chunks: [Chunk], start: UInt64, wide: Bool) -> Data {
        var offsets = tracks.map { _ in [(at: UInt64, count: Int, description: Int)]() }
        var at = start
        for chunk in chunks {
            offsets[chunk.track].append((at, chunk.frames.count, tracks[chunk.track].frames[chunk.frames.lowerBound].description))
            at += chunk.size
        }
        let clock: Int64 = 1000
        let layouts = tracks.map(Layout.init)
        let longest = zip(tracks, layouts).map { ($1.empty(clock, $0) + $1.shown(clock, $0)) }.max() ?? 0
        return Box("moov") { moov in
            moov.box("mvhd") { box in
                box.u32(0); box.u32(0); box.u32(0); box.u32(UInt32(clock)); box.u32(UInt32(clamping: longest))
                box.u32(0x1_0000); box.u16(0x100); box.u16(0); box.u64(0)
                box.append(Data.identity)
                box.append(Data(count: 24))
                box.u32(UInt32(tracks.count + 1))
            }
            for (t, track) in tracks.enumerated() {
                let layout = layouts[t], empty = layout.empty(clock, track), shown = layout.shown(clock, track)
                moov.box("trak") { trak in
                    trak.box("tkhd") {
                        $0.u32(7); $0.u32(0); $0.u32(0); $0.u32(UInt32(t + 1)); $0.u32(0); $0.u32(UInt32(clamping: empty + shown))
                        $0.u64(0); $0.u16(0); $0.u16(0); $0.u16(track.isVideo ? 0 : 0x100); $0.u16(0)
                        $0.append(track.matrix.count == 36 ? track.matrix : Data.identity)
                        $0.u32(track.width); $0.u32(track.height)
                    }
                    trak.box("edts") { edts in
                        edts.box("elst") {
                            $0.u32(0); $0.u32(empty > 0 ? 2 : 1)
                            if empty > 0 { $0.u32(UInt32(clamping: empty)); $0.u32(.max); $0.u32(0x1_0000) }
                            $0.u32(UInt32(clamping: shown)); $0.u32(UInt32(clamping: layout.first)); $0.u32(0x1_0000)
                        }
                    }
                    trak.box("mdia") { mdia in
                        mdia.box("mdhd") {
                            $0.u32(0x100_0000); $0.u64(0); $0.u64(0); $0.u32(UInt32(track.timescale)); $0.u64(UInt64(layout.length))
                            $0.u16(track.language); $0.u16(0)
                        }
                        mdia.box("hdlr") {
                            $0.u32(0); $0.u32(0); $0.text(track.isVideo ? "vide" : "soun"); $0.append(Data(count: 12))
                            $0.text(track.isVideo ? "VideoHandler\0" : "SoundHandler\0")
                        }
                        mdia.box("minf") { minf in
                            if track.isVideo { minf.box("vmhd") { $0.u32(1); $0.u64(0) } } else { minf.box("smhd") { $0.u32(0); $0.u32(0) } }
                            minf.box("dinf") { dinf in
                                dinf.box("dref") { dref in dref.u32(0); dref.u32(1); dref.box("url ") { $0.u32(1) } }
                            }
                            minf.box("stbl") { layout.write(track, chunks: offsets[t], wide: wide, to: &$0) }
                        }
                    }
                }
            }
        }.data
    }
}

/// A track's times in the file: decode times from 0, and how much later each frame is shown.
private struct Layout {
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
}
