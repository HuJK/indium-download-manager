import CIndiumWasm
import DMCore
import DMRuntime
import Foundation

extension ProgramEnvironment {
    /// "wasm": a component for WASI 0.3 (Wasm/wit/indium.wit), run by Wasmtime.
    public static let wasm = ProgramEnvironment { WasmProgram($0) }
}

/// A program that is a WebAssembly component (`env: "wasm"`). It has files, connections and HTTP from WASI, held to the
/// app's rules (Wasm/host/src/system.rs), and the functions of the interface.
///
/// - A task's folder is `/task`; a daemon has `/data`, its own, and `/tasks/<id>`.
/// - No symbolic links: the program itself could not leave its folder through one, but the app, which writes and moves
///   files there for it, could be led out.
@MainActor
package final class WasmProgram: Program {
    package typealias Done = @MainActor (Result<JSHostValue, Error>) -> Void
    /// Most memory one instance may have.
    package nonisolated static let memoryLimit = 1 << 30

    private struct Call {
        var id: UInt64
        var method: String
        var params: [String: JSHostValue]
    }

    private var setup: ProgramSetup
    private var instance: WasmInstance?
    private var launching: Task<Void, Never>?
    /// Until the instance is there.
    private var early: [Call] = []
    private let answers = ProgramAnswers()
    private var failure: Error?
    /// Its instance's.
    private var over: Event?
    /// The app ended it.
    private var isOver = false

    package init(_ setup: ProgramSetup) {
        self.setup = setup
        launching = Task { await launch() }
    }

    private func launch() async {
        do {
            let context = setup.context
            guard let entry = setup.area.entry else { throw JSHostError("Error", "the area names no component") }
            let file = try EngineFolder.url(entry, in: context.plugin.directory)
            let module = try await WasmModules.shared.module(file, name: context.plugin.id)
            await setup.previous?.gone()
            setup.previous = nil
            guard !isOver else { return }
            var folders: [String: JSHostValue] = [:]
            if let folder = setup.folder {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                EngineFolder.removeLinks(in: folder)
                folders[setup.isDaemon ? "/data" : "/task"] = Self.place(folder)
            }
            // Nothing is in it: the instance shows the folders of the tasks there, and those of handles.
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent("IndiumWasm/empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            for root in setup.isDaemon ? ["/tasks", "/mnt"] : ["/mnt"] { folders[root] = ["place": .string(empty.path), "readOnly": true] }
            let options: JSHostValue = ["name": .string(context.plugin.id), "folders": .object(folders), "memory": .number(Double(Self.memoryLimit)),
                                        "plain": .bool(!ProgramCalls.takesShortcuts)]
            let instance = WasmInstance(module, options: options, calls: setup.calls)
            instance.returned = { [answers] id, result in answers.settle(id, result) }
            instance.ended = { [weak self] in self?.ended($0) }
            guard instance.start() else { throw JSHostError("Error", "no thread for the component") }
            over = instance.over
            self.instance = instance
            for call in early { instance.call(call.id, call.method, call.params) }
            early = []
        } catch { ended(error.localizedDescription) }
    }

    /// A folder, and what names it takes.
    nonisolated static func place(_ folder: URL, writable: Bool = true) -> JSHostValue {
        let abilities = FolderAbilities(of: folder)
        return ["place": .string(folder.path), "forbidden": .string(abilities.forbidden), "reserved": .bool(abilities.reserved), "readOnly": .bool(!writable)]
    }

    @discardableResult
    package func call(_ method: String, _ params: [String: JSHostValue], patience: TimeInterval?, _ done: @escaping Done) -> @MainActor () -> Void {
        // It exports all of the interface; what it does not care about, it does nothing for.
        if method == "engine.starts" {
            done(.success(.bool(true)))
            return {}
        }
        if let failure {
            done(.failure(failure))
            return {}
        }
        let id = answers.expect(method, patience: patience, done)
        if let instance { instance.call(id, method, params) } else { early.append(Call(id: id, method: method, params: params)) }
        return { [weak self] in
            self?.early.removeAll { $0.id == id }
            self?.answers.settle(id, .failure(CancellationError()))
        }
    }

    package func take(_ task: UUID, folder: URL, rules: [FirewallRules]?) async throws -> [String: JSHostValue] {
        await launching?.value
        if let failure { throw failure }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        EngineFolder.removeLinks(in: folder)
        return ["folder": .string(try await show(Self.place(folder), at: "/tasks/\(task.uuidString)"))]
    }

    package func letGo(_ task: UUID) { instance?.mount(0, "/tasks/\(task.uuidString)", nil) }

    /// The user's folder: nothing in it is touched. (No link leads the program out of it.)
    package func mount(_ id: String, _ folder: URL, writable: Bool) async throws -> String {
        try await show(Self.place(folder, writable: writable), at: "/mnt/" + id)
    }

    package func unmount(_ id: String) { instance?.mount(0, "/mnt/" + id, nil) }

    /// (It is told of them one after the other: an answer to nothing comes after them.)
    package func foldersAreSeen() async { _ = try? await show(nil, at: "") }

    private func show(_ place: JSHostValue?, at path: String) async throws -> String {
        _ = try await withCheckedThrowingContinuation { continuation in
            let id = answers.expect("mount", patience: nil) { continuation.resume(with: $0) }
            if let instance { instance.mount(id, path, place) } else { answers.settle(id, .failure(CancellationError())) }
        }
        return path
    }

    package func gone() async {
        await launching?.value
        await over?.wait()
    }

    package func end(after grace: TimeInterval) {
        guard !isOver else { return }
        isOver = true
        guard grace > 0 else { return finish(CancellationError()) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            finish(CancellationError())
        }
    }

    /// The instance is over by itself, or never began.
    private func ended(_ reason: String?) {
        guard failure == nil else { return }
        // The first line is why; where it was is for the log.
        let error = UserFacingError(reason.map { $0.split(separator: "\n").first.map(String.init) ?? $0 } ?? "the component ended")
        if let reason, reason != error.message { setup.context.logger(.error, reason) }
        // Whoever runs it hears of the end first: then the calls that were under way are no news.
        if !isOver { setup.ended(error) }
        finish(error)
    }

    private func finish(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        instance?.stop()
        instance = nil
        early = []
        answers.fail(error)
    }
}

/// One instance of a component, on a thread of its own.
final class WasmInstance: @unchecked Sendable {
    private let module: WasmModule
    private let options: JSHostValue
    private let calls: ProgramCalls
    private let label: RunLabel
    /// Set before `start`.
    @MainActor var returned: @MainActor (UInt64, Result<JSHostValue, Error>) -> Void = { _, _ in }
    @MainActor var ended: @MainActor (String?) -> Void = { _ in }
    /// Its thread is through.
    let over = Event()

    private let lock = NSLock()
    private var pointer: UnsafeMutableRawPointer?
    /// What the program waits for.
    private var asked: [UInt64: Task<Void, Never>] = [:]

    init(_ module: WasmModule, options: JSHostValue, calls: ProgramCalls) {
        self.module = module
        self.options = options
        self.calls = calls
        label = RunLabel("wasm", plugin: options["name"]?.stringValue, task: calls.task)
    }

    func start() -> Bool {
        func instance(_ context: UnsafeMutableRawPointer?) -> WasmInstance { Unmanaged<WasmInstance>.fromOpaque(context!).takeUnretainedValue() }
        func value(_ bytes: UnsafePointer<UInt8>?, _ length: Int) -> JSHostValue {
            bytes.flatMap { try? JSHostValue.parse(Data(bytes: $0, count: length)) } ?? .null
        }
        let callbacks = indium_wasm_callbacks(
            // Its own until `ended`, after which nothing comes.
            context: Unmanaged.passRetained(self).toOpaque(),
            began: { CrashRecorder.mark(instance($0).label) },
            ask: { instance($0).ask($1, String(cString: $2!), value($3, $4)) },
            cancel: { context, id in instance(context).lock.withLock { instance(context).asked.removeValue(forKey: id) }?.cancel() },
            ask_now: { instance($0).askNow(String(cString: $1!), value($2, $3), $4!) },
            ask_bytes: { context, method, params, length, data, count, ok, answerLength in
                let answer: Data
                do {
                    answer = try instance(context).calls.bytes(String(cString: method!), value(params, length),
                                                               count == 0 ? Data() : Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: data!), count: count, deallocator: .none))
                    ok!.pointee = true
                } catch {
                    answer = Data(JSHostError(telling: error).wire.jsonString.utf8)
                    ok!.pointee = false
                }
                answerLength!.pointee = answer.count
                let copy = malloc(max(answer.count, 1))!
                answer.copyBytes(to: copy.assumingMemoryBound(to: UInt8.self), count: answer.count)
                return copy.assumingMemoryBound(to: UInt8.self)
            },
            returned: { context, id, ok, bytes, length in
                let value = value(bytes, length), instance = instance(context)
                let result: Result<JSHostValue, Error> = ok ? .success(value) : .failure(JSHostError.read(value))
                DispatchQueue.main.async { MainActor.assumeIsolated { instance.returned(id, result) } }
            },
            ended: { context, error in
                let instance = Unmanaged<WasmInstance>.fromOpaque(context!).takeRetainedValue(), text = error.map { String(cString: $0) }
                instance.leaveAll()
                instance.over.happened()
                DispatchQueue.main.async { MainActor.assumeIsolated { instance.ended(text) } }
            })
        return lock.withLock {
            pointer = indium_wasm_start(module.pointer, options.jsonString, callbacks)
            if pointer == nil { Unmanaged.passUnretained(self).release() }
            return pointer != nil
        }
    }

    func call(_ id: UInt64, _ method: String, _ params: [String: JSHostValue]) {
        let data = Data(JSHostValue.object(params).jsonString.utf8)
        lock.withLock {
            guard let pointer else { return }
            data.withUnsafeBytes { indium_wasm_call(pointer, id, method, $0.bindMemory(to: UInt8.self).baseAddress, data.count) }
        }
    }

    /// - Parameter place: nil: nothing is there any more.
    func mount(_ id: UInt64, _ path: String, _ place: JSHostValue?) {
        lock.withLock { if let pointer { indium_wasm_mount(pointer, id, path, place?.jsonString) } }
    }

    func stop() {
        lock.withLock {
            indium_wasm_stop(pointer)
            pointer = nil
        }
        leaveAll()
    }

    private func leaveAll() {
        let left = lock.withLock { () -> [Task<Void, Never>] in
            defer { asked = [:] }
            return Array(asked.values)
        }
        left.forEach { $0.cancel() }
    }

    // MARK: What it asks, on its thread

    private func ask(_ id: UInt64, _ method: String, _ params: JSHostValue) {
        lock.withLock {
            asked[id] = Task { [calls] in
                let result: Result<JSHostValue, Error>
                do {
                    if method == "socket.resolve" {
                        result = .success(.array(try await calls.sockets.resolve(params["name"]?.stringValue ?? "").map { .string($0.description) }))
                    } else { result = .success(try await calls.ask(method, params)) }
                } catch { result = .failure(error) }
                self.answer(id, result)
            }
        }
    }

    private func answer(_ id: UInt64, _ result: Result<JSHostValue, Error>) {
        let ok: Bool, value: JSHostValue
        switch result {
        case .success(let answer): (ok, value) = (true, answer)
        case .failure(let error): (ok, value) = (false, JSHostError(telling: error).wire)
        }
        let data = Data(value.jsonString.utf8)
        lock.withLock {
            guard asked.removeValue(forKey: id) != nil, let pointer else { return }
            data.withUnsafeBytes { indium_wasm_answer(pointer, id, ok, $0.bindMemory(to: UInt8.self).baseAddress, data.count) }
        }
    }

    private func mayUse(_ params: JSHostValue) -> Bool {
        guard let use = params["use"]?.stringValue.flatMap(ProgramSockets.Use.init(rawValue:)), let port = params["port"]?.intValue.flatMap(UInt16.init(exactly:)),
              let address = params["address"]?.stringValue.flatMap({ IPAddress($0) }) else { return false }
        return (try? calls.sockets.allows(use, address, port: port)) == true
    }

    private func askNow(_ method: String, _ params: JSHostValue, _ length: UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<UInt8>? {
        let answer: JSHostValue
        do {
            let value = try method == "socket.allow" ? .bool(mayUse(params)) : calls.now(method, params)
            if value.isNull { return nil }
            answer = ["value": value]
        } catch { answer = ["error": JSHostError(telling: error).wire] }
        let data = Data(answer.jsonString.utf8)
        guard let bytes = malloc(data.count)?.bindMemory(to: UInt8.self, capacity: data.count) else { return nil }
        data.copyBytes(to: bytes, count: data.count)
        length.pointee = data.count
        return bytes
    }
}
