import Foundation

/// Big-endian reads from a box's bytes; out of range reads 0.
struct Bytes {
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
struct Init: Equatable {
    /// `vide0`, `soun0`, ...: the same track in the next quality's segment, whatever its number there.
    var key: String
    var id: UInt32
    var isVideo: Bool
    var timescale: Int64
    var language: UInt16
    var matrix: Data
    var width: UInt32
    var height: UInt32
    var entries: [Data]
    /// `edts`: how much earlier than its own clock says it is shown, in ticks of it. For pictures that is usually the time
    /// decoding needs ahead, for sound what the encoder put before it.
    var edit: Int64 = 0
    /// Where `entries` are in the recorded track; empty: as they are here.
    var descriptions: [Int] = []
    // `trex`: what fragments leave out.
    var descriptionIndex: UInt32 = 1
    var duration: UInt32 = 0
    var size: UInt32 = 0
    var flags: UInt32 = 0

    /// The first part that is shown, and the empty ones before it.
    private static func edit(_ moov: Bytes, _ elst: Range<Int>, clock: Double, scale: Double) -> Int64 {
        let isWide = moov.u8(elst.lowerBound) == 1, row = isWide ? 20 : 12
        var empty = 0.0, at = elst.lowerBound + 8
        for _ in 0..<min(moov.u32(elst.lowerBound + 4), 16) where at + row <= elst.upperBound {
            let time = isWide ? Int64(bitPattern: moov.u64(at + 8)) : Int64(Int32(bitPattern: moov.u32(at + 4)))
            if time >= 0 { return time - Int64((empty * scale).rounded()) }
            if clock > 0 { empty += Double(isWide ? moov.u64(at) : UInt64(moov.u32(at))) / clock }
            at += row
        }
        return 0
    }

    /// The same track in the same quality: a film's head says the same of both. Numbers and clocks are the segment's own, and
    /// so are the bit rates one names that was made into an MP4 by itself.
    func isLike(_ other: Init) -> Bool {
        key == other.key && language == other.language && matrix == other.matrix && width == other.width && height == other.height
            && entries.map(Self.withoutRates) == other.entries.map(Self.withoutRates)
    }

    /// `esds`: its decoder configuration has the highest and the average rate.
    private static func withoutRates(_ entry: Data) -> Data {
        guard let esds = entry.range(of: Data("esds".utf8)) else { return entry }
        let bytes = Bytes(entry)
        var at = esds.upperBound - entry.startIndex + 4
        /// Past a descriptor's tag and length.
        func enter(_ tag: UInt8) -> Bool {
            guard bytes.u8(at) == tag else { return false }
            at += 1
            while bytes.u8(at) & 0x80 != 0 { at += 1 }
            at += 1
            return true
        }
        guard enter(3) else { return entry }
        let flags = bytes.u8(at + 2)
        at += 3
        if flags & 0x80 != 0 { at += 2 }
        if flags & 0x40 != 0 { at += 1 + Int(bytes.u8(at)) }
        if flags & 0x20 != 0 { at += 2 }
        guard enter(4), at + 13 <= bytes.count else { return entry }
        return bytes.slice(0..<at + 5) + Data(count: 8) + bytes.slice(at + 13..<bytes.count)
    }

    /// - Parameter moov: the whole box.
    static func read(_ moov: Bytes) throws -> [UInt32: Init] {
        var out: [UInt32: Init] = [:], counts: [String: Int] = [:]
        let top = 8..<moov.count, clock = Double(moov.find(["mvhd"], in: top).map { moov.u32($0.lowerBound + (moov.u8($0.lowerBound) == 1 ? 20 : 12)) } ?? 0)
        for trak in moov.boxes(top) where trak.name == "trak" {
            guard let tkhd = moov.find(["tkhd"], in: trak.body), let mdhd = moov.find(["mdia", "mdhd"], in: trak.body),
                  let hdlr = moov.find(["mdia", "hdlr"], in: trak.body),
                  let stsd = moov.find(["mdia", "minf", "stbl", "stsd"], in: trak.body) else { continue }
            let handler = moov.name(hdlr.lowerBound + 8)
            guard handler == "vide" || handler == "soun" else { continue }
            let entries = moov.boxes(stsd.lowerBound + 8..<stsd.upperBound)
            if entries.contains(where: { $0.name == "encv" || $0.name == "enca" }) { throw RecordedFile.Failure.protected }
            let wideTrack = moov.u8(tkhd.lowerBound) == 1, wideMedia = moov.u8(mdhd.lowerBound) == 1
            let id = moov.u32(tkhd.lowerBound + (wideTrack ? 20 : 12))
            let rest = tkhd.lowerBound + (wideTrack ? 36 : 24) // after the duration
            let scale = moov.u32(mdhd.lowerBound + (wideMedia ? 20 : 12))
            guard scale > 0, !entries.isEmpty else { continue }
            let n = counts[handler, default: 0]
            counts[handler] = n + 1
            out[id] = Init(key: handler + String(n), id: id, isVideo: handler == "vide", timescale: Int64(scale),
                           language: moov.u16(mdhd.lowerBound + (wideMedia ? 32 : 20)), matrix: moov.slice(rest + 16..<rest + 52),
                           width: moov.u32(rest + 52), height: moov.u32(rest + 56), entries: entries.map { moov.slice($0.box) })
            if let elst = moov.find(["edts", "elst"], in: trak.body) { out[id]!.edit = edit(moov, elst, clock: clock, scale: Double(scale)) }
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
struct Fragment {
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
    /// Its time in the `moof`: where that number is, whether it has 64 bits, and what it says.
    var clock: (at: Int, isWide: Bool, value: Int64)?
    /// The samples are found by a place in the whole file, not from the `moof` on.
    var isAbsolute = false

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
            let own = max(0, Int(index) - 1)
            let description = track.descriptions.isEmpty ? own : track.descriptions.indices.contains(own) ? track.descriptions[own] : track.descriptions[0]
            var time: Int64 = 0, clock: (Int, Bool, Int64)?
            if let tfdt = moof.find(["tfdt"], in: traf.body) {
                let isWide = moof.u8(tfdt.lowerBound) == 1
                time = isWide ? Int64(clamping: moof.u64(tfdt.lowerBound + 4)) : Int64(moof.u32(tfdt.lowerBound + 4))
                clock = (tfdt.lowerBound + 4, isWide, time)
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
            out.append(Fragment(track: track, samples: samples, clock: clock, isAbsolute: flags & 1 != 0))
        }
        return out
    }
}
