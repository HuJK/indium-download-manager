import Foundation

/// An HLS playlist (RFC 8216), as far as a downloader needs it: the variants of a master playlist,
/// or the segments of a media playlist with their keys, byte ranges and initialization sections.
public enum HLSPlaylist: Hashable, Sendable {
    case master(HLSMaster)
    case media(HLSMedia)

    public enum ParseError: Error, Equatable, LocalizedError {
        case notAPlaylist
        case empty

        public var errorDescription: String? {
            switch self {
            case .notAPlaylist: return L("Not an HLS playlist (it doesn't start with #EXTM3U)")
            case .empty: return L("The playlist has no segments")
            }
        }
    }

    public static func parse(_ text: String, base: URL) throws -> HLSPlaylist {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let first = lines.first, first.hasPrefix("#EXTM3U") else { throw ParseError.notAPlaylist }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            return .master(parseMaster(lines, base: base))
        }
        let media = parseMedia(lines, base: base)
        guard !media.segments.isEmpty else { throw ParseError.empty }
        return .media(media)
    }

    // MARK: Master

    private static func parseMaster(_ lines: [String], base: URL) -> HLSMaster {
        var variants: [HLSVariant] = []
        var renditions: [HLSRendition] = []
        var pending: [String: String]?
        for line in lines {
            if let value = tag(line, "#EXT-X-STREAM-INF") {
                pending = attributes(value)
            } else if let value = tag(line, "#EXT-X-MEDIA") {
                let a = attributes(value)
                renditions.append(HLSRendition(type: a["TYPE"] ?? "", groupID: a["GROUP-ID"] ?? "", name: a["NAME"],
                                               language: a["LANGUAGE"], isDefault: a["DEFAULT"] == "YES",
                                               url: a["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }))
            } else if !line.hasPrefix("#"), let a = pending {
                pending = nil
                guard let url = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
                let resolution = a["RESOLUTION"]
                let height = resolution.flatMap { $0.split(separator: "x").last }.flatMap { Int($0) }
                variants.append(HLSVariant(url: url, bandwidth: Int(a["AVERAGE-BANDWIDTH"] ?? a["BANDWIDTH"] ?? "") ?? 0,
                                           resolution: resolution, height: height, codecs: a["CODECS"], audioGroup: a["AUDIO"]))
            }
        }
        return HLSMaster(variants: variants, renditions: renditions)
    }

    // MARK: Media

    private static func parseMedia(_ lines: [String], base: URL) -> HLSMedia {
        var segments: [HLSSegment] = []
        var sequence = 0
        var duration = 0.0
        var key: HLSKey?
        var map: HLSMap?
        var range: HLSByteRange?
        var lastRangeEnd: [URL: Int64] = [:]
        var discontinuity = false
        var ended = false
        var targetDuration = 0.0
        for line in lines {
            if let value = tag(line, "#EXT-X-MEDIA-SEQUENCE") {
                sequence = Int(value) ?? 0
            } else if let value = tag(line, "#EXT-X-TARGETDURATION") {
                targetDuration = Double(value) ?? 0
            } else if let value = tag(line, "#EXTINF") {
                duration = Double(value.split(separator: ",").first.map(String.init) ?? "") ?? 0
            } else if let value = tag(line, "#EXT-X-KEY") {
                let a = attributes(value)
                let method = a["METHOD"] ?? "NONE"
                if method == "NONE" {
                    key = nil
                } else {
                    key = HLSKey(method: method, url: a["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL },
                                 iv: a["IV"].flatMap(hexData), keyFormat: a["KEYFORMAT"])
                }
            } else if let value = tag(line, "#EXT-X-MAP") {
                let a = attributes(value)
                if let url = a["URI"].flatMap({ URL(string: $0, relativeTo: base)?.absoluteURL }) {
                    map = HLSMap(url: url, range: a["BYTERANGE"].flatMap { byteRange($0, previousEnd: nil) })
                }
            } else if let value = tag(line, "#EXT-X-BYTERANGE") {
                range = byteRange(value, previousEnd: nil)
            } else if line == "#EXT-X-DISCONTINUITY" {
                discontinuity = true
            } else if line == "#EXT-X-ENDLIST" {
                ended = true
            } else if !line.hasPrefix("#") {
                guard let url = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
                // A byte range without an offset starts where the last one of the same file ended.
                if var r = range, r.offset == nil { r.offset = lastRangeEnd[url] ?? 0; range = r }
                if let r = range, let offset = r.offset { lastRangeEnd[url] = offset + r.length }
                segments.append(HLSSegment(url: url, duration: duration, sequence: sequence, key: key, map: map,
                                           range: range, discontinuity: discontinuity))
                sequence += 1
                duration = 0
                range = nil
                discontinuity = false
            }
        }
        return HLSMedia(segments: segments, targetDuration: targetDuration, ended: ended)
    }

    // MARK: Pieces

    static func tag(_ line: String, _ name: String) -> String? {
        guard line.hasPrefix(name) else { return nil }
        let rest = line.dropFirst(name.count)
        if rest.isEmpty { return "" }
        guard rest.first == ":" else { return nil }
        return String(rest.dropFirst())
    }

    /// `KEY=VALUE,KEY="quoted, value"` attribute lists.
    static func attributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = "", value = "", inKey = true, quoted = false
        func flush() {
            let k = key.trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { result[k.uppercased()] = value }
            key = ""; value = ""; inKey = true
        }
        for ch in text {
            if inKey {
                if ch == "=" { inKey = false } else if ch == "," { flush() } else { key.append(ch) }
            } else if quoted {
                if ch == "\"" { quoted = false } else { value.append(ch) }
            } else if ch == "\"" {
                quoted = true
            } else if ch == "," {
                flush()
            } else {
                value.append(ch)
            }
        }
        flush()
        return result
    }

    static func hexData(_ text: String) -> Data? {
        var hex = text.lowercased()
        if hex.hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    /// `length[@offset]`.
    static func byteRange(_ text: String, previousEnd: Int64?) -> HLSByteRange? {
        let parts = text.split(separator: "@")
        guard let length = parts.first.flatMap({ Int64($0) }) else { return nil }
        return HLSByteRange(length: length, offset: parts.count > 1 ? Int64(parts[1]) : previousEnd)
    }
}

public struct HLSMaster: Hashable, Sendable {
    public var variants: [HLSVariant]
    public var renditions: [HLSRendition]

    /// The best variant: the highest bandwidth, or the one closest to `height` from below.
    public func choose(height: Int? = nil) -> HLSVariant? {
        let sorted = variants.sorted { $0.bandwidth > $1.bandwidth }
        if let height {
            return sorted.first { ($0.height ?? 0) <= height } ?? sorted.last
        }
        return sorted.first
    }

    /// The audio playlist a variant plays with, when its audio is not in the variant itself.
    public func audio(for variant: HLSVariant) -> HLSRendition? {
        guard let group = variant.audioGroup else { return nil }
        let candidates = renditions.filter { $0.type == "AUDIO" && $0.groupID == group && $0.url != nil }
        return candidates.first { $0.isDefault } ?? candidates.first
    }
}

public struct HLSVariant: Hashable, Sendable {
    public var url: URL
    public var bandwidth: Int
    public var resolution: String?
    public var height: Int?
    public var codecs: String?
    public var audioGroup: String?
}

public struct HLSRendition: Hashable, Sendable {
    public var type: String
    public var groupID: String
    public var name: String?
    public var language: String?
    public var isDefault: Bool
    public var url: URL?
}

public struct HLSMedia: Hashable, Sendable {
    public var segments: [HLSSegment]
    public var targetDuration: Double
    /// `#EXT-X-ENDLIST`: a finished stream (video on demand). Without it the stream is live.
    public var ended: Bool

    public var duration: Double { segments.reduce(0) { $0 + $1.duration } }
    /// Fragmented MP4 segments (an `EXT-X-MAP` initialization section) rather than MPEG-TS.
    public var isFragmentedMP4: Bool {
        segments.contains { $0.map != nil } || segments.first.map { ["mp4", "m4s", "m4v", "m4a"].contains($0.url.pathExtension.lowercased()) } == true
    }
}

public struct HLSSegment: Hashable, Sendable {
    public var url: URL
    public var duration: Double
    public var sequence: Int
    public var key: HLSKey?
    public var map: HLSMap?
    public var range: HLSByteRange?
    public var discontinuity: Bool
}

public struct HLSKey: Hashable, Sendable, Codable {
    /// `AES-128`, `SAMPLE-AES`, ...
    public var method: String
    public var url: URL?
    public var iv: Data?
    public var keyFormat: String?

    /// The IV of a segment: the one given, else the media sequence number, big-endian (RFC 8216 5.2).
    public func iv(sequence: Int) -> Data {
        if let iv, iv.count == 16 { return iv }
        var data = Data(count: 16)
        var n = UInt64(max(0, sequence))
        for i in stride(from: 15, through: 8, by: -1) { data[i] = UInt8(n & 0xff); n >>= 8 }
        return data
    }
}

public struct HLSMap: Hashable, Sendable {
    public var url: URL
    public var range: HLSByteRange?
}

public struct HLSByteRange: Hashable, Sendable, Codable {
    public var length: Int64
    public var offset: Int64?

    /// The `Range` header value.
    public var header: String {
        let start = offset ?? 0
        return "bytes=\(start)-\(start + length - 1)"
    }
}
