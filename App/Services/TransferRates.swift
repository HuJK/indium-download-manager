import Foundation
import DMCore

/// Speed and time left as the list and the task pages show them (plan section 0), for every engine.
extension AppModel {
    /// Bytes per second a task is getting: the torrent engine's own number, else what `meter` measured.
    func downloadRate(of task: DownloadTask) -> Int64? {
        #if HAS_BITTORRENT
        if let stats = torrentEngine?.stats[task.id] { return Int64(stats.downloadRate) }
        #endif
        return meter.rates[task.id]
    }

    /// "↓ 1.2 MB/s・剩 3 分鐘" for one task or the files of a folder task together; "↑ 300 KB/s" while
    /// it only seeds; nil when nothing is moving.
    func rateText(_ tasks: [DownloadTask]) -> String? {
        let running = tasks.filter { $0.state == .downloading }
        #if HAS_BITTORRENT
        if running.isEmpty, tasks.contains(where: { $0.state == .seeding }) {
            let up = tasks.compactMap { torrentEngine?.stats[$0.id]?.uploadRate }.reduce(0, +)
            return "↑ " + Bytes.rate(up)
        }
        #endif
        let rates = running.compactMap(downloadRate(of:))
        guard !rates.isEmpty else { return nil }
        let rate = rates.reduce(0, +)
        let totals = TaskTotals(tasks)
        let left = TransferMeter.secondsLeft(received: totals.receivedBytes, expected: totals.expectedBytes, rate: rate)
        return "↓ " + Bytes.rate(Int(rate)) + (left.map { "・剩 " + Self.duration($0) } ?? "")
    }

    /// "45 秒", "3 分鐘", "1 小時 20 分鐘", "超過 7 天": rounded, since the speed is an estimate.
    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(max(1, seconds)) 秒" }
        let minutes = Int((Double(seconds) / 60).rounded())
        if minutes < 60 { return "\(minutes) 分鐘" }
        if minutes < 24 * 60 {
            let rest = minutes % 60
            return "\(minutes / 60) 小時" + (rest == 0 ? "" : " \(rest) 分鐘")
        }
        let days = minutes / (24 * 60)
        return days > 7 ? "超過 7 天" : "\(days) 天"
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
    /// or became a task's own; nil is the top.
    func lastDirectory(for engine: String) -> String? {
        let saved = UserDefaults.standard.dictionary(forKey: Self.lastDirectoriesKey) as? [String: String]
        guard let folder = saved?[engine], store.ownedFolders.owner(of: folder) == nil else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: layout.directory(folder).path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        return folder
    }

    func rememberDirectory(_ directory: String?, for engine: String) {
        var saved = UserDefaults.standard.dictionary(forKey: Self.lastDirectoriesKey) as? [String: String] ?? [:]
        saved[engine] = directory
        UserDefaults.standard.set(saved, forKey: Self.lastDirectoriesKey)
    }
}
