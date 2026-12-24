import Foundation

/// The segments of a fragmented MP4, read in the order they stand in the file, while it is still being written: whoever
/// plays it needs neither its end nor its length. Reads the boxes' heads and the `moof`s only.
public struct GrowingFragments: Sendable {
    /// The bytes at a place, waited for; fewer at the file's end.
    public typealias Read = @Sendable (_ offset: Int64, _ count: Int) async throws -> Data

    public struct Track: Hashable, Sendable {
        public var id: UInt32
        public var isVideo: Bool
        public var width: Int
        public var height: Int
    }

    /// What says how the segments after it are to be read.
    public struct Head: Hashable, Sendable {
        public var tracks: [Track]
        /// Where the file says it will end, on its clock; nil: it does not know.
        public let end: Double?
        private let moov: Data

        fileprivate init(_ moov: Data, _ found: [UInt32: Init]) {
            self.moov = moov
            let box = Bytes(moov), all = 8..<box.count
            if let mvhd = box.find(["mvhd"], in: all), let mehd = box.find(["mvex", "mehd"], in: all) {
                let scale = box.u32(mvhd.lowerBound + (box.u8(mvhd.lowerBound) == 1 ? 20 : 12))
                let length = box.u8(mehd.lowerBound) == 1 ? Double(box.u64(mehd.lowerBound + 4)) : Double(box.u32(mehd.lowerBound + 4))
                end = length > 0 && scale > 0 ? length / Double(scale) : nil
            } else { end = nil }
            tracks = found.sorted { $0.value.key > $1.value.key }.map { Track(id: $0, isVideo: $1.isVideo, width: Int($1.width >> 16), height: Int($1.height >> 16)) }
        }

        /// An initialization segment of these tracks alone.
        public func data(_ ids: Set<UInt32>) -> Data {
            let box = Bytes(moov)
            var out = Box("ftyp") { $0.text("iso5"); $0.u32(0); $0.text("iso5mp41") }.data
            out.box("moov") { moov in
                for (name, whole, body) in box.boxes(8..<box.count) {
                    switch name {
                    case "trak":
                        guard let tkhd = box.find(["tkhd"], in: body), ids.contains(box.u32(tkhd.lowerBound + (box.u8(tkhd.lowerBound) == 1 ? 20 : 12))) else { continue }
                        moov.append(box.slice(whole))
                    case "mvex":
                        moov.box("mvex") { mvex in
                            for (name, whole, body) in box.boxes(body) where name == "trex" && ids.contains(box.u32(body.lowerBound + 4)) { mvex.append(box.slice(whole)) }
                        }
                    case "mvhd": moov.append(box.slice(whole))
                    default: break
                    }
                }
            }
            return out
        }
    }

    public struct Segment: Hashable, Sendable {
        public struct Part: Hashable, Sendable {
            public var track: UInt32
            /// Seconds, on the file's clock.
            public var start: Double
            public var end: Double
            /// Begins with a picture that stands alone.
            public var isSync: Bool
            fileprivate var clock: Int64
            fileprivate var timescale: Int64
            fileprivate var at: Int
            fileprivate var isWide: Bool
        }

        public var offset: Int64
        public var size: Int
        public var parts: [Part]

        /// The segment, read from the file, so many seconds earlier.
        public func moved(_ data: Data, back seconds: Double) -> Data {
            var data = data
            for part in parts {
                let ticks = UInt64(max(0, part.clock - Int64((seconds * Double(part.timescale)).rounded())))
                for i in 0..<(part.isWide ? 8 : 4) {
                    let at = data.startIndex + part.at + i
                    if at < data.endIndex { data[at] = UInt8(truncatingIfNeeded: ticks >> UInt64(8 * ((part.isWide ? 7 : 3) - i))) }
                }
            }
            return data
        }
    }

    public enum Item: Sendable { case head(Head), segment(Segment) }

    private let read: Read
    private var at: Int64 = 0
    private var tracks: [UInt32: Init] = [:]

    public init(_ read: @escaping Read) { self.read = read }

    /// What comes next, once it is there whole; nil at the file's end, or when it is no such file.
    public mutating func next() async throws -> Item? {
        while let (name, size) = try await box(at) {
            switch name {
            case "moov":
                guard size <= 64 << 20 else { return nil }
                let moov = try await read(at, Int(size)), bytes = Bytes(moov)
                guard moov.count == Int(size), bytes.find(["mvex"], in: 8..<bytes.count) != nil else { return nil }
                tracks = try Init.read(bytes)
                at += size
                return .head(Head(moov, tracks))
            case "moof":
                guard size <= 64 << 20, !tracks.isEmpty else { return nil }
                let moof = try await read(at, Int(size))
                guard moof.count == Int(size), let (next, media) = try await box(at + size), next == "mdat" else { return nil }
                let whole = size + media, offset = at, fragments = try Fragment.read(Bytes(moof), at: 0, inits: tracks)
                // There, all of it.
                guard media <= 1 << 30, try await read(at + whole - 1, 1).count == 1 else { return nil }
                at += whole
                let parts = fragments.compactMap { fragment -> Segment.Part? in
                    guard let clock = fragment.clock, !fragment.isAbsolute, let first = fragment.samples.first else { return nil }
                    let scale = Double(fragment.track.timescale), shown = fragment.samples.map { $0.dts + $0.cts }
                    let last = zip(shown, fragment.samples).map { $0 + $1.duration }.max() ?? 0
                    return Segment.Part(track: fragment.track.id, start: Double(shown.min() ?? 0) / scale, end: Double(last) / scale, isSync: first.sync,
                                        clock: clock.value, timescale: fragment.track.timescale, at: clock.at, isWide: clock.isWide)
                }
                if parts.isEmpty { continue }
                return .segment(Segment(offset: offset, size: Int(whole), parts: parts))
            case "mdat": return nil
            default: at += size
            }
        }
        return nil
    }

    private func box(_ at: Int64) async throws -> (name: String, size: Int64)? {
        let head = Bytes(try await read(at, 16))
        guard head.count >= 8 else { return nil }
        let size = head.u32(0) == 1 ? Int64(clamping: head.u64(8)) : Int64(head.u32(0)), name = head.name(4)
        return size >= 8 && name.allSatisfy({ $0.isASCII && !$0.isNewline }) ? (name, size) : nil
    }
}
