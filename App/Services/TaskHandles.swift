import Foundation
import DMCore
import DMRuntime

/// What `indium.tasks.create` asks for besides the files: one task for all of them.
struct SingleTaskProposal {
    /// The engine every file goes to; nil: the built-in engine that fits.
    var engine: String?
    /// The daemon plugin that gets the task's handle; nil: the plugin only creates it.
    var managedBy: String?
}

extension AppModel {
    // MARK: indium.tasks.create (plan section 7, 新任務一律經過使用者)

    /// Opens the new-task window for what a plugin wants downloaded: one task, a folder for several files.
    /// The user may change it, and cancels with nothing made (null). A daemon plugin gets the handle of
    /// a folder task; everyone else only learns the task's id. In the background nothing new is made.
    func createTask(_ proposal: PluginTaskProposal) async throws -> JSHostValue {
        let plugin = proposal.plugin
        guard plugins.isActive(plugin.id) else { throw UserFacingError("「\(plugin.manifest.name)」已停用") }
        try requireForeground()
        let source = TaskSource(pluginID: plugin.id, originURL: proposal.origin)
        var resolution = proposal.resolution
        let files = resolution.resource.files
        // One file is called by its own name; the name given is the task's.
        let title = proposal.folder ? nil : resolution.resource.name
        if !proposal.folder { resolution.resource.name = nil }
        if proposal.folder, (resolution.resource.name ?? "").isEmpty { resolution.resource.name = plugin.manifest.name }

        let request: NewTaskRequest
        if proposal.folder, plugin.manifest.type == .daemon {
            // One engine for the whole folder: its handle adds files to that engine later.
            let single = SingleTaskProposal(engine: proposal.engine, managedBy: plugin.id)
            request = NewTaskRequest(source: source, proposal: resolution, single: single)
        } else if !proposal.folder, proposal.engine == nil, resolution.engine(for: 0) == nil,
                  (resolution.options.first ?? nil) == nil, let file = files.first {
            // No engine named for the one file: the window's own line, so the user can pick another.
            let line = file.request.url.absoluteString
            request = NewTaskRequest(text: line, prepared: [line: NewTaskLine(file.request, name: file.name.isEmpty ? nil : file.name,
                                                                              size: file.size)], source: source, title: title)
        } else {
            resolution.engines = files.indices.map { resolution.engine(for: $0) ?? proposal.engine }
            request = NewTaskRequest(source: source, proposal: resolution, title: title)
        }
        guard let id = await askNewTask(request).first, let task = store.task(id) else { return .null }
        return .object(["id": .string((task.groupID ?? task.id).uuidString), "managed": .bool(task.managedBy == plugin.id)])
    }

    /// The window's 「下載」 for `tasks.create`: one folder task with the files the user kept.
    @discardableResult
    func addFolderTask(_ resolution: PluginResolution, keep: Set<Int>?, single: SingleTaskProposal,
                       source: TaskSource, placement: TaskPlacement) throws -> UUID {
        let files = resolution.resource.files.enumerated().filter { keep?.contains($0.offset) ?? true }.map(\.element)
        guard !files.isEmpty else { throw UserFacingError("沒有選任何檔案") }
        let requests = files.map(\.request)
        let ref: EngineRef
        if let id = single.engine {
            guard case .chosen(let chosen) = try coordinator.select(.named(id), for: requests) else { throw EngineSelectionError.noEngine }
            ref = chosen
        } else {
            ref = try autoEngine(for: requests)
        }
        var task = DownloadTask.folder(named: resolution.resource.name ?? resolution.plugin.manifest.name, files: files,
                                       engine: ref, source: source)
        task.directory = placement.cleanDirectory
        task.place(name: placement.cleanName, title: placement.cleanTitle)
        // The plugin's own engine may name the folder once it knows (`setFileName`).
        if (resolution.resource.name ?? "").isEmpty, placement.cleanName == nil, ref.taskKind == .unknown { task.folderName = nil }
        task.managedBy = single.managedBy
        addTask(task)
        return task.id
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
