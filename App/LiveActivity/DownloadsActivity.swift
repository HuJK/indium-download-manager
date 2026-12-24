import ActivityKit
import Foundation

/// The Live Activity: how many tasks are running and how far they got (plan section 1.4). Shared by
/// the app, which starts and updates it from the coordinator's progress cache, and the widget
/// extension, which draws it.
struct DownloadsActivityAttributes: ActivityAttributes {
    /// Why nothing is running any more.
    enum Outcome: String, Codable, Hashable {
        case completed, failed, needsUser, needsForeground, paused
    }

    struct ContentState: Codable, Hashable {
        /// Tasks downloading or about to.
        var activeCount: Int
        /// Tasks waiting in the queue.
        var waitingCount: Int
        var receivedBytes: Int64
        /// Nil while any running task's size is unknown.
        var expectedBytes: Int64?
        /// The newest running task (or group); at the end, the one the outcome is about.
        var title: String
        /// Tasks that stop when the app is in the background and no permit is held.
        var needsForegroundCount: Int
        /// Tasks that wait for the user's answer.
        var needsUserCount: Int
        /// Nil while anything runs or waits for its turn.
        var outcome: Outcome?

        var fraction: Double? {
            guard let expectedBytes, expectedBytes > 0 else { return nil }
            return min(1, Double(receivedBytes) / Double(expectedBytes))
        }
    }
}

enum ActivityBytes {
    static func string(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
