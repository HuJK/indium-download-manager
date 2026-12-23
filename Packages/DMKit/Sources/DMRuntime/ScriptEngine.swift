import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The engine area of a native plugin (`engine.env: "js"`, plan section 5): one QuickJS runtime per
/// running task, speaking the engine contract through `indium.engine` and the `indium.*` reports.
///
/// The three rules of section 5 hold: a runtime may end at any time and is started again with the
/// same descriptor (plus what it saved and how its transfers went); it sees only its task's folder
/// and its area's permissions; and it reports progress itself. A runtime that only waits for its
/// delegated transfers is ended, and started again (onTransfer) when one reports.
@MainActor
public final class ScriptEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    public var timeout: TimeInterval = 60

    private let store: TaskStore
    private let area: PluginArea
    private let context: @MainActor () -> PluginScriptContext
    private var isForeground = true

    private final class Run {
        let runtime: JSRuntimeHost
        var ready: Task<Void, Error>?
        var transfers = Set<UUID>()
        var finished = false
        init(runtime: JSRuntimeHost) { self.runtime = runtime }
    }
    private var runs: [UUID: Run] = [:]
    /// Task folders, read on the JS thread by `indium.fs`.
    private let folders = FolderTable()
    /// Transfers of tasks whose runtime was ended while they ran.
    private var waiting: [UUID: Set<UUID>] = [:]

    public init(ref: EngineRef, area: PluginArea, store: TaskStore, context: @escaping @MainActor () -> PluginScriptContext) {
        self.ref = ref
        self.area = area
        self.store = store
        self.context = context
    }

    package var host: EngineHost? { coordinator }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        guard store.task(message.taskID) != nil else { return }
        guard isForeground else {
            setEntries(message.taskID, .needsForeground)
            return
        }
        host?.engine(message.taskID, state: .running)
        let payload: [String: JSHostValue] = [
            "task": .string(message.taskID.uuidString),
            "descriptor": Self.json(message.descriptor),
            "saved": message.savedState.flatMap(JSHostValue.init(json:)) ?? .null,
            "transfers": Self.json(message.transfers),
            "options": .object(message.pendingOptions.compactMapValues { JSHostValue(json: $0) }),
            "files": EngineOps.files(of: store.task(message.taskID)),
        ]
        dispatch(message.taskID, folder: message.folder, event: "start",
                 .object(payload.merging(EngineOps.naming(of: store.task(message.taskID))) { $1 }))
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID), let coordinator else { return }
        start(coordinator.startMessage(for: task))
    }

    public func pause(_ taskID: UUID) { stop(taskID, reason: .pause, deadline: Date().addingTimeInterval(5)) }

    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        stop(taskID, reason: .cancel(deleteFiles: deleteFiles), deadline: Date().addingTimeInterval(5))
    }

    public func update(_ taskID: UUID, _ message: EngineUpdate) {
        guard let task = store.task(taskID), let coordinator else { return }
        let payload: JSHostValue
        switch message {
        case .options(let values): payload = ["options": .object(values.compactMapValues { JSHostValue(json: $0) })]
        case .descriptor(let descriptor): payload = ["descriptor": Self.json(descriptor)]
        }
        dispatch(taskID, folder: coordinator.folder(for: task), event: "update", payload)
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        let name: String
        switch reason {
        case .pause: name = "pause"
        case .background: name = "background"
        case .cancel: name = "cancel"
        }
        if let run = runs[taskID] {
            // The plugin gets until the deadline to tidy up; then the runtime ends either way.
            let wait = max(0.1, deadline.timeIntervalSinceNow)
            Task { [weak self] in
                _ = try? await run.runtime.evaluate("__indium_dispatch('stop', \(JSHostValue.object(["reason": .string(name)]).jsonString))",
                                                    timeout: wait)
                run.runtime.close()
                _ = self
            }
            runs[taskID] = nil
        }
        for id in waiting.removeValue(forKey: taskID) ?? [] { host?.engine(taskID, cancelTransfer: id) }
        switch reason {
        case .pause: setEntries(taskID, .paused)
        case .background: setEntries(taskID, .needsForeground)
        case .cancel(let deleteFiles):
            if let task = store.task(taskID), let coordinator, deleteFiles || task.worksApart {
                try? FileManager.default.removeItem(at: coordinator.folder(for: task))
                if deleteFiles, let root = coordinator.layout?.downloadsRoot {
                    for case let saved? in task.entries.map(\.savedPath) {
                        try? FileManager.default.removeItem(at: root.appendingPathComponent(saved))
                    }
                }
            }
            store.remove(taskID)
        }
    }

    public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {
        guard let task = store.task(taskID), let coordinator else { return }
        let payload: JSHostValue
        switch event {
        case .progress(let id, let received, let expected):
            payload = ["type": "progress", "id": .string(id.uuidString), "received": .number(Double(received)),
                       "expected": expected.map { .number(Double($0)) } ?? .null]
            // Progress alone does not wake an ended runtime.
            guard runs[taskID] != nil else {
                host?.engine(taskID, progress: EngineProgress(receivedBytes: received, expectedBytes: expected))
                return
            }
        case .finished(let id, let file):
            payload = ["type": "finished", "id": .string(id.uuidString), "file": .string(file)]
            waiting[taskID]?.remove(id)
        case .failed(let id, let file, let message):
            payload = ["type": "failed", "id": .string(id.uuidString), "file": .string(file), "message": .string(message)]
            waiting[taskID]?.remove(id)
        }
        dispatch(taskID, folder: coordinator.folder(for: task), event: "transfer", payload)
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        for id in Array(runs.keys) {
            let transfers = runs[id]?.transfers ?? []
            if !transfers.isEmpty {
                // Only waiting for transfers: end the runtime, keep the transfers going.
                waiting[id, default: []].formUnion(transfers)
                runs.removeValue(forKey: id)?.runtime.close()
            } else {
                stop(id, reason: .background, deadline: Date().addingTimeInterval(2))
            }
        }
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id && runs[task.id] == nil
            && task.entries.contains(where: { $0.state == .needsForeground }) {
            start(task.id)
        }
    }

    public func needsForeground(_ taskID: UUID) -> Bool { runs[taskID] != nil }

    // MARK: Runtime

    private func dispatch(_ taskID: UUID, folder: URL, event: String, _ payload: JSHostValue) {
        let run = runs[taskID] ?? makeRun(taskID, folder: folder)
        let previous = run.ready
        let timeout = self.timeout
        run.ready = Task { [weak self] in
            try await previous?.value
            do {
                _ = try await run.runtime.evaluate("__indium_dispatch(\(JSHostValue.string(event).jsonString), \(payload.jsonString))",
                                                   timeout: timeout)
            } catch {
                guard let self, self.runs[taskID] === run, !run.finished else { return }
                let message = PluginScripts.userFacing(error).localizedDescription
                self.context().logger(.error, "engine \(event) failed: \(message)")
                self.endRun(taskID)
                self.host?.engine(taskID, state: .failed(message))
            }
        }
    }

    private func makeRun(_ taskID: UUID, folder: URL) -> Run {
        let context = context()
        let runtime = PluginScripts.makeRuntime(context, area: area, name: "engine-\(taskID.uuidString.prefix(8))", timeout: timeout)
        let run = Run(runtime: runtime)
        runs[taskID] = run
        installOps(runtime, taskID: taskID, folder: folder, run: run)
        let area = self.area, timeout = self.timeout
        run.ready = Task { try await PluginScripts.load(runtime, context, area: area, timeout: timeout) }
        return run
    }

    private func endRun(_ taskID: UUID) {
        guard let run = runs.removeValue(forKey: taskID) else { return }
        run.finished = true
        run.runtime.close()
    }

    private func installOps(_ runtime: JSRuntimeHost, taskID: UUID, folder: URL, run: Run) {
        folders.set(taskID, folder)
        EngineOps.install(runtime, area: area, owner: self, task: { _ in taskID }, folder: { [folders] _, work in try folders.use(taskID, work) })
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }

    private static func json<T: Encodable>(_ value: T) -> JSHostValue { EngineOps.json(value) }
}

extension ScriptEngine: ScriptTaskOwner {
    func current(_ taskID: UUID, _ runtime: JSRuntimeHost) -> Bool { runs[taskID]?.runtime === runtime }
    package func end(_ taskID: UUID) { endRun(taskID) }
    package func transferStarted(_ taskID: UUID, _ id: UUID) { runs[taskID]?.transfers.insert(id) }
    package func transferCancelled(_ taskID: UUID, _ id: UUID) { runs[taskID]?.transfers.remove(id) }
    package func moveFolder(_ taskID: UUID, _ move: () -> URL?) { folders.move(taskID, move) }
}
