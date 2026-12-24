import DMCore
import Foundation
import SystemPackage
// `Store.resourceLimiter` is SPI in WasmKit 0.2; the limiter is also how guest memory gets bounds-checked.
@_spi(Fuzzing) import WasmKit
import WasmKitWASI

/// What a module's call to the app failed with: the module gets `{"error": message}`.
struct WasmCallError: Error, LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The app ended the instance: the module's next call to the app traps.
struct WasmStopped: Error, LocalizedError {
    var errorDescription: String? { "stopped by the app" }
}

/// One instance of a plugin's module on a thread of its own (the interpreter back end of plan section
/// 13 "WASM environment"). The app talks to it with messages (`post`); the module answers through the
/// `indium` imports, which `onCall` handles on the instance's thread.
final class WasmInstance: @unchecked Sendable {
    typealias CallHandler = @Sendable (JSONValue) throws -> JSONValue

    let moduleURL: URL
    /// `/task`; nil: there is no task yet.
    let folder: URL?
    let arguments: [String]
    let memoryLimit: Int
    let logger: PluginLogger
    /// Set before `start`.
    var onCall: CallHandler = { _ in .null }
    /// The module returned (its exit code) or trapped. Called on the instance's thread.
    var onExit: @Sendable (Result<UInt32, Error>) -> Void = { _ in }

    /// The app is done with this instance (it finished, failed or was stopped). Main actor only.
    @MainActor var finished = false

    /// Keys sorted, so a module can tell messages apart without parsing JSON.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private let condition = NSCondition()
    private var inbox: [Data] = []
    private var killed = false
    /// A message or answer that did not fit the module's buffer (instance thread only).
    private var pending: Data?

    init(moduleURL: URL, folder: URL?, arguments: [String], memoryLimit: Int, logger: @escaping PluginLogger) {
        self.moduleURL = moduleURL
        self.folder = folder
        self.arguments = arguments
        self.memoryLimit = memoryLimit
        self.logger = logger
    }

    /// Queues a message for the module's `next`.
    func post(_ message: JSONValue) {
        let data = (try? Self.encoder.encode(message)) ?? Data("null".utf8)
        condition.lock()
        inbox.append(data)
        condition.signal()
        condition.unlock()
    }

    /// Ends the instance at its next call to the app (a module busy computing runs on until then).
    func kill() {
        condition.lock()
        killed = true
        condition.broadcast()
        condition.unlock()
    }

    var isKilled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return killed
    }

    func start() {
        let thread = Thread { [self] in
            // What a trap says of itself is no localized description. (Where it was goes into the log.)
            let result = Result { try self.run() }.mapError { error -> Error in
                guard let trap = error as? Trap else { return error }
                let text = String(describing: trap)
                self.logger(.error, "the module trapped: \(text)")
                return WasmCallError(String(text.prefix { $0 != "\n" }.replacingOccurrences(of: "Trap: ", with: "")))
            }
            self.onExit(result)
        }
        thread.name = "wasm \(arguments.first ?? "")"
        thread.stackSize = 16 << 20
        thread.start()
    }

    // MARK: Running

    private func run() throws -> UInt32 {
        let module = try parseWasm(filePath: FilePath(moduleURL.path))
        let output = Pipe()
        let lines = LineSplitter(logger: logger)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { lines.feed(data) }
        }
        let null = try FileDescriptor.open("/dev/null", .readOnly)
        let out = FileDescriptor(rawValue: output.fileHandleForWriting.fileDescriptor)
        defer {
            try? null.close()
            try? output.fileHandleForWriting.close()
            lines.flush()
        }
        if let folder {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            EngineFolder.removeLinks(in: folder)
        }
        let wasi = try WASIBridgeToHost(args: arguments, environment: [:], preopens: folder.map { ["/task": $0.path] } ?? [:],
                                        stdin: null, stdout: out, stderr: out)
        let engine = Engine()
        let store = Store(engine: engine)
        let limiter = MemoryLimiter(limit: memoryLimit)
        store.resourceLimiter = limiter
        var imports = Imports()
        wasi.link(to: &imports, store: store)
        // No symbolic links: the module itself could not leave `/task` through one, but the app, which
        // writes and moves files there for it, could be led out.
        for (name, functions) in wasi.wasiHostModules where functions.functions["path_symlink"] != nil {
            imports.define(module: name, name: "path_symlink", Function(store: store, parameters: Array(repeating: .i32, count: 5), results: [.i32]) { _, _ in
                [.i32(63)] // EPERM
            })
        }
        defineIndium(&imports, store: store, limiter: limiter)
        let instance = try module.instantiate(store: store, imports: imports)
        defer {
            // WASI 0.2 keeps what it opened (the preopened folder, files the module left open) until
            // closed; close them here so instances do not leak descriptors.
            if case .memory(let memory)? = instance.export("memory"),
               let close = wasi.wasiHostModules["wasi_snapshot_preview1"]?.functions["fd_close"] {
                for fd in 3..<256 { _ = try? close.implementation(memory, [.i32(UInt32(fd))]) }
            }
        }
        return try wasi.start(instance)
    }

    /// The `indium` imports (see `WasmEngine`).
    private func defineIndium(_ imports: inout Imports, store: Store, limiter: MemoryLimiter) {
        func memory(_ caller: Caller) throws -> Memory {
            guard case .memory(let memory)? = caller.instance?.export("memory") else {
                throw WasmCallError("the module exports no memory")
            }
            return memory
        }
        /// Copies `data` to the module (or keeps it for `result`); returns its length.
        func deliver(_ data: Data, _ caller: Caller, _ buffer: UInt32, _ capacity: UInt32) throws -> [Value] {
            guard data.count <= Int(capacity) else {
                pending = data
                return [.i32(UInt32(data.count))]
            }
            try write(data, to: try memory(caller), at: buffer, limiter: limiter)
            pending = nil
            return [.i32(UInt32(data.count))]
        }
        imports.define(module: "indium", name: "next", Function(store: store, parameters: [.i32, .i32], results: [.i32]) { [self] caller, args in
            let message = try nextMessage()
            return try deliver(message, caller, args[0].i32, args[1].i32)
        })
        imports.define(module: "indium", name: "poll", Function(store: store, parameters: [.i32, .i32], results: [.i32]) { [self] caller, args in
            guard let message = try waitingMessage() else { return [.i32(0)] }
            return try deliver(message, caller, args[0].i32, args[1].i32)
        })
        imports.define(module: "indium", name: "call", Function(store: store, parameters: [.i32, .i32, .i32, .i32], results: [.i32]) { [self] caller, args in
            if isKilled { throw WasmStopped() }
            let bytes = try read(try memory(caller), at: args[0].i32, count: args[1].i32, limiter: limiter)
            let answer: JSONValue
            do {
                let request = try JSONDecoder().decode(JSONValue.self, from: bytes)
                answer = try onCall(request)
            } catch let error as WasmStopped {
                throw error
            } catch {
                answer = .object(["error": .string(error.localizedDescription)])
            }
            let data = (try? Self.encoder.encode(answer)) ?? Data("null".utf8)
            return try deliver(data, caller, args[2].i32, args[3].i32)
        })
        imports.define(module: "indium", name: "result", Function(store: store, parameters: [.i32, .i32], results: [.i32]) { [self] caller, args in
            guard let data = pending else { return [.i32(0)] }
            return try deliver(data, caller, args[0].i32, args[1].i32)
        })
    }

    /// The next message if one is waiting (`poll`).
    private func waitingMessage() throws -> Data? {
        condition.lock()
        defer { condition.unlock() }
        if killed { throw WasmStopped() }
        return inbox.isEmpty ? nil : inbox.removeFirst()
    }

    private func nextMessage() throws -> Data {
        condition.lock()
        defer { condition.unlock() }
        while inbox.isEmpty && !killed { condition.wait() }
        if killed { throw WasmStopped() }
        return inbox.removeFirst()
    }

    // MARK: Guest memory

    private func read(_ memory: Memory, at offset: UInt32, count: UInt32, limiter: MemoryLimiter) throws -> Data {
        try limiter.check(offset, count)
        return memory.withUnsafeMutableBufferPointer(offset: UInt(offset), count: Int(count)) { Data($0) }
    }

    private func write(_ data: Data, to memory: Memory, at offset: UInt32, limiter: MemoryLimiter) throws {
        try limiter.check(offset, UInt32(data.count))
        memory.withUnsafeMutableBufferPointer(offset: UInt(offset), count: data.count) { buffer in
            data.copyBytes(to: buffer.bindMemory(to: UInt8.self))
        }
    }
}

/// Caps a module's linear memory and remembers how big it is: WasmKit's `Memory` does not check
/// offsets itself. Modules have at most one memory (multi-memory is not enabled).
final class MemoryLimiter: ResourceLimiter, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var size = 0

    init(limit: Int) { self.limit = limit }

    func limitMemoryGrowth(to desired: Int) throws -> Bool {
        guard desired <= limit else { return false }
        lock.withLock { size = max(size, desired) }
        return true
    }

    func limitTableGrowth(to desired: Int) throws -> Bool { desired <= 1 << 20 }

    func check(_ offset: UInt32, _ count: UInt32) throws {
        let end = UInt64(offset) + UInt64(count)
        guard end <= UInt64(lock.withLock { size }) else { throw WasmCallError("buffer outside the module's memory") }
    }
}

/// The module's stdout and stderr, a line at a time, to the plugin's log.
private final class LineSplitter: @unchecked Sendable {
    private let logger: PluginLogger
    private let lock = NSLock()
    private var buffer = Data()

    init(logger: @escaping PluginLogger) { self.logger = logger }

    func feed(_ data: Data) {
        let lines: [String] = lock.withLock {
            buffer.append(data)
            var out: [String] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                out.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
            if buffer.count > 64 << 10 {
                out.append(String(decoding: buffer, as: UTF8.self))
                buffer.removeAll()
            }
            return out
        }
        for line in lines { logger(.info, line) }
    }

    func flush() {
        let rest: Data = lock.withLock {
            defer { buffer.removeAll() }
            return buffer
        }
        if !rest.isEmpty { logger(.info, String(decoding: rest, as: UTF8.self)) }
    }
}
