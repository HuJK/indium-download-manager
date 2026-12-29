import Foundation
import Observation

/// Speed and time left of the running tasks, whatever engine they are on: measured from the bytes in
/// the task list, unless the engine reports its own speed (`EngineProgress.downloadRate`).
/// Someone calls `sample` about once a second while the numbers are on screen.
@MainActor
@Observable
public final class TransferMeter {
    /// Bytes per second, for tasks that are downloading and got something lately.
    public private(set) var rates: [UUID: Int64] = [:]
    @ObservationIgnored private var samples: [UUID: [(time: Date, bytes: Int64)]] = [:]
    /// The speed is the average over this long, so it does not jump about.
    @ObservationIgnored private let window: TimeInterval

    public init(window: TimeInterval = 5) { self.window = window }

    public func sample(_ store: TaskStore, now: Date = Date()) {
        var new: [UUID: Int64] = [:]
        var kept: [UUID: [(time: Date, bytes: Int64)]] = [:]
        for task in store.tasks where task.state == .downloading {
            // (Of the stage it is at; one that does not go by bytes has no speed, unless its engine says one.)
            let bytes = task.shownBytes.received ?? 0
            var list = samples[task.id] ?? []
            // Started over, or nobody looked for a while (the app was suspended): measure afresh.
            if let last = list.last, bytes < last.bytes || now.timeIntervalSince(last.time) > window { list = [] }
            list.append((now, bytes))
            // One sample older than the window stays, so the average covers all of it.
            while list.count > 2, now.timeIntervalSince(list[1].time) >= window { list.removeFirst() }
            kept[task.id] = list
            if let reported = store.liveProgress[task.id]?.downloadRate {
                new[task.id] = reported
            } else if task.shownBytes.received != nil, let first = list.first, now.timeIntervalSince(first.time) >= 0.9 {
                new[task.id] = Int64(Double(bytes - first.bytes) / now.timeIntervalSince(first.time))
            }
        }
        samples = kept
        if rates != new { rates = new }
    }

    /// The speed of several tasks together; nil when none of them has one.
    public func rate(_ tasks: [DownloadTask]) -> Int64? {
        let known = tasks.compactMap { rates[$0.id] }
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    /// Seconds left at this speed; nil when the size is unknown or nothing is arriving.
    public static func secondsLeft(received: Int64, expected: Int64?, rate: Int64?) -> Int? {
        guard let expected, let rate, rate > 0, expected > received else { return nil }
        return Int((Double(expected - received) / Double(rate)).rounded(.up))
    }
}
