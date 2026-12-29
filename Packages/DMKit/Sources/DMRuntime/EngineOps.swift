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
    case stages([TaskStage])
    case progress(EngineProgress)
    case fields([String: FieldChange])
    case files([EngineFileInfo])
    case state(EngineReportedState)
    case save(JSONValue)
    case setFileName(String)

    package init(_ name: String, _ args: JSHostValue) throws {
        switch name {
        case "stages":
            self = .stages((args["stages"]?.arrayValue ?? []).compactMap { stage in
                stage["id"]?.stringValue.map { TaskStage(id: $0, title: stage["title"]?.stringValue ?? $0, weight: stage["weight"]?.doubleValue ?? 1) }
            })
        case "fields":
            self = .fields((args["fields"]?.objectValue ?? [:]).mapValues { field in
                FieldChange(value: field["value"].flatMap { value in
                    if case .null = value { return nil }
                    return try? value.decode(JSONValue.self)
                }, state: FieldState(enabled: field["enabled"]?.boolValue, shown: field["shown"]?.boolValue, title: field["title"]?.stringValue))
            })
        case "progress":
            let args = args["progress"] ?? .null
            self = .progress(EngineProgress(
                stage: args["stage"]?.stringValue,
                fraction: args["fraction"]?.doubleValue,
                receivedBytes: args["received"]?.doubleValue.map { Int64($0) },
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
                                      film: FilmTimes(try? item["film"]?.decode(JSONValue.self)), origin: try item["origin"].flatMap(Self.origin))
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
                case "elsewhere": self = .state(.elsewhere)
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

    /// Where a file can be read: an address, or a request, as for a subtask.
    private static func origin(_ value: JSHostValue) throws -> TaskRequest? {
        if case .null = value { return nil }
        do { return try ResolvedFile(json: .object(["request": value.decode(JSONValue.self)])).request } catch { throw JSHostError.typeError(error.localizedDescription) }
    }

    /// Hands the report to the task's host.
    @MainActor
    package func apply(_ taskID: UUID, _ owner: EngineReportOwner) {
        switch self {
        case .stages(let stages): owner.host?.engine(taskID, stages: stages)
        case .fields(let fields): owner.host?.engine(taskID, fields: fields)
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
        case .action(let name): change = ["action": .string(name)]
        case .leftOut(let files): change = ["leftOut": .array(files.map { .string($0) })]
        case .renamed(let from, let to): change = ["renamed": ["from": .string(from), "to": .string(to)]]
        case .again(let files): change = ["again": .array(files.map { .string($0) })]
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

    /// `engine.stop`, and what the task becomes. A task that goes is told with all there is to clear up what it left elsewhere.
    @MainActor
    package static func stop(_ taskID: UUID, _ reason: EngineStopReason, _ task: DownloadTask?) -> [String: JSHostValue] {
        let why: JSHostValue = switch reason {
        case .pause: "pause"
        case .background: "background"
        case .cancel(let deleteFiles):
            ["cancel": ["deleteFiles": .bool(deleteFiles), "descriptor": task.map { json($0.effectiveDescriptor) } ?? .null,
                        "saved": task?.engineState.flatMap(JSHostValue.init(json:)) ?? .null]]
        }
        return ["task": .string(taskID.uuidString), "reason": why]
    }

    /// What an engine that says it can (`handles`) hears of the user's changes to the files; the app does the same to what is there.
    @MainActor
    package static func rename(_ taskID: UUID, _ entryID: UUID, to path: String, _ engine: any DownloadEngine, _ store: TaskStore) -> FileChange {
        guard engine.handles.contains(.rename), let entry = store.task(taskID)?.entries.first(where: { $0.id == entryID }) else { return .refused }
        engine.update(taskID, .renamed(from: entry.innerPath, to: path))
        return .app
    }

    @MainActor
    package static func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>, _ engine: any DownloadEngine, _ store: TaskStore) -> FileChange {
        guard engine.handles.contains(.leaveOut), let task = store.task(taskID) else { return .refused }
        engine.update(taskID, .leftOut(task.entries.filter { entryIDs.contains($0.id) }.map(\.innerPath)))
        return .app
    }

    /// The `start` for a program that is only to hear what the user did to a task that does not run: nil where that is nothing for it.
    @MainActor
    package static func wake(_ taskID: UUID, for message: EngineUpdate, _ store: TaskStore, _ coordinator: TaskCoordinator?) -> EngineStart? {
        guard let coordinator, let task = store.task(taskID) else { return nil }
        switch message {
        case .action where task.isIdle: break
        // One that may go on reads them then.
        case .options where task.state == .completed: break
        default: return nil
        }
        var start = coordinator.startMessage(for: task)
        start.idle = true
        try? FileManager.default.createDirectory(at: start.folder, withIntermediateDirectories: true)
        return start
    }

    /// A working folder that was made for `wake` goes again, unless there is work now.
    @MainActor
    package static func sleeps(_ taskID: UUID, _ store: TaskStore, _ coordinator: TaskCoordinator?) {
        guard let coordinator, let task = store.task(taskID), task.state == .completed, task.worksApart else { return }
        try? FileManager.default.removeItem(at: coordinator.folder(for: task))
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
            "idle": .bool(message.idle),
            "again": .array(message.again.map { .string($0) }),
            "file": message.file.flatMap { file in seat.map { $0.give(file) } }
                ?? (task?.madeOfFile == true ? ProgramSeat.lostFile(task?.entries.lazy.compactMap(\.request.pickedFile).first ?? "") : .null),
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
