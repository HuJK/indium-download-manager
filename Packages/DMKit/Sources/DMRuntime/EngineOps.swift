import DMCore
import Foundation

/// What an engine's reports need from the engine that runs the plugin's code.
@MainActor
package protocol EngineReportOwner: AnyObject {
    var host: EngineHost? { get }
    /// The task completed, failed or waits for a login: its run ends.
    func end(_ taskID: UUID)
    func transferStarted(_ taskID: UUID, _ id: UUID)
    func transferCancelled(_ taskID: UUID, _ id: UUID)
    /// Runs `move`, which may give the task's folder another place (then it returns it), while nothing
    /// the plugin does there is under way.
    func moveFolder(_ taskID: UUID, _ move: () -> URL?)
}

/// What the `indium.*` engine reports need from the engine that runs the script.
@MainActor
protocol ScriptTaskOwner: EngineReportOwner {
    /// Whether a report about this task from this runtime still counts (its run was not ended).
    func current(_ taskID: UUID, _ runtime: JSRuntimeHost) -> Bool
}

/// The folders of an engine's running tasks: read on the script's thread, moved on the main one.
final class FolderTable: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [UUID: URL] = [:]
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

/// One engine report (`indium.progress`, `files`, `state`, `save`, `cancelTransfer`, `setFileName`), read from
/// its arguments. The Linux environment's daemons send the same reports as messages.
package enum EngineReport {
    case progress(EngineProgress)
    case files([EngineFileInfo])
    case state(EngineReportedState)
    case save(JSONValue)
    case cancelTransfer(UUID)
    case setFileName(String)

    package static let names = ["progress", "files", "state", "save", "cancelTransfer", "setFileName"]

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
                                      receivedBytes: Int64(item["received"]?.doubleValue ?? 0))
            })
        case "state":
            if let failed = args["failed"]?.stringValue {
                self = .state(.failed(failed))
            } else if let message = args["needsUser"]?.stringValue {
                self = .state(.needsUser(message))
            } else if let login = args["needsLogin"] {
                // `true` (or anything not a string) means the plugin's first account.
                let message = args["message"]?.stringValue ?? "登入已過期，請重新登入"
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
        case "cancelTransfer":
            guard let id = args["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { throw JSHostError.typeError("bad transfer id") }
            self = .cancelTransfer(id)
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
        case .cancelTransfer(let id):
            owner.transferCancelled(taskID, id)
            owner.host?.engine(taskID, cancelTransfer: id)
        case .setFileName(let name):
            owner.moveFolder(taskID) { owner.host?.engine(taskID, fileName: name) }
        }
    }

    /// `transfer`'s arguments: the request and the file it fills.
    package static func transferOrder(_ args: JSHostValue) throws -> TransferOrder {
        let file = args["file"]?.stringValue ?? ""
        if let ref = args["request"]?["ref"]?.stringValue {
            return TransferOrder(request: .ref(ref), file: file)
        }
        guard let r = args["request"], let url = r["url"]?.stringValue.flatMap(URL.init(string:)) else {
            throw JSHostError.typeError("transfer needs a request")
        }
        let headers = (try? r["headers"]?.decode([String: String].self)) ?? [:]
        return TransferOrder(request: .request(TaskRequest(url: url, method: r["method"]?.stringValue ?? "GET", headers: headers,
                                                           body: r["body"]?.stringValue, cookies: r["cookies"]?.stringValue)),
                             file: file)
    }
}

/// The engine reports (`indium.progress`, `files`, `state`, `save`, `transfer`, `cancelTransfer`)
/// and `indium.fs`, for a runtime that serves one task (an engine area: the task is fixed) or many
/// (a daemon: each call names its task, plan section 5 守護進程型).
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
        let allowTransfers = area.permissions.transfers
        runtime.registerAsyncOp("indium.transfer") { [weak owner, weak runtime] args, completion in
            guard allowTransfers else {
                completion(.failure(JSHostError.typeError("this plugin did not declare transfers")))
                return nil
            }
            let taskID: UUID
            let order: TransferOrder
            do {
                taskID = try task(args)
                order = try EngineReport.transferOrder(args)
            } catch {
                completion(.failure(error))
                return nil
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let owner, let runtime, owner.current(taskID, runtime), let host = owner.host else {
                        return completion(.failure(JSHostError.typeError("no transfer service for this task")))
                    }
                    do {
                        let id = try host.engine(taskID, transfer: order)
                        owner.transferStarted(taskID, id)
                        completion(.success(.string(id.uuidString)))
                    } catch {
                        completion(.failure(JSHostError.typeError(error.localizedDescription)))
                    }
                }
            }
            return nil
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

    /// What `start` says of the task's name: `kind` (file, folder, unknown), and `name`, the one the user
    /// gave, which stays; null: the engine may give one (`setFileName`).
    package static func naming(of task: DownloadTask?) -> [String: JSHostValue] {
        ["kind": .string((task?.kind ?? .unknown).rawValue), "name": task?.chosenName.map { .string($0) } ?? .null]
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
