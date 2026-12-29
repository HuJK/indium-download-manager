import DMCore
import Foundation

/// A program in JavaScript (`env: "js"`): a QuickJS runtime with `indium.js`, which makes of the interface's functions what a
/// script likes, and back.
@MainActor
package final class ScriptProgram: Program {
    package typealias Done = @MainActor (Result<JSHostValue, Error>) -> Void
    private struct Waiting {
        var script: String
        var patience: TimeInterval
        var done: Done
    }

    private let runtime: JSRuntimeHost
    private var setup: ProgramSetup
    /// Until the scripts are loaded; nil afterwards.
    private var early: [Waiting]? = []
    private var failure: Error?
    /// The events of a task come one after another (a page asks while the program works, so its events do not wait).
    private var last: Task<Void, Never>?
    private var isOver = false
    private let mounts = ScriptMounts()

    package init(_ setup: ProgramSetup) {
        self.setup = setup
        let calls = setup.calls
        runtime = PluginScripts.makeRuntime(setup.context, area: setup.area, name: setup.name, timeout: setup.timeout, calls: calls,
                                            connection: setup.connection, folder: setup.isDaemon ? setup.folder : nil)
        EngineFiles.install(runtime, data: setup.isDaemon ? setup.folder : nil, calls: calls, mounts: mounts)
        Task { [runtime] in
            await setup.previous?.gone()
            self.setup.previous = nil
            do { try await PluginScripts.load(runtime, setup.context, area: setup.area, timeout: setup.timeout) } catch { self.failure = error }
            let queued = self.early ?? []
            self.early = nil
            for item in queued { self.send(item) }
        }
    }

    @discardableResult
    package func call(_ method: String, _ params: [String: JSHostValue], patience: TimeInterval?, _ done: @escaping Done) -> @MainActor () -> Void {
        if method == "daemon.request" { return request(params, patience: patience, done) }
        let script = "__indium_call(\(JSHostValue.string(method).jsonString), \(JSHostValue.object(params).jsonString))"
        guard !setup.isDaemon, method.hasPrefix("engine."), method != "engine.page", method != "engine.stop", method != "engine.settings" else {
            return submit(script, patience, done)
        }
        let previous = last
        var isLeft = false
        let answer: Done = { if !isLeft { done($0) } }
        last = Task {
            await previous?.value
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
                submit(script, patience) {
                    answer($0)
                    next.resume()
                }
            }
        }
        return {
            answer(.failure(CancellationError()))
            isLeft = true
        }
    }

    @discardableResult
    private func submit(_ script: String, _ patience: TimeInterval?, _ done: @escaping Done) -> @MainActor () -> Void {
        var isDone = false
        let once: Done = { result in
            guard !isDone else { return }
            isDone = true
            done(result.mapError(PluginScripts.userFacing))
        }
        let item = Waiting(script: script, patience: patience ?? setup.timeout, done: once)
        if early == nil { send(item) } else { early?.append(item) }
        return { once(.failure(CancellationError())) }
    }

    private func send(_ item: Waiting) {
        if let failure { return item.done(.failure(failure)) }
        runtime.submit(item.script, timeout: item.patience) { result in
            DispatchQueue.main.async { MainActor.assumeIsolated { item.done(result) } }
        }
    }

    /// Without the way over base64.
    private func request(_ params: [String: JSHostValue], patience: TimeInterval?, _ done: @escaping Done) -> @MainActor () -> Void {
        submit("__indium_request(\((params["request"].map(OperationLogicHost.scriptRequest) ?? .null).jsonString))", patience) { result in
            done(Result { try OperationLogicHost.response(from: try result.get()).wire })
        }
    }

    package func take(_ task: UUID, folder: URL, rules: [FirewallRules]?) async throws -> [String: JSHostValue] { [:] }

    /// `indium.fs` knows the way.
    package func mount(_ id: String, _ folder: URL, writable: Bool) async throws -> String {
        mounts.add(id)
        return "/mnt/" + id
    }
    package func unmount(_ id: String) { mounts.remove(id) }

    package func gone() async { await runtime.gone() }

    package func end(after grace: TimeInterval) {
        guard !isOver else { return }
        isOver = true
        guard grace > 0 else { return runtime.close() }
        Task { [runtime] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            runtime.close()
        }
    }
}

/// The handles a script has mounted: read on its thread.
final class ScriptMounts: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []
    func add(_ id: String) { lock.withLock { _ = ids.insert(id) } }
    func remove(_ id: String) { lock.withLock { _ = ids.remove(id) } }
    func contains(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
}

/// `indium.fs`: scripts have no files of their own. Paths are inside the task's folder, or `/mnt/<id>/...` of a handle that is
/// mounted; what may be done there is asked of the handle (`HandleFiles`) each time.
struct EngineFiles {
    let calls: ProgramCalls
    let mounts: ScriptMounts
    /// The task's folder, or a daemon's own; nil: there is no task yet.
    let root: URL?

    /// - data: a daemon's own folder; without one it is the task's.
    static func install(_ runtime: JSRuntimeHost, data: URL?, calls: ProgramCalls, mounts: ScriptMounts) {
        runtime.registerSyncOp("fs") { args in
            if let id = args["task"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? calls.task {
                return try calls.places.use(id) { try EngineFiles(calls: calls, mounts: mounts, root: $0.standardizedFileURL).run(args) }
            }
            return try EngineFiles(calls: calls, mounts: mounts, root: data?.standardizedFileURL).run(args)
        }
    }

    /// - making: something is to be made there: the name has to be one the disk keeps as it is.
    static func url(_ path: String, in root: URL, making: Bool = false) throws -> URL {
        do { return try EngineFolder.url(path, in: root, making: making) } catch let refusal as FolderAbilities.Refusal {
            throw JSHostError.typeError(refusal.description)
        } catch { throw JSHostError.typeError("path outside the folder: \(path)") }
    }

    private func own() throws -> URL {
        guard let root else { throw JSHostError.typeError("there is no task yet, and no folder") }
        return root
    }

    /// - changing: what is there is to be another afterwards.
    private func resolve(_ path: String?, making: Bool = false, changing: Bool = false) throws -> URL {
        let path = path ?? ""
        guard path.hasPrefix("/mnt/") else { return try Self.url(path, in: own(), making: making) }
        let parts = path.dropFirst(5).split(separator: "/", maxSplits: 1).map(String.init)
        guard let id = parts.first, mounts.contains(id) else { throw JSHostError("NotFoundError", "nothing is mounted at \(path)") }
        let (_, folder) = try calls.files.place(id, writing: making || changing)
        guard parts.count > 1 else {
            if making || changing { throw JSHostError.typeError("the folder itself is the user's: \(path)") }
            return folder.standardizedFileURL
        }
        return try Self.url(parts[1], in: folder.standardizedFileURL, making: making)
    }

    /// Takes away what is there. In a folder of the user's that is a file or an empty folder, as with the functions of its handle; a
    /// program's own folders go with all that is in them.
    private func clear(_ url: URL, _ path: String?) throws {
        let fm = FileManager.default
        if path?.hasPrefix("/mnt/") == true, let inside = try? fm.contentsOfDirectory(atPath: url.path), !inside.isEmpty {
            throw JSHostError("InvalidModificationError", "the folder is not empty")
        }
        try? fm.removeItem(at: url)
    }

    private func run(_ args: JSHostValue) throws -> JSHostValue {
        let fm = FileManager.default, path = args["path"]?.stringValue
        switch args["action"]?.stringValue {
        case "write":
            let url = try resolve(path, making: true)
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
                try handle.settle()
            } else {
                try data.write(quickly: url)
            }
            return .null
        case "read":
            let url = try resolve(path)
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
            let url = try resolve(path)
            guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return .null }
            return .number(size.doubleValue)
        case "exists":
            return .bool(fm.fileExists(atPath: try resolve(path).path))
        case "move":
            let from = try resolve(path, changing: true), to = try resolve(args["to"]?.stringValue, making: true)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard from.path != to.path else { return .null }
            // What is there goes only once there is something for its place.
            guard fm.fileExists(atPath: from.path) else { throw JSHostError("NotFoundError", "there is no \(path ?? "")") }
            try clear(to, args["to"]?.stringValue)
            try from.move(to: to)
            return .null
        case "remove":
            try clear(try resolve(path, changing: true), path)
            return .null
        case "list":
            // All files below, by the paths these functions take.
            let folder = try path.map { try resolve($0) } ?? own(), before = path.map { ($0.hasSuffix("/") ? String($0.dropLast()) : $0) + "/" } ?? ""
            guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return .array([]) }
            // A link on the way to the folder may be followed in the one and not in the other.
            let start = folder.resolvingSymlinksInPath().path.count + 1
            var paths: [JSHostValue] = []
            for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                paths.append(.string(before + String(url.resolvingSymlinksInPath().path.dropFirst(start))))
            }
            return .array(paths)
        default:
            throw JSHostError.typeError("unknown fs action")
        }
    }
}
