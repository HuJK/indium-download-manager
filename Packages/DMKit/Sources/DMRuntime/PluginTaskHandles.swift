import DMCore
import Foundation

/// A daemon's task handles (plan section 7, 新任務一律經過使用者): after the user agreed to a task in
/// the new-task window, the daemon that created it may add files to it (a folder task only), read
/// it, pause and resume it, without asking again. Only that daemon, only while it is on and the
/// user has not taken the handle back (`DownloadTask.managedBy`). Adding works with the app in the
/// background: it changes a task, it makes none.
@MainActor
public struct PluginTaskHandles {
    public let coordinator: TaskCoordinator
    /// Whether the plugin is installed and on.
    public var isActive: (String) -> Bool
    /// Throws when the app is in the background (resume starts work the user did not see).
    public var requireForeground: () throws -> Void

    public init(coordinator: TaskCoordinator, isActive: @escaping (String) -> Bool,
                requireForeground: @escaping () throws -> Void = {}) {
        self.coordinator = coordinator
        self.isActive = isActive
        self.requireForeground = requireForeground
    }

    /// Whether the plugin holds the task's handle now.
    public func manages(_ plugin: InstalledPlugin, _ id: UUID) -> Bool {
        plugin.manifest.type == .daemon && isActive(plugin.id) && coordinator.store.task(id)?.managedBy == plugin.id
    }

    /// `handle(id)`, and the handle's `add`, `info`, `pause`, `resume`.
    public func call(_ plugin: InstalledPlugin, action: String, id: UUID, args: JSHostValue) throws -> JSHostValue {
        let valid = manages(plugin, id)
        if action == "handle" {
            return valid ? .object(["id": .string(id.uuidString), "managed": .bool(true)]) : .null
        }
        guard valid, let task = coordinator.store.task(id) else {
            throw JSHostError("MessageError", "這個任務不歸「\(plugin.manifest.name)」管（使用者收回了、任務刪了，或插件停用了）")
        }
        switch action {
        case "info":
            return Self.info(task)
        case "pause":
            coordinator.pause(id)
            return .bool(true)
        case "resume":
            try requireForeground()
            coordinator.resume(id)
            return .bool(true)
        case "add":
            let base = TaskRequest(url: task.source.originURL ?? URL(string: "about:blank")!)
            guard let resolution = try PluginOperations.resolution(from: args["draft"] ?? .null, plugin: plugin, base: base) else {
                return .array([])
            }
            if resolution.resource.files.contains(where: { $0.request.url.scheme == OperationLogicHost.refScheme }) {
                throw JSHostError.typeError("a handle's add takes urls, not refs")
            }
            do {
                return .array(try coordinator.addFiles(resolution.resource.files, to: id).map { .string($0.uuidString) })
            } catch let error as TaskUpdateError {
                throw JSHostError("MessageError", error.localizedDescription)
            }
        default:
            throw JSHostError.typeError("unknown task handle action")
        }
    }

    public static func info(_ task: DownloadTask) -> JSHostValue {
        .object([
            "id": .string(task.id.uuidString), "title": .string(task.title), "state": .string(task.state.rawValue),
            "received": .number(Double(task.receivedBytes)),
            "expected": task.expectedBytes.map { .number(Double($0)) } ?? .null,
            "files": .array(task.entries.map { entry in
                .object(["id": .string(entry.id.uuidString), "name": .string(entry.name), "path": .string(entry.path),
                         "state": .string(entry.state.rawValue), "received": .number(Double(entry.receivedBytes)),
                         "expected": entry.expectedBytes.map { .number(Double($0)) } ?? .null])
            }),
        ])
    }
}
