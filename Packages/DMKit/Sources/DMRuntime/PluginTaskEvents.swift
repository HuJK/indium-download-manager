import DMCore
import Foundation

/// `indium.on('task', ...)`: a plugin hears when one of its tasks (the ones `indium.tasks.mine()` lists,
/// and those it holds the handle of) changes state or is removed. Progress is not an event: a page asks
/// `mine()` for it. Only a runtime that is running hears it; none is started for it.
@MainActor
public final class PluginTaskEvents {
    private let store: TaskStore
    private var known: [UUID: PluginTaskSummary] = [:]
    private var owners: [UUID: Set<String>] = [:]
    /// Plugin id, the event's payload.
    private let send: (String, JSHostValue) -> Void

    /// What the store holds already is no news.
    public init(store: TaskStore, send: @escaping (String, JSHostValue) -> Void) {
        self.store = store
        self.send = send
        for task in store.tasks { note(task) }
    }

    /// After a stored task changed or was removed.
    public func changed(_ id: UUID) {
        // A task's own affair (`indium.engine.onChild`).
        if store.task(id)?.subtask != nil { return }
        let before = known[id]
        guard let task = store.task(id) else {
            guard var gone = before else { return }
            gone.state = "removed"
            deliver(gone, to: owners[id] ?? [])
            (known[id], owners[id]) = (nil, nil)
            return
        }
        note(task)
        guard let now = known[id], now.state != before?.state else { return }
        deliver(now, to: owners[id] ?? [])
    }

    private func note(_ task: DownloadTask) {
        known[task.id] = PluginTaskSummary(task)
        owners[task.id] = Set([task.source.pluginID, task.engine.id, task.managedBy].compactMap { $0 })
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

    /// As plugins see it, in `mine()` and in the `task` event.
    var value: JSHostValue {
        .object(["id": .string(id), "title": .string(title), "state": .string(state),
                 "received": .number(Double(received)), "expected": expected.map { .number(Double($0)) } ?? .null,
                 "engine": .string(engine)])
    }
}
