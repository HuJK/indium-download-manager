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
    private let setup: ProgramSetup
    /// Until the scripts are loaded; nil afterwards.
    private var early: [Waiting]? = []
    private var failure: Error?
    /// The events of a task come one after another (a page asks while the program works, so its events do not wait).
    private var last: Task<Void, Never>?
    private var isOver = false

    package init(_ setup: ProgramSetup) {
        self.setup = setup
        let calls = setup.calls
        runtime = PluginScripts.makeRuntime(setup.context, area: setup.area, name: setup.name, timeout: setup.timeout, calls: calls,
                                            connection: setup.connection, folder: setup.isDaemon ? setup.folder : nil)
        EngineFiles.install(runtime, data: setup.isDaemon ? setup.folder : nil, calls: calls)
        Task { [runtime] in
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

/// `indium.fs`: scripts have no files of their own.
enum EngineFiles {
    /// - data: a daemon's own folder; without one it is the task's.
    static func install(_ runtime: JSRuntimeHost, data: URL?, calls: ProgramCalls) {
        runtime.registerSyncOp("fs") { args in
            if let id = args["task"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? calls.task {
                return try calls.places.use(id) { try op(args, in: $0.standardizedFileURL) }
            }
            guard let data else { throw JSHostError.typeError("there is no task yet, and no folder") }
            return try op(args, in: data.standardizedFileURL)
        }
    }

    /// - making: something is to be made there: the name has to be one the disk keeps as it is.
    static func url(_ path: String, in root: URL, making: Bool = false) throws -> URL {
        do { return try EngineFolder.url(path, in: root, making: making) } catch let refusal as FolderAbilities.Refusal {
            throw JSHostError.typeError(refusal.description)
        } catch { throw JSHostError.typeError("path outside the folder: \(path)") }
    }

    private static func op(_ args: JSHostValue, in root: URL) throws -> JSHostValue {
        func resolve(_ path: String, making: Bool = false) throws -> URL { try url(path, in: root, making: making) }
        let fm = FileManager.default
        switch args["action"]?.stringValue {
        case "write":
            let url = try resolve(args["path"]?.stringValue ?? "", making: true)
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
            let to = try resolve(args["to"]?.stringValue ?? "", making: true)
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
}
