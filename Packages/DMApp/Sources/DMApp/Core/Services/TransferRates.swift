import Foundation
import DMCore

/// Speed and time left as the list and the task pages show them (plan section 0), for every engine.
extension AppModel {
    /// Bytes per second a task is getting: its engine's own number, else what `meter` measured.
    func downloadRate(of task: DownloadTask) -> Int64? { store.liveProgress[task.id]?.downloadRate ?? meter.rates[task.id] }
    /// What it gives to others, where its engine says so.
    func uploadRate(of task: DownloadTask) -> Int64? { [.downloading, .seeding].contains(task.state) ? store.liveProgress[task.id]?.uploadRate : nil }

    /// "down 1.2 MB/s, 3 minutes left" for one task or the files of a folder task together; "up 300 KB/s" while
    /// it only seeds; nil when nothing is moving.
    func rateText(_ tasks: [DownloadTask]) -> String? {
        let running = tasks.filter { $0.state == .downloading }
        if running.isEmpty, tasks.contains(where: { $0.state == .seeding }) { return "\u{2191} " + Bytes.rate(Int(tasks.compactMap(uploadRate(of:)).reduce(0, +))) }
        let rates = running.compactMap(downloadRate(of:))
        guard !rates.isEmpty else { return nil }
        let rate = rates.reduce(0, +)
        // How long that takes is known where all of them go by bytes, for what they are at.
        let amounts = tasks.map(\.shownBytes), expected = amounts.compactMap(\.expected), received = amounts.compactMap(\.received)
        let left = expected.count == tasks.count && received.count == tasks.count ? TransferMeter.secondsLeft(received: received.reduce(0, +), expected: expected.reduce(0, +), rate: rate) : nil
        return left.map { L("down \(Bytes.rate(Int(rate))) - \(Self.duration($0)) left") } ?? "\u{2193} " + Bytes.rate(Int(rate))
    }

    /// "45 seconds", "3 minutes", "1 hour 20 minutes", "over 7 days": rounded, since the speed is an estimate.
    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return L("\(max(1, seconds)) sec") }
        let minutes = Int((Double(seconds) / 60).rounded())
        if minutes < 60 { return L("\(minutes) min") }
        if minutes < 24 * 60 {
            let rest = minutes % 60
            return rest == 0 ? L("\(minutes / 60) hr") : L("\(minutes / 60) hr \(rest) min")
        }
        let days = minutes / (24 * 60)
        return days > 7 ? L("more than 7 days") : L("\(days) d")
    }

    /// Once a second while the app is on screen.
    func measureRates(_ on: Bool) {
        rateTicker?.cancel()
        rateTicker = on ? Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.meter.sample(self.store)
                try? await Task.sleep(for: .seconds(1))
            }
        } : nil
    }

    // MARK: The folder each engine was last used with (plan section 0)

    private static let lastDirectoriesKey = "lastDirectories"

    /// Where the new-task window starts for an engine: the folder chosen last time, unless it is gone
    /// or became a task's own, or its disk is not connected: then the top of the app's own space.
    func lastSpot(for engine: String) -> SaveSpot {
        let saved = UserDefaults.standard.dictionary(forKey: Self.lastDirectoriesKey) as? [String: String]
        guard let spot = saved?[engine].map(SaveSpot.init(text:)), store.ownedFolders.owner(of: spot.directory, in: spot.outside) == nil else { return SaveSpot() }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: layout.directory(spot.directory, in: spot.outside).path, isDirectory: &isFolder), isFolder.boolValue else { return SaveSpot() }
        return spot
    }

    func remember(_ spot: SaveSpot, for engine: String) {
        var saved = UserDefaults.standard.dictionary(forKey: Self.lastDirectoriesKey) as? [String: String] ?? [:]
        saved[engine] = spot == SaveSpot() ? nil : spot.text
        UserDefaults.standard.set(saved, forKey: Self.lastDirectoriesKey)
    }
}
