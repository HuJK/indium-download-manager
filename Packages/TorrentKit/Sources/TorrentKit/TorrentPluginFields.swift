import DMCore
import Foundation

// The fields of the built-in plugin `builtin/libtorrent` (App/BuiltinPlugins/libtorrent/plugin.json).
// The plugin only declares fields: the app draws them on the standard settings page and the task
// page, and the values come back here. Its `settings` make the engine's `Options`, its
// `taskOptions` one task's `TorrentTaskOptions`. Speeds are KB/s in the fields, bytes here.

extension TorrentEngine.Options {
    /// Options from the plugin's setting values. A missing or unreadable value keeps `base`'s.
    public init(settings values: [String: JSONValue], base: TorrentEngine.Options = .init()) {
        self = base
        let f = FieldReader(values)
        if let kb = f.int("downloadLimit", in: 0...2_000_000) { session.downloadRateLimit = kb * 1024 }
        if let kb = f.int("uploadLimit", in: 0...2_000_000) { session.uploadRateLimit = kb * 1024 }
        if let n = f.int("maxConnections", in: 0...65_535) { session.connectionsLimit = n }
        if let n = f.int("activeDownloads", in: -1...1_000) { session.activeDownloads = n }
        if let n = f.int("activeSeeds", in: -1...1_000) { session.activeSeeds = n }
        if let port = f.int("port", in: 0...65_535) {
            // Ports below 1024 are not ours to take: they mean "pick one", like 0.
            let p = port >= 1024 ? port : 0
            session.listenInterfaces = "0.0.0.0:\(p),[::]:\(p)"
        }
        if let on = f.bool("dht") { session.enableDHT = on }
        if let on = f.bool("natpmp") { session.enableNATPMP = on }
        if let on = f.bool("seeding") { seedingEnabled = on }
        if let ratio = f.double("shareRatio") { shareRatioLimit = ratio > 0 && ratio.isFinite ? min(ratio, 1_000) : nil }
    }
}

/// One task's options (the plugin's `taskOptions`), kept in the task descriptor.
public struct TorrentTaskOptions: Equatable, Sendable {
    public enum Seeding: String, Sendable {
        /// Follow the plugin's `seeding` setting.
        case global = "default"
        case on, off
    }

    /// Bytes per second, 0 = no limit of its own.
    public var downloadLimit: Int = 0
    public var uploadLimit: Int = 0
    /// Pieces in order, to play while downloading.
    public var sequential = false
    public var seeding: Seeding = .global
    /// Extra trackers (http, https or udp URLs). Only ever added: removing one from the field
    /// does not take it off the torrent.
    public var trackers: [String] = []

    public static let maxTrackers = 50

    public init() {}

    public init(_ values: [String: JSONValue]) {
        let f = FieldReader(values)
        downloadLimit = (f.int("downloadLimit", in: 0...2_000_000) ?? 0) * 1024
        uploadLimit = (f.int("uploadLimit", in: 0...2_000_000) ?? 0) * 1024
        sequential = f.bool("sequential") ?? false
        seeding = f.string("seeding").flatMap(Seeding.init(rawValue:)) ?? .global
        trackers = Self.trackers(from: f.string("trackers") ?? "")
    }

    /// Tracker URLs in `text`, separated by spaces, commas or new lines; others are dropped.
    public static func trackers(from text: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for word in text.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            let s = String(word)
            guard s.utf8.count <= 2048, let url = URL(string: s), let host = url.host, !host.isEmpty,
                  ["http", "https", "udp"].contains(url.scheme?.lowercased() ?? ""),
                  seen.insert(s).inserted else { continue }
            out.append(s)
            if out.count == maxTrackers { break }
        }
        return out
    }
}

/// Reads field values the way the settings page writes them: numbers may arrive as numbers or as
/// the text typed so far.
private struct FieldReader {
    let values: [String: JSONValue]
    init(_ values: [String: JSONValue]) { self.values = values }

    func double(_ name: String) -> Double? {
        switch values[name] {
        case .number(let n): return n.isFinite ? n : nil
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces)).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }

    func int(_ name: String, in range: ClosedRange<Int>) -> Int? {
        guard let d = double(name) else { return nil }
        let n = Int(clamping: Int64(max(min(d.rounded(.towardZero), 9e15), -9e15)))
        return min(max(n, range.lowerBound), range.upperBound)
    }

    func bool(_ name: String) -> Bool? {
        if case .bool(let b) = values[name] { return b }
        return nil
    }

    func string(_ name: String) -> String? {
        if case .string(let s) = values[name] { return s }
        return nil
    }
}
