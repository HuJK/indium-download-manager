import Foundation

/// Where a Matroska or WebM file can be cut: the places its own index lists for the picture. Reads the little that takes.
struct MatroskaIndex {
    /// Seconds, in order.
    var cuts: [Double] = []

    /// Bytes from a place; fewer at the end.
    typealias Read = (_ offset: Int64, _ count: Int) async throws -> Data

    private struct Element { var id: UInt32, body: Int64, size: Int64? }
    private static let segment: UInt32 = 0x18538067, seekHead: UInt32 = 0x114D9B74, info: UInt32 = 0x1549A966, tracks: UInt32 = 0x1654AE6B, cues: UInt32 = 0x1C53BB6B, cluster: UInt32 = 0x1F43B675
    /// An index is small; more than this is something else.
    private static let most: Int64 = 32 << 20

    /// Nil: not such a file, or without an index.
    init?(size: Int64, read: @escaping Read) async throws {
        let source = Source(size: size, read: read)
        guard let header = try await source.element(at: 0), header.id == 0x1A45DFA3, let length = header.size,
              let segment = try await source.element(at: header.body + length), segment.id == Self.segment else { return nil }
        var at = segment.body, scale = 1_000_000.0, video: UInt64?, places: [UInt32: Int64] = [:]
        var found: [UInt32: Element] = [:]
        // What stands before the first cluster, and what the seek head says is further on.
        while at < size, let element = try await source.element(at: at) {
            found[element.id] = element
            if element.id == Self.cluster { break }
            guard let length = element.size else { break }
            if element.id == Self.seekHead {
                for seek in Self.children(try await source.body(element)) where seek.id == 0x4DBB {
                    let fields = Self.children(seek.body)
                    if let id = fields.first(where: { $0.id == 0x53AB })?.number, let place = fields.first(where: { $0.id == 0x53AC })?.number { places[UInt32(truncatingIfNeeded: id)] = segment.body + Int64(clamping: place) }
                }
            }
            at = element.body + length
        }
        for id in [Self.info, Self.tracks, Self.cues] where found[id] == nil {
            if let place = places[id], place < size, let element = try await source.element(at: place), element.id == id { found[id] = element }
        }
        if let info = found[Self.info], let own = Self.children(try await source.body(info)).first(where: { $0.id == 0x2AD7B1 })?.number, own > 0 { scale = Double(own) }
        if let tracks = found[Self.tracks] {
            for track in Self.children(try await source.body(tracks)) where track.id == 0xAE {
                let fields = Self.children(track.body)
                if fields.first(where: { $0.id == 0x83 })?.number == 1 { video = video ?? fields.first(where: { $0.id == 0xD7 })?.number }
            }
        }
        guard let video, let cues = found[Self.cues] else { return nil }
        for point in Self.children(try await source.body(cues)) where point.id == 0xBB {
            let fields = Self.children(point.body)
            guard let time = fields.first(where: { $0.id == 0xB3 })?.number,
                  fields.contains(where: { $0.id == 0xB7 && Self.children($0.body).contains { $0.id == 0xF7 && $0.number == video } }) else { continue }
            cuts.append(Double(time) * scale / 1_000_000_000)
        }
        cuts = Array(Set(cuts)).sorted()
        if cuts.isEmpty { return nil }
    }

    private final class Source {
        /// The parts are small and stand together: read in one go, and kept.
        private static let block = 256 << 10
        private let size: Int64, ask: Read
        private var kept: (offset: Int64, bytes: Data) = (0, Data())

        init(size: Int64, read: @escaping Read) { (self.size, ask) = (size, read) }

        private func read(_ offset: Int64, _ count: Int) async throws -> Data {
            let count = Int(min(Int64(count), size - offset)), skip = offset - kept.offset
            if skip < 0 || skip + Int64(count) > Int64(kept.bytes.count) { kept = (offset, try await ask(offset, Int(min(Int64(max(count, Self.block)), size - offset)))) }
            let from = kept.bytes.startIndex + Int(offset - kept.offset)
            return kept.bytes[from..<min(from + count, kept.bytes.endIndex)]
        }

        func element(at offset: Int64) async throws -> Element? {
            guard offset < size else { return nil }
            let head = [UInt8](try await read(offset, 12))
            guard let id = Self.number(head, 0, keepsMark: true), id.length <= 4, let size = Self.number(head, id.length, keepsMark: false) else { return nil }
            let unknown = size.value == (UInt64(1) << (7 * UInt64(size.length))) - 1
            return Element(id: UInt32(id.value), body: offset + Int64(id.length + size.length), size: unknown ? nil : Int64(clamping: size.value))
        }

        func body(_ element: Element) async throws -> [UInt8] {
            guard let length = element.size, length <= MatroskaIndex.most else { return [] }
            return [UInt8](try await read(element.body, Int(length)))
        }

        /// A number whose first byte says how long it is.
        static func number(_ bytes: [UInt8], _ at: Int, keepsMark: Bool) -> (value: UInt64, length: Int)? {
            guard at < bytes.count, bytes[at] != 0 else { return nil }
            let length = bytes[at].leadingZeroBitCount + 1
            guard at + length <= bytes.count else { return nil }
            var value = UInt64(bytes[at])
            if !keepsMark { value &= (UInt64(1) << UInt64(8 - length)) - 1 }
            for byte in bytes[(at + 1)..<(at + length)] { value = value << 8 | UInt64(byte) }
            return (value, length)
        }
    }

    private struct Child {
        var id: UInt32, body: [UInt8]
        var number: UInt64? { body.isEmpty || body.count > 8 ? nil : body.reduce(0) { $0 << 8 | UInt64($1) } }
    }

    private static func children(_ bytes: [UInt8]) -> [Child] {
        var out: [Child] = [], at = 0
        while let id = Source.number(bytes, at, keepsMark: true), id.length <= 4, let size = Source.number(bytes, at + id.length, keepsMark: false) {
            let from = at + id.length + size.length
            guard size.value <= UInt64(bytes.count - from) else { break }
            at = from + Int(size.value)
            out.append(Child(id: UInt32(id.value), body: Array(bytes[from..<at])))
        }
        return out
    }
}
