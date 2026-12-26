import DMCore
import Foundation

/// The options of `builtin/webmse`: which part of the video, and whether the ones after it are wanted too.
struct RecordingRange {
    static let from = "from", to = "to", next = "next"

    /// Seconds; nil: the script says, once it knows the video (`Source.settle`).
    var from: Double?
    /// nil: to its end.
    var to: Double?
    /// So long after a video the page may begin the next one; infinite: until the user stops.
    var next = 4.0

    init(_ options: [String: JSONValue]) {
        from = options[Self.from].flatMap(Self.seconds)
        to = options[Self.to].flatMap(Self.seconds)
        if let value = options[Self.next] {
            let text = value.displayString.trimmingCharacters(in: .whitespaces).lowercased()
            if text == "inf" { next = .infinity } else if let seconds = Double(text) { next = seconds < 0 ? .infinity : seconds }
        }
    }

    /// For the page's half.
    var script: String {
        func text(_ value: Double?) -> String { value.map { String($0) } ?? "null" }
        return "{ from: \(text(from)), to: \(text(to)) }"
    }

    /// 90, "90", "1:30" or "1:02:03".
    static func seconds(_ value: JSONValue) -> Double? {
        let parts = value.displayString.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (1...3).contains(parts.count), !parts.contains(where: { $0 == nil || $0! < 0 || !$0!.isFinite }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1! }
    }

    /// What the new-task window shows. Of an ad nothing is filled in: the video after it is another length.
    @MainActor static func fields(_ handle: MediaSourceHandle?) -> [PluginField] {
        var start: Double?
        if let duration = handle?.duration, duration >= 60 { start = duration > 7200 ? max(0, (handle?.position ?? 0) - 600) : 0 }
        return [PluginField(name: from, title: L("From (empty: automatic)"), type: "string", value: .string(start.map { time($0) } ?? "")),
                PluginField(name: to, title: L("To (empty: the end)"), type: "string", value: .string("")),
                PluginField(name: next, title: L("Also download what plays next within (seconds)"), type: "string", value: .string("4"))]
    }

    static func time(_ seconds: Double) -> String {
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(max(0, seconds)).formatted(.time(pattern: pattern))
    }
}
