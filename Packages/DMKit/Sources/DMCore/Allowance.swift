import Foundation

/// How much an edition of the app lets the user download: tasks at once, and tasks that are not done yet.
/// Nil: no limit. The App Store build's depends on what the user bought.
public struct Allowance: Hashable, Sendable {
    public var concurrent: Int?
    /// Counted by `TaskStore.unfinishedCount`, and asked only when a task is made.
    public var tasks: Int?

    public static let unlimited = Allowance(concurrent: nil, tasks: nil)

    public init(concurrent: Int?, tasks: Int?) {
        self.concurrent = concurrent
        self.tasks = tasks
    }

    /// Whether the user may choose this many at once; 0 stands for no limit (`TaskCoordinator.maxConcurrent`).
    public func allows(concurrent wanted: Int) -> Bool {
        guard let concurrent else { return true }
        return wanted > 0 && wanted <= concurrent
    }

    /// What applies when the user chose `wanted`.
    public func concurrent(wanted: Int) -> Int { allows(concurrent: wanted) ? wanted : concurrent ?? 0 }

    public func allows(tasks count: Int) -> Bool { tasks.map { count <= $0 } ?? true }
}

extension TaskStore {
    /// The tasks whose files are not all here yet: running, queued, paused, failed or waiting for the user. What only
    /// seeds is done.
    public var unfinishedCount: Int {
        tasks.filter { $0.entries.contains { ![.completed, .seeding].contains($0.state) } }.count
    }
}
