import Foundation

/// Works around AVFoundation reading some fragmented MP4 files as twice their length.
///
/// A fragmented MP4 (DASH / YouTube SABR / Bilibili .m4s) keeps its samples in moof fragments, with
/// empty sample tables in moov. Some muxers still write the total length into moov's mvhd, tkhd and
/// mdhd and the edit list. AVFoundation then counts that length once for moov and again for the
/// fragments, so a 19-second track becomes 38 seconds and a merge holds the last frame for 19 more.
/// FFmpeg ignores those fields. Zeroing them (the usual value for fragmented files) makes AVFoundation
/// take the length from the fragments; the edit list keeps its media time (the B-frame offset).
enum FragmentedMP4 {
    /// Patches the file in place when it is fragmented and its moov has no samples. Returns whether
    /// anything changed. Never throws: an unreadable file is left to AVFoundation to reject.
    @discardableResult
    static func clearMoovDurations(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forUpdating: url) else { return false }
        defer { try? handle.close() }
        guard let (offset, moov) = readTopLevelBox("moov", from: handle) else { return false }
        var data = moov
        let boxes = children(of: data, in: 8..<data.count)
        guard boxes.contains(where: { $0.type == "mvex" }), !hasSamples(data, boxes) else { return false }
        var changed = false
        func zero(_ at: Int, wide: Bool) {
            let width = wide ? 8 : 4
            guard at + width <= data.count, data[at..<at + width].contains(where: { $0 != 0 }) else { return }
            data.replaceSubrange(at..<at + width, with: Data(count: width))
            changed = true
        }
        walk(data, boxes) { box in
            let version = data[box.start + 8]
            let body = box.start + 12 // after size, type, version and flags
            switch box.type {
            case "mvhd", "mdhd": // creation, modification, timescale, then duration
                zero(version == 1 ? body + 20 : body + 12, wide: version == 1)
            case "tkhd": // creation, modification, track ID, reserved, then duration
                zero(version == 1 ? body + 24 : body + 16, wide: version == 1)
            case "elst": // entry count, then (duration, media time, rate) per entry
                guard body + 4 <= box.end else { return }
                let count = Int(readUInt32(data, body))
                let entry = version == 1 ? 20 : 12
                for i in 0..<count where body + 4 + (i + 1) * entry <= box.end {
                    zero(body + 4 + i * entry, wide: version == 1)
                }
            default:
                break
            }
        }
        guard changed else { return false }
        do {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private struct Box {
        var type: String
        var start: Int
        var end: Int
        var header: Int
    }

    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "edts", "mvex"]

    /// Reads the first top-level box of this type: its file offset and bytes (header included).
    private static func readTopLevelBox(_ type: String, from handle: FileHandle) -> (UInt64, Data)? {
        var offset: UInt64 = 0
        let fileSize = (try? handle.seekToEnd()) ?? 0
        while offset + 8 <= fileSize {
            guard (try? handle.seek(toOffset: offset)) != nil, let header = try? handle.read(upToCount: 16),
                  header.count >= 8 else { return nil }
            var size = UInt64(readUInt32(header, 0))
            let name = String(decoding: header[4..<8], as: UTF8.self)
            if size == 1, header.count >= 16 { size = readUInt64(header, 8) }
            if size == 0 { size = fileSize - offset }
            guard size >= 8, offset + size <= fileSize else { return nil }
            if name == type {
                guard size <= 64 << 20, (try? handle.seek(toOffset: offset)) != nil,
                      let data = try? handle.read(upToCount: Int(size)), data.count == Int(size) else { return nil }
                return (offset, data)
            }
            offset += size
        }
        return nil
    }

    private static func children(of data: Data, in range: Range<Int>) -> [Box] {
        var boxes: [Box] = []
        var at = range.lowerBound
        while at + 8 <= range.upperBound {
            var size = Int(readUInt32(data, at))
            var header = 8
            if size == 1, at + 16 <= range.upperBound {
                size = Int(clamping: readUInt64(data, at + 8))
                header = 16
            }
            if size == 0 { size = range.upperBound - at }
            guard size >= header, at + size <= range.upperBound else { break }
            boxes.append(Box(type: String(decoding: data[at + 4..<at + 8], as: UTF8.self),
                             start: at, end: at + size, header: header))
            at += size
        }
        return boxes
    }

    private static func walk(_ data: Data, _ boxes: [Box], _ visit: (Box) -> Void) {
        for box in boxes {
            visit(box)
            if containers.contains(box.type) {
                walk(data, children(of: data, in: box.start + box.header..<box.end), visit)
            }
        }
    }

    /// Whether any track's sample table in moov lists samples (stts entries).
    private static func hasSamples(_ data: Data, _ boxes: [Box]) -> Bool {
        var found = false
        walk(data, boxes) { box in
            if box.type == "stts", box.start + 16 <= box.end, readUInt32(data, box.start + 12) > 0 { found = true }
        }
        return found
    }

    private static func readUInt32(_ data: Data, _ at: Int) -> UInt32 {
        let base = data.startIndex + at
        return data[base..<base + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func readUInt64(_ data: Data, _ at: Int) -> UInt64 {
        let base = data.startIndex + at
        return data[base..<base + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }
}
