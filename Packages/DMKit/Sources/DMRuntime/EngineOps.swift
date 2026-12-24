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

/// What the `indium.*` engine reports need from the engine that runs the script.
@MainActor
protocol ScriptTaskOwner: EngineReportOwner {
    /// Whether a report about this task from this runtime still counts (its run was not ended).
    func current(_ taskID: UUID, _ runtime: JSRuntimeHost) -> Bool
    /// The program's own place, for what is about no task (a daemon's).
    var ownSeat: ProgramSeat? { get }
}

/// The folders of an engine's running tasks: read on the script's thread, moved on the main one.
final class FolderTable: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [UUID: URL] = [:]
    private var rules: [UUID: [FirewallRules]] = [:]
    /// The task's own firewall; nil: the task is not running here.
    func set(_ id: UUID, rules: [FirewallRules]?) { lock.withLock { self.rules[id] = rules } }
    func rules(_ id: UUID) -> [FirewallRules]? { lock.withLock { rules[id] } }
    func set(_ id: UUID, _ folder: URL?) { lock.withLock { folders[id] = folder } }
    /// `work` with the task's folder, which does not move meanwhile.
    func use<T>(_ id: UUID, _ work: (URL) throws -> T) throws -> T {
        try lock.withLock {
            guard let folder = folders[id] else { throw JSHostError.typeError("task \(id.uuidString) is not running here") }
            return try work(folder)
        }
    }
    func move(_ id: UUID, _ move: () -> URL?) { lock.withLock { if let folder = move() { folders[id] = folder } } }
}

/// One engine report (`indium.progress`, `files`, `state`, `save`, `setFileName`), read from
/// its arguments. The Linux environment's daemons send the same reports as messages.
package enum EngineReport {
    case progress(EngineProgress)
    case files([EngineFileInfo])
    case state(EngineReportedState)
    case save(JSONValue)
    case setFileName(String)

    package static let names = ["progress", "files", "state", "save", "setFileName"]

    package init(_ name: String, _ args: JSHostValue) throws {
        switch name {
        case "progress":
            self = .progress(EngineProgress(
                receivedBytes: Int64(args["received"]?.doubleValue ?? 0),
                expectedBytes: args["expected"]?.doubleValue.map { Int64($0) },
                downloadRate: args["rate"]?.doubleValue.map { Int64($0) },
                uploadRate: args["uploadRate"]?.doubleValue.map { Int64($0) },
                phase: args["phase"]?.stringValue,
                info: (try? args["info"]?.decode([String: JSONValue].self)) ?? [:]))
        case "files":
            self = .files((args["files"]?.arrayValue ?? []).compactMap { item -> EngineFileInfo? in
                guard let path = item["path"]?.stringValue else { return nil }
                return EngineFileInfo(path: path, size: item["size"]?.doubleValue.map { Int64($0) },
                                      receivedBytes: Int64(item["received"]?.doubleValue ?? 0), ready: EngineFileInfo.ready(try? item["ready"]?.decode(JSONValue.self)),
                                      film: FilmTimes(try? item["film"]?.decode(JSONValue.self)))
            })
        case "state":
            if let failed = args["failed"]?.stringValue {
                self = .state(.failed(failed))
            } else if let message = args["needsUser"]?.stringValue {
                self = .state(.needsUser(message))
            } else if let login = args["needsLogin"] {
                // `true` (or anything not a string) means the plugin's first account.
                let message = args["message"]?.stringValue ?? L("The login has expired. Please sign in again")
                self = .state(.needsLogin(account: login.stringValue, message: message))
            } else {
                switch args["state"]?.stringValue {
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

/// What a task's program does with subtasks: `create`, and `child` for one it made.
package enum SubtaskCall {
    case create(SubtaskOrder)
    case child(UUID, SubtaskAction)

    package static let names = ["create", "child"]

    package init(_ name: String, _ args: JSHostValue) throws {
        do {
            if name == "create" {
                self = .create(try SubtaskOrder(json: try args.decode(JSONValue.self)))
            } else {
                guard let id = args["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                      let action = args["action"]?.stringValue.flatMap(SubtaskAction.init(rawValue:)) else { throw SubtaskError.notYours }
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
                return ["id": .string(id.uuidString), "engine": .string(order.engine ?? handle?.engine.id ?? EngineRef.http.id)]
            case .child(let id, let action):
                try host.engine(taskID, subtask: id, action)
                return .null
            }
        } catch { throw JSHostError.typeError(error.localizedDescription) }
    }
}

/// `indium.ffmpeg` and `indium.ffprobe`, from what a script or a module says.
package enum MediaCall {
    package static func job(_ args: JSHostValue, in folder: URL, policy: NetworkPolicy, transport: any HTTPTransport, cookieJar: (any CookieJar)?, logger: @escaping PluginLogger,
                            progress: @escaping @Sendable (MediaProgressReport) -> Void) throws -> MediaJob {
        guard let tool = args["tool"]?.stringValue.flatMap(MediaJob.Tool.init(rawValue:)), let list = args["args"]?.arrayValue else { throw JSHostError.typeError("ffmpeg expects a list of arguments") }
        let words = try list.map { value -> String in
            guard let text = value.stringValue ?? value.doubleValue.map({ $0.rounded() == $0 && abs($0) < 1e15 ? String(Int64($0)) : String($0) }) else { throw JSHostError.typeError("an argument of ffmpeg must be a string") }
            return text
        }
        var jar: (any CookieJar)?
        if args["credentials"]?.stringValue == TaskRequest.jar {
            guard let cookieJar else { throw JSHostError.typeError("credentials: 'jar' needs permissions.cookies 'managed' or 'read'") }
            jar = cookieJar
        }
        return MediaJob(words, tool: tool, in: folder, policy: policy, transport: transport, cookieJar: jar,
                        log: { line, isError in logger(isError ? .warn : .debug, line) }, progress: progress)
    }
}

/// The engine reports (`indium.progress`, `files`, `state`, `save`), subtasks (`create`)
/// and `indium.fs`, for a runtime that serves one task (an engine area: the task is fixed) or many
/// (a daemon: each call names its task, plan section 5 daemon plugins).
package enum EngineOps {
    /// - task: the task a call is about. Runs on the JS thread.
    /// - folder: does a call's work in the folder `indium.fs` works in. Runs on the JS thread.
    static func install(_ runtime: JSRuntimeHost, area: PluginArea, owner: ScriptTaskOwner,
                        task: @escaping @Sendable (JSHostValue) throws -> UUID,
                        folder: @escaping @Sendable (JSHostValue, (URL) throws -> JSHostValue) throws -> JSHostValue) {
        for name in EngineReport.names {
            runtime.registerSyncOp("indium.\(name)") { [weak owner, weak runtime] args in
                let taskID = try task(args)
                let report = try EngineReport(name, args)
                // Reports run on the JS thread and reach the main actor in order.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let owner, let runtime, owner.current(taskID, runtime) else { return }
                        report.apply(taskID, owner)
                    }
                }
                return .null
            }
        }
        for name in SubtaskCall.names {
            runtime.registerAsyncOp("indium.\(name)") { [weak owner, weak runtime] args, completion in
                let taskID: UUID
                let call: SubtaskCall
                do {
                    taskID = try task(args)
                    call = try SubtaskCall(name, args)
                } catch {
                    completion(.failure(error))
                    return nil
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let owner, let runtime, owner.current(taskID, runtime) else {
                            return completion(.failure(JSHostError.typeError("the task is not running here")))
                        }
                        completion(Result { try call.apply(taskID, owner) })
                    }
                }
                return nil
            }
        }
        ProgramSeat.install(runtime) { [weak owner, weak runtime] args in
            guard let owner, let runtime else { return nil }
            guard let id = try? task(args) else { return owner.ownSeat }
            return owner.current(id, runtime) ? owner.seat(id) : nil
        }
        let configuration = runtime.configuration
        // The app's own work, as long as it takes: the program's time stands still.
        runtime.registerWaitingOp("indium.media") { [weak runtime] args, completion in
            do {
                _ = try task(args)
                guard let media = configuration.media else { throw JSHostError("NotSupportedError", "ffmpeg is not available on this platform") }
                var place: URL?
                _ = try folder(args) { place = $0; return .null }
                var policy = configuration.network
                if let task = args["task"]?.stringValue, let rules = configuration.rulesOfTask?(task) { policy = policy.adding(rules) }
                try? FileManager.default.createDirectory(at: place!, withIntermediateDirectories: true)
                let id = args["id"]?.doubleValue ?? 0
                let job = try MediaCall.job(args, in: place!, policy: policy, transport: configuration.transport, cookieJar: configuration.cookieJar, logger: configuration.logger) { report in
                    runtime?.submit("__indium_media(\(id), \(json(report).jsonString))") { _ in }
                }
                let work = Task {
                    do { completion(.success(.string(String(decoding: try await media.run(job), as: UTF8.self)))) } catch {
                        completion(.failure(error is CancellationError ? error : JSHostError("Error", error.localizedDescription)))
                    }
                }
                return { work.cancel() }
            } catch {
                completion(.failure(error))
                return nil
            }
        }
        runtime.registerSyncOp("indium.fs") { args in
            try folder(args) { try fileOp(args, in: $0.standardizedFileURL) }
        }
    }

    /// One `indium.fs` call.
    private static func fileOp(_ args: JSHostValue, in root: URL) throws -> JSHostValue {
        func resolve(_ path: String) throws -> URL {
            do { return try EngineFolder.url(path, in: root) } catch { throw JSHostError.typeError("path outside the folder: \(path)") }
        }
        let fm = FileManager.default
        switch args["action"]?.stringValue {
        case "write":
            let url = try resolve(args["path"]?.stringValue ?? "")
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data: Data
            if let base64 = args["base64"]?.stringValue {
                guard let decoded = Data(base64Encoded: base64) else { throw JSHostError.typeError("bad base64") }
                data = decoded
            } else {
                data = Data((args["text"]?.stringValue ?? "").utf8)
            }
            if args["append"]?.boolValue == true, let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url)
            }
            return .null
        case "read":
            let url = try resolve(args["path"]?.stringValue ?? "")
            let data: Data
            if let offset = args["offset"]?.doubleValue {
                // A piece of a big file: `length` bytes (at most 16 MB) from `offset`.
                guard let handle = try? FileHandle(forReadingFrom: url) else { return .null }
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(max(0, offset)))
                let length = min(max(0, Int(args["length"]?.doubleValue ?? 0)), 16 << 20)
                data = try handle.read(upToCount: length) ?? Data()
            } else {
                guard let whole = fm.contents(atPath: url.path) else { return .null }
                data = whole
            }
            if args["base64"]?.boolValue == true { return .string(data.base64EncodedString()) }
            return .string(String(decoding: data, as: UTF8.self))
        case "size":
            let url = try resolve(args["path"]?.stringValue ?? "")
            guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return .null }
            return .number(size.doubleValue)
        case "exists":
            return .bool(fm.fileExists(atPath: try resolve(args["path"]?.stringValue ?? "").path))
        case "move":
            let from = try resolve(args["path"]?.stringValue ?? "")
            let to = try resolve(args["to"]?.stringValue ?? "")
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: to)
            try fm.moveItem(at: from, to: to)
            return .null
        case "remove":
            try? fm.removeItem(at: try resolve(args["path"]?.stringValue ?? ""))
            return .null
        case "list":
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return .array([]) }
            var paths: [JSHostValue] = []
            for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                paths.append(.string(String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))))
            }
            return .array(paths)
        default:
            throw JSHostError.typeError("unknown fs action")
        }
    }

    /// `child`: a subtask reports.
    package static func child(_ event: SubtaskEvent) -> [String: JSHostValue] {
        ["type": .string(event.kind.rawValue), "child": json(event.subtask)]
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

    /// The part of `start` that is the same in every environment.
    @MainActor
    package static func start(_ message: EngineStart, _ task: DownloadTask?, _ seat: ProgramSeat?) -> [String: JSHostValue] {
        [
            "task": .string(message.taskID.uuidString),
            "descriptor": json(message.descriptor),
            "saved": message.savedState.flatMap(JSHostValue.init(json:)) ?? .null,
            "children": json(message.subtasks),
            "options": .object(message.pendingOptions.compactMapValues { JSHostValue(json: $0) }),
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
