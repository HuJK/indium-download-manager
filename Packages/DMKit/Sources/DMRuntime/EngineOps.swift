import DMCore
import Foundation

/// What an engine's reports need from the engine that runs the plugin's code.
@MainActor
package protocol EngineReportOwner: AnyObject {
    var host: EngineHost? { get }
    /// The task completed, failed or waits for a login: its run ends.
    func end(_ taskID: UUID)
    /// Runs `move`, which may give the task's folder another place (then it returns it), while nothing
    /// the plugin does there is under way.
    func moveFolder(_ taskID: UUID, _ move: () -> URL?)
    /// The task's place at the desk: its pages, what they found, and its questions.
    func seat(_ taskID: UUID) -> ProgramSeat?
}

/// One of the functions of `report`, read from its arguments.
package enum EngineReport {
    case progress(EngineProgress)
    case files([EngineFileInfo])
    case state(EngineReportedState)
    case save(JSONValue)
    case setFileName(String)

    package init(_ name: String, _ args: JSHostValue) throws {
        switch name {
        case "progress":
            let args = args["progress"] ?? .null
            self = .progress(EngineProgress(
                receivedBytes: Int64(args["received"]?.doubleValue ?? 0),
                expectedBytes: args["expected"]?.doubleValue.map { Int64($0) },
                downloadRate: args["rate"]?.doubleValue.map { Int64($0) },
                uploadRate: args["uploadRate"]?.doubleValue.map { Int64($0) },
                phase: args["phase"]?.stringValue,
                info: (try? args["info"]?.decode([String: JSONValue].self)) ?? [:]))
        case "files":
            // They are there under these names: a path that is none is the program's mistake.
            self = .files(try (args["files"]?.arrayValue ?? []).compactMap { item -> EngineFileInfo? in
                guard let path = item["path"]?.stringValue else { return nil }
                do { _ = try EngineFolder.parts(path) } catch { throw JSHostError.typeError("not a path in the task's folder: \(path)") }
                return EngineFileInfo(path: path, size: item["size"]?.doubleValue.map { Int64($0) },
                                      receivedBytes: Int64(item["received"]?.doubleValue ?? 0), ready: EngineFileInfo.ready(try? item["ready"]?.decode(JSONValue.self)),
                                      film: FilmTimes(try? item["film"]?.decode(JSONValue.self)))
            })
        case "state":
            let state = args["state"] ?? .null
            if let failed = state["failed"]?.stringValue {
                self = .state(.failed(failed))
            } else if let message = state["needsUser"]?.stringValue {
                self = .state(.needsUser(message))
            } else if let login = state["needsLogin"] {
                // Without an account it is the plugin's first.
                let message = login["message"]?.stringValue ?? L("The login has expired. Please sign in again")
                self = .state(.needsLogin(account: login["account"]?.stringValue, message: message))
            } else {
                switch state.stringValue {
                case "running": self = .state(.running)
                case "seeding": self = .state(.seeding)
                case "completed": self = .state(.completed)
                default: throw JSHostError.typeError("unknown state")
                }
            }
        case "save":
            self = .save((try? args["value"]?.decode(JSONValue.self)) ?? .null)
        case "setFileName":
            guard let name = args["name"]?.stringValue else { throw JSHostError.typeError("setFileName needs a name") }
            self = .setFileName(name)
        default:
            throw JSHostError.typeError("unknown report \(name)")
        }
    }

    /// Hands the report to the task's host.
    @MainActor
    package func apply(_ taskID: UUID, _ owner: EngineReportOwner) {
        switch self {
        case .progress(let progress): owner.host?.engine(taskID, progress: progress)
        case .files(let files): owner.host?.engine(taskID, files: files)
        case .state(let state):
            switch state {
            // Signing in starts the task again from its saved state.
            case .completed, .failed, .needsLogin: owner.end(taskID)
            default: break
            }
            owner.host?.engine(taskID, state: state)
        case .save(let value): owner.host?.engine(taskID, save: value)
        case .setFileName(let name):
            owner.moveFolder(taskID) { owner.host?.engine(taskID, fileName: name) }
        }
    }

}

/// One of the functions of `subtasks`.
package enum SubtaskCall {
    case create(SubtaskOrder)
    case child(UUID, SubtaskAction)

    package init(_ name: String, _ args: JSHostValue) throws {
        do {
            if name == "create" {
                self = .create(try SubtaskOrder(json: try (args["order"] ?? .null).decode(JSONValue.self)))
            } else {
                guard let id = args["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                      let action = SubtaskAction(rawValue: name) else { throw SubtaskError.notYours }
                self = .child(id, action)
            }
        } catch { throw JSHostError.typeError(error.localizedDescription) }
    }

    /// The new subtask's status; null for the other.
    @MainActor
    package func apply(_ taskID: UUID, _ owner: EngineReportOwner) throws -> JSHostValue {
        guard let host = owner.host else { throw JSHostError.typeError(EngineContractError.unknownTask.localizedDescription) }
        do {
            switch self {
            case .create(var order):
                var handle: (any TaskHandle)?
                if order.files.contains(where: { $0.request.ref != nil }) {
                    guard let seat = owner.seat(taskID) else { throw SubtaskError.noHandles }
                    handle = try seat.fill(&order)
                }
                let id: UUID
                do { id = try host.engine(taskID, create: order, handle: handle) } catch {
                    handle?.release()
                    throw error
                }
                return HandleKind.subtask.handle(id.uuidString, ["engine": .string(order.engine ?? handle?.engine.id ?? EngineRef.http.id), "state": "queued", "received": 0,
                                                                 "files": .array([]), "needsLogin": false])
            case .child(let id, let action):
                try host.engine(taskID, subtask: id, action)
                return .null
            }
        } catch { throw JSHostError.typeError(error.localizedDescription) }
    }
}

/// The app's side of a plug-in's engine, the same for every program: what the methods of `engine` get.
package enum EngineOps {
    /// `engine.child`: a subtask reports.
    package static func child(_ task: UUID, _ event: SubtaskEvent) -> [String: JSHostValue] {
        ["task": .string(task.uuidString), "news": .string(event.kind.rawValue), "child": json(event.subtask)]
    }

    /// `engine.update`.
    @MainActor
    package static func update(_ taskID: UUID, _ message: EngineUpdate, _ task: DownloadTask?) -> [String: JSHostValue] {
        let change: JSHostValue
        switch message {
        case .options(let values): change = ["options": .object(values.compactMapValues { JSHostValue(json: $0) })]
        case .descriptor(let descriptor): change = ["descriptor": json(descriptor)]
        }
        // With the task's files, so a daemon can go on with the longer list (a handle's add).
        return ["task": .string(taskID.uuidString), "change": change, "files": files(of: task)]
    }

    /// `engine.priority`.
    package static func priority(_ task: UUID, _ files: [WantedFile]) -> [String: JSHostValue] {
        ["task": .string(task.uuidString), "files": JSHostValue(json: WantedFile.json(files)) ?? .array([])]
    }

    /// `engine.settings`.
    package static func settings(_ change: SettingsChange) -> [String: JSHostValue] {
        ["settings": .object(change.settings.compactMapValues { JSHostValue(json: $0) }), "changed": .array(change.changed.map { .string($0) })]
    }

    /// `engine.stop`, and what the task becomes.
    package static func reason(_ reason: EngineStopReason) -> JSHostValue {
        switch reason {
        case .pause: "pause"
        case .background: "background"
        case .cancel: "cancel"
        }
    }

    /// The task as it is once its program was told to stop.
    @MainActor
    package static func stopped(_ taskID: UUID, _ reason: EngineStopReason, _ store: TaskStore, _ coordinator: TaskCoordinator?) {
        switch reason {
        case .pause: set(taskID, .paused, store)
        case .background: set(taskID, .needsForeground, store)
        case .cancel(let deleteFiles):
            if let task = store.task(taskID), let coordinator, deleteFiles || task.worksApart {
                try? FileManager.default.removeItem(at: coordinator.folder(for: task))
                if deleteFiles, let root = coordinator.layout?.root(for: task) {
                    for case let saved? in task.entries.map(\.savedPath) { try? FileManager.default.removeItem(at: root.appendingPathComponent(saved)) }
                }
            }
            store.remove(taskID)
        }
    }

    @MainActor
    package static func set(_ taskID: UUID, _ state: TaskState, _ store: TaskStore) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }

    /// Nobody is there to hear how the subtasks go: their bytes are the task's.
    @MainActor
    package static func reportSubtasks(_ taskID: UUID, _ store: TaskStore, _ host: EngineHost?) {
        let totals = TaskTotals(store.subtasks(of: taskID))
        host?.engine(taskID, progress: EngineProgress(receivedBytes: totals.receivedBytes, expectedBytes: totals.expectedBytes))
    }

    /// What `start` says of the task's name: `kind` (file, folder, unknown), and `name`, the one the user
    /// gave, which stays; null: the engine may give one (`setFileName`).
    package static func naming(of task: DownloadTask?) -> [String: JSHostValue] {
        ["kind": .string((task?.kind ?? .unknown).rawValue), "name": task?.chosenName.map { .string($0) } ?? .null]
    }

    /// `engine.start`: all but the folder.
    @MainActor
    package static func start(_ message: EngineStart, _ task: DownloadTask?, _ seat: ProgramSeat?) -> [String: JSHostValue] {
        [
            "task": .string(message.taskID.uuidString),
            "descriptor": json(message.descriptor),
            "saved": message.savedState.flatMap(JSHostValue.init(json:)) ?? .null,
            "children": json(message.subtasks),
            "files": files(of: task),
            "pages": seat?.pages ?? .array([]),
            "priority": JSHostValue(json: WantedFile.json(message.wanted)) ?? .array([]),
            "choose": .bool(message.choose),
            "file": message.file.flatMap { file in seat.map { $0.give(file) } } ?? .null,
        ].merging(naming(of: task)) { $1 }
    }

    /// The task's files as the start message names them: where in the task folder each one goes.
    package static func files(of task: DownloadTask?) -> JSHostValue {
        .array((task?.entries ?? []).map { entry in
            ["name": .string(entry.name), "path": .string(entry.path),
             "size": entry.expectedBytes.map { .number(Double($0)) } ?? .null]
        })
    }

    package static func json<T: Encodable>(_ value: T) -> JSHostValue {
        guard let data = try? JSONEncoder().encode(value), let decoded = try? JSONDecoder().decode(JSHostValue.self, from: data) else {
            return .null
        }
        return decoded
    }
}
