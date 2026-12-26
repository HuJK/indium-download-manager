import DMCore
import Foundation

/// Which tasks the list has, where there is a sidebar. Every task is in one of the last three.
enum TaskFilter: CaseIterable {
    case all, unfinished, waiting, done

    var title: String {
        switch self {
        case .all: L("All")
        case .unfinished: L("Downloading")
        case .waiting: L("Needs You")
        case .done: L("Done")
        }
    }

    var icon: String {
        switch self {
        case .all: "tray.full"
        case .unfinished: "arrow.down.circle"
        case .waiting: "exclamationmark.circle"
        case .done: "checkmark.circle"
        }
    }

    func has(_ task: DownloadTask) -> Bool {
        switch task.state {
        case .queued, .downloading, .paused, .needsForeground: self == .all || self == .unfinished
        case .needsUser, .failed: self == .all || self == .waiting
        case .seeding, .completed: self == .all || self == .done
        }
    }
}
