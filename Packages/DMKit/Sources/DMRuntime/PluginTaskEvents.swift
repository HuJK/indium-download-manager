import DMCore
import Foundation

/// `indium.on('task', …)`: a plugin hears when one of its tasks (the ones `indium.tasks.mine()` lists,
/// and those it holds the handle of) changes state or is removed. Progress is not an event: a page asks
/// `mine()` for it. Only a runtime that is running hears it; none is started for it.
/// A folder task whose files are on engines of their own is one task here, as it is for the user.
@MainActor
public final class PluginTaskEvents {
    private let store: TaskStore
    private var known: [UUID: PluginTaskSummary] = [:]
    private var owners: [UUID: Set<String>] = [:]
    /// Which row of the list each stored task belongs to: itself, or its folder task.
    private var rows: [UUID: UUID] = [:]
    /// Plugin id, the event's payload.
    private let send: (String, JSHostValue) -> Void

    /// What the store holds already is no news.
    public init(store: TaskStore, send: @escaping (String, JSHostValue) -> Void) {
        self.store = store
        self.send = send
        for task in store.tasks { rows[task.id] = task.groupID ?? task.id }
        for row in Set(rows.values) { note(row) }
    }

    /// After a stored task changed or was removed.
    public func changed(_ id: UUID) {
        guard let row = store.task(id).map({ $0.groupID ?? $0.id }) ?? rows[id] else { return }
        rows[id] = store.task(id) == nil ? nil : row
        let before = known[row]
        guard note(row) else {
            guard var gone = before else { return }
            gone.state = "removed"
            deliver(gone, to: owners[row] ?? [])
            known[row] = nil
            owners[row] = nil
            return
        }
        guard let now = known[row], now.state != before?.state else { return }
        deliver(now, to: owners[row] ?? [])
    }

    /// Reads a row's current summary; false when it is gone.
    @discardableResult
    private func note(_ row: UUID) -> Bool {
        let tasks: [DownloadTask]
        if let task = store.task(row) {
            tasks = [task]
            known[row] = PluginTaskSummary(task)
        } else if let group = store.group(row) {
            tasks = store.tasks(inGroup: row)
            known[row] = PluginTaskSummary(group, tasks)
        } else {
            return false
        }
        owners[row] = Set(tasks.flatMap { [$0.source.pluginID, $0.engine.id, $0.managedBy] }.compactMap { $0 })
        return true
    }

    private func deliver(_ task: PluginTaskSummary, to plugins: Set<String>) {
        for id in plugins.sorted() { send(id, .object(["task": task.value])) }
    }
}

extension PluginTaskSummary {
    public init(_ task: DownloadTask) {
        self.init(id: task.id.uuidString, title: task.title, state: task.state.rawValue, received: task.receivedBytes,
                  expected: task.expectedBytes, engine: task.engine.id)
    }

    /// A folder task whose files are on engines of their own: "mixed" when they differ.
    public init(_ group: TaskGroup, _ tasks: [DownloadTask]) {
        let totals = TaskTotals(tasks)
        self.init(id: group.id.uuidString, title: group.title, state: totals.state.rawValue, received: totals.receivedBytes,
                  expected: totals.expectedBytes, engine: totals.commonEngine?.id ?? "mixed")
    }

    public init(_ item: TaskListItem) {
        switch item {
        case .task(let task): self.init(task)
        case .group(let group, let tasks): self.init(group, tasks)
        }
    }

    /// As plugins see it, in `mine()` and in the `task` event.
    var value: JSHostValue {
        .object(["id": .string(id), "title": .string(title), "state": .string(state),
                 "received": .number(Double(received)), "expected": expected.map { .number(Double($0)) } ?? .null,
                 "engine": .string(engine)])
    }
}
