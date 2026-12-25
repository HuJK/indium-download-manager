import Foundation

/// What there is to know of a segment before it goes into a film: whether it is a fragmented MP4, and from when to when.
struct MovieSegment {
    /// On its own clock, in seconds; nil: there is nothing in it that could be read as it is.
    var span: Range<Double>?

    /// `files`: what is needed to read it (an initialization segment), then itself.
    static func read(_ files: [URL]) throws -> MovieSegment {
        var inits: [UInt32: Init] = [:], from = Double.infinity, to = -Double.infinity
        for file in files {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let length = try handle.seekToEnd()
            var at: UInt64 = 0
            while at + 8 <= length {
                try handle.seek(toOffset: at)
                let head = Bytes(try handle.read(upToCount: 16) ?? Data()), name = head.name(4)
                var size = UInt64(head.u32(0))
                if size == 1 { size = head.u64(8) } else if size == 0 { size = length - at }
                guard size >= 8, size <= length - at, name.allSatisfy(\.isASCII) else { break }
                if name == "moov" || name == "moof", size <= 64 << 20 {
                    try handle.seek(toOffset: at)
                    let box = Bytes(try handle.read(upToCount: Int(size)) ?? Data())
                    if name == "moov" { inits = try Init.read(box) } else {
                        for fragment in try Fragment.read(box, at: at, inits: inits) {
                            let scale = Double(fragment.track.timescale), edit = fragment.track.edit
                            for sample in fragment.samples {
                                from = min(from, Double(sample.dts + sample.cts - edit) / scale)
                                to = max(to, Double(sample.dts + sample.cts - edit + max(1, sample.duration)) / scale)
                            }
                        }
                    }
                }
                at += size
            }
        }
        return MovieSegment(span: from < to ? from..<to : nil)
    }
}

/// The index of an MP4 that is one file but comes in pieces (`sidx`; DASH, `SegmentBase`).
struct SegmentIndex: Equatable {
    struct Piece: Equatable {
        var bytes: ClosedRange<Int64>
        /// Seconds, from the first one's beginning.
        var at: Double
        var seconds: Double
    }

    var pieces: [Piece] = []

    /// - Parameter data: the file from its beginning to where the index ends. Nil: there is none that says where the
    ///   pieces are (it may only name other indexes).
    init?(_ data: Data) {
        let bytes = Bytes(data)
        guard let box = bytes.boxes(0..<bytes.count).first(where: { $0.name == "sidx" }) else { return nil }
        let isWide = bytes.u8(box.body.lowerBound) != 0
        var at = box.body.lowerBound + 8
        let scale = Double(bytes.u32(at))
        guard scale > 0 else { return nil }
        at += isWide ? 12 : 8
        var place = Int64(box.box.upperBound) + (isWide ? Int64(clamping: bytes.u64(at)) : Int64(bytes.u32(at)))
        at += isWide ? 10 : 6 // two bytes are reserved
        let count = Int(bytes.u16(at))
        at += 2
        guard count > 0, at + count * 12 <= box.body.upperBound else { return nil }
        var time = 0.0
        for _ in 0..<count {
            let first = bytes.u32(at), size = Int64(first & 0x7fff_ffff), seconds = Double(bytes.u32(at + 4)) / scale
            guard first & 0x8000_0000 == 0, size > 0 else { return nil }
            pieces.append(Piece(bytes: place...(place + size - 1), at: time, seconds: seconds))
            (place, time, at) = (place + size, time + seconds, at + 12)
        }
    }
}
