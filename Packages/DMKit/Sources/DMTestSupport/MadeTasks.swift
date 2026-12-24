import DMCore
import Foundation

extension DownloadTask {
    /// The task a new-task window would make of an engine's list of files.
    @MainActor
    public static func made(of files: [ResolvedFile], named name: String? = nil, engine: EngineRef = .http, source: TaskSource = TaskSource(),
                            placement: TaskPlacement = TaskPlacement()) -> DownloadTask {
        let plan = EnginePlan(engine, EngineOffer(files[0].request), EngineAnswer(name: name, files: files))
        do {
            return try NewTask([(plan, nil)], source: source, placement: placement).task
        } catch { fatalError("\(error)") }
    }
}

extension TaskCoordinator {
    /// What the new-task window does with one line when the user changes nothing: asks the engines, and makes the task.
    @discardableResult
    public func make(_ offer: EngineOffer, with open: OpenOffer = OpenOffer(), source: TaskSource = TaskSource()) async throws -> UUID {
        let plan = try await workOut(offer, with: open)
        var source = source
        if source.pluginID == nil, !plan.engine.id.hasPrefix("builtin/") { source.pluginID = plan.engine.id }
        let new = try NewTask([(plan, nil)], source: source)
        try add(new)
        return new.task.id
    }

    @discardableResult
    public func make(_ address: String, with open: OpenOffer = OpenOffer()) async throws -> UUID {
        try await make(EngineOffer(TaskRequest(url: URL(string: address)!)), with: open)
    }
}
