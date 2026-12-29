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
        /// Nil while nothing that runs goes by bytes.
        var receivedBytes: Int64?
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

        /// All of the work, with what comes after the download; nil while nobody knows.
        var fraction: Double?
        /// What the only one that runs is at, where its engine has stages.
        var stage: String?
    }
}

enum ActivityBytes {
    static func string(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
