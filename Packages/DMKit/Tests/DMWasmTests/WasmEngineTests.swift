import DMCore
@testable import DMRuntime
import DMTestSupport
@testable import DMWasm
import Foundation
import WAT
import XCTest

/// The WASM environment's interpreter back end: the `indium` imports, the engine contract, and (when
/// Go is installed) the sample plugin Samples/indium-plugin-unpack built with GOOS=wasip1.
@MainActor
final class WasmEngineTests: XCTestCase {
    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private var server: TestHTTPServer!
    private let logs = LogLines()

    nonisolated static let payload = Data("binary".utf8)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wasm-engine-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: nil), transport: URLSessionTransport.shared,
                                                    stagingDir: layout.stagingDir)
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        let archive = Self.archive
        server = try TestHTTPServer { request in
            switch request.path {
            case "/data.bin": return .init(body: WasmEngineTests.payload)
            case "/bundle.tar.gz": return .init(body: archive ?? Data())
            default: return .init(status: 404)
            }
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: The imports

    func testAModuleDownloadsThroughATransferAndCompletes() async throws {
        let transfer = #"{"op":"transfer","request":{"url":"\#(server.baseURL)/data.bin"},"file":"data.bin"}"#
        let files = #"{"op":"files","files":[{"path":"data.bin","size":6,"received":6}]}"#
        let id = try await run(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "\(Self.wat(transfer))")
          (data (i32.const 512) "\(Self.wat(files))")
          (data (i32.const 1024) "\(Self.wat(Self.completed))")
          (func (export "_start")
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 0) (i32.const \(transfer.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (block $done
              (loop $wait
                (drop (call $next (i32.const 4096) (i32.const 8192)))
                ;; keys are sorted: {"event":"finished",…
                (br_if $done (i32.eq (i32.load8_u (i32.const 4106)) (i32.const 102)))
                (br $wait)))
            (drop (call $call (i32.const 512) (i32.const \(files.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 1024) (i32.const \(Self.completed.utf8.count)) (i32.const 4096) (i32.const 8192)))))
        """, transfers: true)
        let task = try await finished(id)
        XCTAssertEqual(task.entries.map(\.state), [.completed], task.entries.first?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent("data.bin")), Self.payload)
    }

    func testALongMessageWaitsForABiggerBufferAndAModuleThatEndsEarlyFailsItsTask() async throws {
        let prefix = #"{"op":"save","value":"#
        let id = try await run(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (import "indium" "result" (func $result (param i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 2000) "\(Self.wat(prefix))")
          (func (export "_start")
            (local $len i32)
            ;; 16 bytes is too small for the start message: nothing is copied, its length comes back.
            (local.set $len (call $next (i32.const 2021) (i32.const 16)))
            (drop (call $result (i32.const 2021) (i32.const 30000)))
            (i32.store8 (i32.add (i32.const 2021) (local.get $len)) (i32.const 125))
            ;; save the start message as it came
            (drop (call $call (i32.const 2000) (i32.add (local.get $len) (i32.const 22)) (i32.const 40000) (i32.const 1000)))))
        """)
        let task = try await finished(id)
        XCTAssertEqual(task.engineState?["type"], .string("start"))
        XCTAssertEqual(task.engineState?["task"]?.stringValue, id.uuidString)
        XCTAssertEqual(task.engineState?["descriptor"]?["name"]?.stringValue, "data.bin")
        XCTAssertEqual(task.entries.first?.state, .failed)
        XCTAssertEqual(task.entries.first?.error, "插件的引擎結束了，但任務還沒完成")
    }

    func testABufferOutsideTheMemoryTrapsTheModule() async throws {
        let id = try await run(module: """
        (module
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (func (export "_start")
            (drop (call $call (i32.const 65530) (i32.const 100) (i32.const 0) (i32.const 100)))))
        """)
        let task = try await finished(id)
        XCTAssertEqual(task.entries.first?.state, .failed)
        XCTAssertTrue(task.entries.first?.error?.contains("buffer outside") == true, task.entries.first?.error ?? "")
    }

    func testPausingSendsStopAndTheModuleReturns() async throws {
        let id = try await run(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (memory (export "memory") 1)
          (func (export "_start")
            (block $done
              (loop $wait
                (drop (call $next (i32.const 4096) (i32.const 8192)))
                ;; {"reason":"pause","type":"stop"}
                (br_if $done (i32.eq (i32.load8_u (i32.const 4098)) (i32.const 114)))
                (br $wait)))))
        """)
        try await waitUntil("running") { self.store.task(id)?.entries.first?.state == .downloading }
        coordinator.pause(id)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(store.task(id)?.entries.first?.state, .paused)
    }

    // MARK: The sample plugin (Go, GOOS=wasip1)

    func testTheUnpackSampleExtractsATarGz() async throws {
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Samples/indium-plugin-unpack").standardizedFileURL
        guard let go = Self.which("go"), FileManager.default.fileExists(atPath: sample.appendingPathComponent("main.go").path),
              Self.archive != nil else {
            throw XCTSkip("needs Go and the sample's sources")
        }
        let dir = root.appendingPathComponent("src/unpack")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sample.appendingPathComponent("plugin.json"), to: dir.appendingPathComponent("plugin.json"))
        let build = Process()
        build.executableURL = go
        build.arguments = ["build", "-o", dir.appendingPathComponent("unpack.wasm").path, "."]
        build.currentDirectoryURL = sample
        build.environment = ProcessInfo.processInfo.environment.merging(["GOOS": "wasip1", "GOARCH": "wasm"]) { $1 }
        try build.run()
        build.waitUntilExit()
        XCTAssertEqual(build.terminationStatus, 0)
        let plugin = try registry.install(from: dir, namespace: "local")
        let id = try await add(plugin, url: "\(server.baseURL)/bundle.tar.gz")
        let task = try await finished(id, seconds: 60)
        XCTAssertTrue(task.entries.allSatisfy { $0.state == .completed }, task.entries.compactMap(\.error).joined())
        XCTAssertEqual(Set(task.entries.map { $0.path.isEmpty ? $0.name : "\($0.path)/\($0.name)" }), ["bundle/a.txt", "bundle/docs/b.txt"])
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("bundle/a.txt"), encoding: .utf8), "first file\n")
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("bundle/docs/b.txt"), encoding: .utf8),
                       String(repeating: "second ", count: 1000))
    }

    // MARK: Helpers

    private static let completed = #"{"op":"state","state":"completed"}"#

    /// A .tar.gz with bundle/a.txt and bundle/docs/b.txt, made with the system's tar.
    nonisolated private static let archive: Data? = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wasm-archive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("bundle/docs"), withIntermediateDirectories: true)
            try Data("first file\n".utf8).write(to: dir.appendingPathComponent("bundle/a.txt"))
            try Data(String(repeating: "second ", count: 1000).utf8).write(to: dir.appendingPathComponent("bundle/docs/b.txt"))
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-czf", "out.tar.gz", "bundle"]
            tar.currentDirectoryURL = dir
            tar.environment = ["COPYFILE_DISABLE": "1"]
            try tar.run()
            tar.waitUntilExit()
            return try Data(contentsOf: dir.appendingPathComponent("out.tar.gz"))
        } catch {
            return nil
        }
    }()

    private static func which(_ name: String) -> URL? {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/local/go/bin", "/usr/bin"] {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// A WAT string literal's contents.
    private static func wat(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Installs a plugin whose engine is this module and adds a task for /data.bin.
    private func run(module wat: String, transfers: Bool = false) async throws -> UUID {
        let dir = root.appendingPathComponent("src/wat-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "watdemo", "name": "WAT", "version": "1.0.0", "type": "task",
          "accepts": { "urls": ["*://127.0.0.1/*"] },
          "engine": { "env": "wasm", "entry": "engine.wasm", "permissions": { "transfers": \(transfers) } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data(try wat2wasm(wat)).write(to: dir.appendingPathComponent("engine.wasm"))
        let plugin = try registry.install(from: dir, namespace: "local")
        return try await add(plugin, url: "\(server.baseURL)/data.bin")
    }

    private func add(_ plugin: InstalledPlugin, url: String) async throws -> UUID {
        let engine = WasmEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { [unowned self] in
            PluginScriptContext(plugin: plugin, settings: [:], storage: self.registry.storage(for: plugin.id),
                                logger: { [logs] level, message in logs.append("\(level.rawValue): \(message)") })
        }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { _ in fatalError("no operation logic") })
        let request = TaskRequest(url: URL(string: url)!)
        let resolved = try await operations.resolve(request, using: plugin)
        let resolution = try XCTUnwrap(resolved)
        let batch = try TaskBatch.from(resolution.resource, source: TaskSource(pluginID: plugin.id, originURL: request.url),
                                       fallbackTitle: "x") { _ in plugin.engineRef! }
        coordinator.add(batch)
        return try XCTUnwrap(batch.tasks.first?.id)
    }

    private func finished(_ id: UUID, seconds: Double = 15) async throws -> DownloadTask {
        try await waitUntil("task finishes", seconds: seconds) {
            guard let task = self.store.task(id) else { return true }
            return task.entries.allSatisfy { [.completed, .failed].contains($0.state) }
        }
        return try XCTUnwrap(store.task(id))
    }

    private func waitUntil(_ what: String, seconds: Double = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return XCTFail("timed out: \(what)\n\(logs.all.joined(separator: "\n"))")
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}
