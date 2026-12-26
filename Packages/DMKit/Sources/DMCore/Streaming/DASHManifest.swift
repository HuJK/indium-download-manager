import Foundation
#if canImport(FoundationXML) && !HAS_OWN_XML
import FoundationXML
#endif

/// A DASH manifest (MPD), as far as a downloader needs it: the first period's video and audio
/// representations and the URLs of their segments. Covers `SegmentTemplate` (with `$Number$` or a
/// `SegmentTimeline` and `$Time$`), `SegmentList`, and a single file per representation
/// (`SegmentBase`, whose index says where its segments are, or `BaseURL` only). Live manifests (`type="dynamic"`) are refused.
public struct DASHManifest: Hashable, Sendable {
    public var duration: Double?
    public var representations: [DASHRepresentation]

    public enum ParseError: Error, Equatable, LocalizedError {
        case notAManifest
        case live
        case noRepresentations

        public var errorDescription: String? {
            switch self {
            case .notAManifest: return L("Not a DASH manifest (MPD)")
            case .live: return L("This is the DASH manifest of a live stream, which can't be downloaded yet")
            case .noRepresentations: return L("The DASH manifest has no video or audio")
            }
        }
    }

    public var videos: [DASHRepresentation] { representations.filter { $0.kind == .video }.sorted { $0.bandwidth > $1.bandwidth } }
    public var audios: [DASHRepresentation] { representations.filter { $0.kind == .audio }.sorted { $0.bandwidth > $1.bandwidth } }

    /// The best video (closest to `height` from below when given) and the best audio.
    public func choose(height: Int? = nil) -> (video: DASHRepresentation?, audio: DASHRepresentation?) {
        var video = videos.first
        if let height { video = videos.first { ($0.height ?? 0) <= height } ?? videos.last }
        return (video, audios.first)
    }

    public static func parse(_ data: Data, base: URL) throws -> DASHManifest {
        let builder = Builder(base: base)
        let parser = XMLParser(data: data)
        parser.delegate = builder
        guard parser.parse(), builder.sawMPD else { throw ParseError.notAManifest }
        if builder.dynamic { throw ParseError.live }
        let manifest = DASHManifest(duration: builder.duration, representations: builder.representations)
        guard !manifest.representations.isEmpty else { throw ParseError.noRepresentations }
        return manifest
    }

    /// ISO 8601 durations as MPDs write them: `PT1H2M3.5S`, `P1DT2H`.
    static func seconds(_ text: String?) -> Double? {
        guard let text, text.hasPrefix("P") else { return nil }
        var total = 0.0, number = "", inTime = false
        for ch in text.dropFirst() {
            switch ch {
            case "T": inTime = true
            case "0"..."9", ".": number.append(ch)
            default:
                let n = Double(number) ?? 0
                number = ""
                switch (ch, inTime) {
                case ("Y", false): total += n * 365 * 86400
                case ("M", false): total += n * 30 * 86400
                case ("W", false): total += n * 7 * 86400
                case ("D", false): total += n * 86400
                case ("H", true): total += n * 3600
                case ("M", true): total += n * 60
                case ("S", true): total += n
                default: break
                }
            }
        }
        return total
    }

    /// Fills a `SegmentTemplate` URL: `$RepresentationID$`, `$Bandwidth$`, `$Number%05d$`, `$Time$`.
    static func fill(_ template: String, id: String, bandwidth: Int, number: Int?, time: Int64?) -> String {
        var out = ""
        var rest = Substring(template)
        while let start = rest.firstIndex(of: "$") {
            out += rest[..<start]
            let after = rest[rest.index(after: start)...]
            guard let end = after.firstIndex(of: "$") else { out += rest[start...]; rest = ""; break }
            let token = after[..<end]
            rest = after[after.index(after: end)...]
            if token.isEmpty { out += "$"; continue }
            let parts = token.split(separator: "%", maxSplits: 1)
            let name = String(parts[0])
            let width = parts.count > 1 ? Int(parts[1].filter(\.isNumber)) ?? 0 : 0
            func padded(_ v: Int64) -> String {
                let s = String(v)
                return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
            }
            switch name {
            case "RepresentationID": out += id
            case "Bandwidth": out += padded(Int64(bandwidth))
            case "Number": out += number.map { padded(Int64($0)) } ?? ""
            case "Time": out += time.map(padded) ?? ""
            default: out += "$" + token + "$"
            }
        }
        return out + rest
    }

    // MARK: Builder

    /// Template values inherit from AdaptationSet to Representation.
    struct Template {
        var initialization: String?
        var media: String?
        var startNumber = 1
        var timescale: Int64 = 1
        var duration: Int64?
        var timeline: [(t: Int64?, d: Int64, r: Int)] = []
        var presentationOffset: Int64 = 0
    }

    final class Builder: NSObject, XMLParserDelegate {
        let base: URL
        var sawMPD = false
        var dynamic = false
        var duration: Double?
        var representations: [DASHRepresentation] = []

        private var periods = 0
        private var stack: [String] = []
        private var text = ""
        private var mpdBase: URL
        private var periodBase: URL
        private var setBase: URL
        private var setKind: DASHRepresentation.Kind?
        private var setTemplate: Template?
        private var setMime: String?
        private var setLanguage: String?
        private var rep: (id: String, bandwidth: Int, width: Int?, height: Int?, codecs: String?, mime: String?, base: URL)?
        private var repTemplate: Template?
        private var repList: (initialization: String?, media: [String], seconds: Double?)?
        /// Where a single file's index ends.
        private var repIndex: Int64?

        init(base: URL) {
            self.base = base
            mpdBase = base; periodBase = base; setBase = base
        }

        private var inFirstPeriod: Bool { periods == 1 }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes a: [String: String] = [:]) {
            let element = name.split(separator: ":").last.map(String.init) ?? name
            stack.append(element)
            text = ""
            switch element {
            case "MPD":
                sawMPD = true
                dynamic = a["type"] == "dynamic"
                duration = DASHManifest.seconds(a["mediaPresentationDuration"])
            case "Period":
                periods += 1
                periodBase = mpdBase
                if duration == nil { duration = DASHManifest.seconds(a["duration"]) }
            case "AdaptationSet" where inFirstPeriod:
                setBase = periodBase
                setMime = a["mimeType"]
                setLanguage = a["lang"]
                setKind = Self.kind(contentType: a["contentType"], mime: a["mimeType"])
                setTemplate = nil
            case "Representation" where inFirstPeriod:
                rep = (a["id"] ?? "\(representations.count)", Int(a["bandwidth"] ?? "") ?? 0, Int(a["width"] ?? ""),
                       Int(a["height"] ?? ""), a["codecs"], a["mimeType"] ?? setMime, setBase)
                repTemplate = setTemplate
                repList = nil
                repIndex = nil
            case "SegmentTemplate" where inFirstPeriod:
                var t = (rep != nil ? repTemplate : setTemplate) ?? Template()
                if let v = a["initialization"] { t.initialization = v }
                if let v = a["media"] { t.media = v }
                if let v = a["startNumber"].flatMap({ Int($0) }) { t.startNumber = v }
                if let v = a["timescale"].flatMap({ Int64($0) }) { t.timescale = v }
                if let v = a["duration"].flatMap({ Int64($0) }) { t.duration = v }
                if let v = a["presentationTimeOffset"].flatMap({ Int64($0) }) { t.presentationOffset = v }
                if rep != nil { repTemplate = t } else { setTemplate = t }
            case "S" where inFirstPeriod:
                let entry = (t: a["t"].flatMap { Int64($0) }, d: Int64(a["d"] ?? "") ?? 0, r: Int(a["r"] ?? "") ?? 0)
                if rep != nil { repTemplate?.timeline.append(entry) } else { setTemplate?.timeline.append(entry) }
            case "SegmentTimeline" where inFirstPeriod:
                if rep != nil { repTemplate?.timeline = [] } else { setTemplate?.timeline = [] }
            case "SegmentList" where inFirstPeriod && rep != nil:
                let scale = Double(a["timescale"] ?? "") ?? 1
                repList = (nil, [], a["duration"].flatMap(Double.init).map { $0 / max(scale, 1) })
            case "Initialization" where inFirstPeriod && rep != nil:
                if repList != nil { repList?.initialization = a["sourceURL"] }
            case "SegmentURL" where inFirstPeriod && rep != nil:
                if let media = a["media"] { repList?.media.append(media) }
            case "SegmentBase" where inFirstPeriod && rep != nil:
                repIndex = a["indexRange"].flatMap { $0.split(separator: "-").last }.flatMap { Int64($0) }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
        /// Only Apple's gives it as characters where nobody has this.
        func parser(_ parser: XMLParser, foundCDATA block: Data) { text += String(decoding: block, as: UTF8.self) }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let element = name.split(separator: ":").last.map(String.init) ?? name
            stack.removeLast()
            let parent = stack.last
            switch element {
            case "BaseURL":
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                switch parent {
                case "MPD": mpdBase = URL(string: value, relativeTo: base)?.absoluteURL ?? mpdBase; periodBase = mpdBase
                case "Period": periodBase = URL(string: value, relativeTo: mpdBase)?.absoluteURL ?? periodBase
                case "AdaptationSet": setBase = URL(string: value, relativeTo: periodBase)?.absoluteURL ?? setBase
                case "Representation":
                    if let r = rep { rep?.base = URL(string: value, relativeTo: r.base)?.absoluteURL ?? r.base }
                default: break
                }
            case "Representation" where inFirstPeriod:
                if let r = rep { finish(r) }
                rep = nil
            case "AdaptationSet":
                setKind = nil
            default:
                break
            }
            text = ""
        }

        private func finish(_ r: (id: String, bandwidth: Int, width: Int?, height: Int?, codecs: String?, mime: String?, base: URL)) {
            let kind = Self.kind(contentType: nil, mime: r.mime) ?? setKind
                ?? (r.height != nil ? .video : r.codecs.map { $0.hasPrefix("mp4a") || $0.hasPrefix("opus") || $0.hasPrefix("ac-3") || $0.hasPrefix("ec-3") ? .audio : .video })
            guard let kind else { return }
            var initialization: URL?
            var segments: [URL] = [], starts: [Double] = [], end: Double?
            if let list = repList {
                initialization = list.initialization.flatMap { URL(string: $0, relativeTo: r.base)?.absoluteURL }
                segments = list.media.compactMap { URL(string: $0, relativeTo: r.base)?.absoluteURL }
                if let seconds = list.seconds { starts = segments.indices.map { Double($0) * seconds } }
            } else if let t = repTemplate, let media = t.media {
                initialization = t.initialization.flatMap {
                    URL(string: DASHManifest.fill($0, id: r.id, bandwidth: r.bandwidth, number: nil, time: nil), relativeTo: r.base)?.absoluteURL
                }
                if !t.timeline.isEmpty {
                    var time: Int64 = 0
                    var number = t.startNumber
                    for s in t.timeline {
                        if let start = s.t { time = start }
                        var repeats = s.r
                        if repeats < 0, let total = duration {
                            // r = -1: repeat until the end of the period.
                            let end = Int64(total * Double(t.timescale)) + t.presentationOffset
                            repeats = s.d > 0 ? Int((end - time + s.d - 1) / s.d) - 1 : 0
                        }
                        for _ in 0...max(0, repeats) {
                            let path = DASHManifest.fill(media, id: r.id, bandwidth: r.bandwidth, number: number, time: time)
                            if let url = URL(string: path, relativeTo: r.base)?.absoluteURL {
                                segments.append(url)
                                starts.append(Double(time - t.presentationOffset) / Double(t.timescale))
                            }
                            time += s.d
                            number += 1
                            end = Double(time - t.presentationOffset) / Double(t.timescale)
                        }
                    }
                } else if let d = t.duration, d > 0, let total = duration {
                    let count = Int((total * Double(t.timescale) / Double(d)).rounded(.up))
                    for i in 0..<count {
                        let path = DASHManifest.fill(media, id: r.id, bandwidth: r.bandwidth, number: t.startNumber + i, time: nil)
                        if let url = URL(string: path, relativeTo: r.base)?.absoluteURL {
                            segments.append(url)
                            starts.append(Double(i) * Double(d) / Double(t.timescale))
                        }
                    }
                }
            } else {
                // SegmentBase or a bare BaseURL: the representation is one file.
                segments = [r.base]
            }
            guard !segments.isEmpty else { return }
            let total = max(end ?? 0, duration ?? 0, (starts.last ?? 0) + 0.001)
            // Nobody says how long they are: as long as each other.
            if starts.count != segments.count { starts = segments.indices.map { Double($0) * total / Double(segments.count) } }
            representations.append(DASHRepresentation(id: r.id, kind: kind, bandwidth: r.bandwidth, width: r.width,
                                                      height: r.height, codecs: r.codecs, language: setLanguage,
                                                      initialization: initialization, segments: segments, starts: starts, seconds: end ?? total,
                                                      indexEnd: repIndex))
        }

        static func kind(contentType: String?, mime: String?) -> DASHRepresentation.Kind? {
            let value = (contentType ?? mime ?? "").lowercased()
            if value.hasPrefix("video") { return .video }
            if value.hasPrefix("audio") { return .audio }
            return nil
        }
    }
}

public struct DASHRepresentation: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable { case video, audio }
    public var id: String
    public var kind: Kind
    public var bandwidth: Int
    public var width: Int?
    public var height: Int?
    public var codecs: String?
    public var language: String?
    public var initialization: URL?
    public var segments: [URL]
    /// When each segment begins, and how long all of it is, in seconds.
    public var starts: [Double] = []
    public var seconds = 0.0
    /// It is one file that comes in pieces: where the index of them ends (its last byte).
    public var indexEnd: Int64?
}
