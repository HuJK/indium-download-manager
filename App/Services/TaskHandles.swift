import Foundation
import DMCore
import DMRuntime

extension AppModel {
    // MARK: indium.tasks.create (plan section 7, new tasks always go through the user)

    /// Opens the new-task window for what a plugin wants downloaded: one task, a folder for several files.
    /// The user may change it, and cancels with nothing made (null). A daemon plugin gets the handle of
    /// a folder task; everyone else only learns the task's id. In the background nothing new is made.
    func createTask(_ proposal: PluginTaskProposal) async throws -> JSHostValue {
        let plugin = proposal.plugin
        guard plugins.isActive(plugin.id) else { throw UserFacingError(L("\"\(plugin.manifest.name)\" is disabled")) }
        try requireForeground()
        let proposal = try proposal.admitted(by: plugins), files = proposal.files
        var request = NewTaskRequest(source: TaskSource(pluginID: plugin.id, originURL: proposal.origin))
        if !proposal.folder {
            // One file: its name is its own, and the one given is the task's.
            var offer = EngineOffer(files[0].request, options: proposal.options, name: files[0].name.isEmpty ? nil : files[0].name, size: files[0].size)
            if let handle = proposal.handle, proposal.engine != nil || !(handle is HeldResponse) {
                offer.request = handle.request
                var answer = EngineAnswer()
                answer.oneFile = proposal.oneFile
                request.subject = .plan(EnginePlan(handle.engine, offer, answer, handle: handle))
            } else {
                request.subject = .request(offer, held: proposal.handle as? HeldResponse)
                request.engine = proposal.engine
            }
            request.title = proposal.name
            request.oneFile = proposal.oneFile
        } else {
            // Its own list: one engine gets all of it.
            guard case .chosen(let engine) = try coordinator.select(proposal.engine.map(EngineChoice.named) ?? .auto, for: files.map(\.request)) else { throw EngineSelectionError.noEngine }
            let name = proposal.name.flatMap { $0.isEmpty ? nil : $0 } ?? plugin.manifest.name
            request.subject = .plan(EnginePlan(engine, EngineOffer(files[0].request, options: proposal.options), EngineAnswer(name: name, files: files)))
            // Its handle adds files to that engine later.
            if plugin.manifest.type == .daemon { request.managedBy = plugin.id }
        }
        guard let id = await askNewTask(request).first, let task = store.task(id) else { return .null }
        return .object(["id": .string(task.id.uuidString), "managed": .bool(task.managedBy == plugin.id)])
    }

    // MARK: Task handles

    var taskHandles: PluginTaskHandles {
        PluginTaskHandles(coordinator: coordinator, isActive: { [plugins] in plugins.isActive($0) },
                          requireForeground: { [weak self] in try self?.requireForeground() })
    }

    /// The user took the handle back (the task page).
    func releaseHandle(of taskID: UUID) {
        store.update(taskID) { $0.managedBy = nil }
    }
}
