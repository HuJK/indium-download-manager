import Foundation

/// The downloads going on now. For what is shown while the app is not: the Live Activity, and the full edition's Picture
/// in Picture window (docs/architecture-next.md, section 12).
public struct RunningDownloads: Equatable, Sendable {
    /// Newest first: those downloading or about to.
    public let tasks: [DownloadTask]
    /// How many only wait for a free slot.
    public let waiting: Int
    /// The running and the waiting tasks: what became of them is what there is to say at the end.
    public let covered: [UUID]

    /// Nothing runs and nothing is about to.
    public var isEmpty: Bool { tasks.isEmpty && waiting == 0 }

    @MainActor
    public init(_ store: TaskStore) {
        let queue = store.tasks.filter(\.isWaitingInQueue)
        tasks = store.tasks.filter { !$0.isWaitingInQueue && [.queued, .downloading].contains($0.state) }
        waiting = queue.count
        covered = queue.map(\.id) + tasks.map(\.id)
    }
}
