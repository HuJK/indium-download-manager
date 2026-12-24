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
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared))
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

    func testAModuleDownloadsThroughASubtaskAndCompletes() async throws {
        let create = #"{"op":"create","files":[{"name":"data.bin","request":{"url":"\#(server.baseURL)/data.bin"}}]}"#
        let files = #"{"op":"files","files":[{"path":"data.bin","size":6,"received":6}]}"#
        let id = try await run(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "\(Self.wat(create))")
          (data (i32.const 512) "\(Self.wat(files))")
          (data (i32.const 1024) "\(Self.wat(Self.completed))")
          \(Self.over)
          (func (export "_start")
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 0) (i32.const \(create.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (block $done
              (loop $wait
                (drop (call $next (i32.const 4096) (i32.const 8192)))
                (br_if $done (call $over))
                (br $wait)))
            (drop (call $call (i32.const 512) (i32.const \(files.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 1024) (i32.const \(Self.completed.utf8.count)) (i32.const 4096) (i32.const 8192)))))
        """)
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
        XCTAssertEqual(task.engineState?["languages"], .array(registry.languages.map { .string($0) }))
        XCTAssertEqual(task.engineState?["language"], .null, "the plugin does not say what its texts are in")
        XCTAssertEqual(task.entries.first?.state, .failed)
        XCTAssertEqual(task.entries.first?.error, "The plug-in's engine ended before the task was finished")
    }

    /// `prompt` and `web`: the answer is a message, so `stop` is heard meanwhile.
    func testAModuleAsksTheUser() async throws {
        let ask = #"{"op":"prompt","action":"ask","kind":"form","id":"p","title":"Password","fields":[{"name":"a","title":"A","type":"string"}]}"#
        let prefix = #"{"op":"save","value":"#
        let user = Asked()
        let desk = ProgramDesk(coordinator: coordinator)
        desk.prompter = user
        self.desk = desk
        let id = try await run(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "\(Self.wat(ask))")
          (data (i32.const 1024) "\(Self.wat(Self.completed))")
          (data (i32.const 2000) "\(Self.wat(prefix))")
          (func (export "_start")
            (local $len i32)
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 0) (i32.const \(ask.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (local.set $len (call $next (i32.const 2021) (i32.const 1800)))
            (i32.store8 (i32.add (i32.const 2021) (local.get $len)) (i32.const 125))
            (drop (call $call (i32.const 2000) (i32.add (local.get $len) (i32.const 22)) (i32.const 40000) (i32.const 1000)))
            (drop (call $call (i32.const 1024) (i32.const \(Self.completed.utf8.count)) (i32.const 40000) (i32.const 1000)))))
        """)
        try await waitUntil("asked") { user.questions.count == 1 }
        XCTAssertEqual(store.task(id)?.state, .needsUser)
        user.questions[0].answer(.object(["a": .string("b")]))
        let task = try await finished(id)
        XCTAssertEqual(task.engineState?["type"], .string("answer"))
        XCTAssertEqual(task.engineState?["result"]?["value"]?["a"], .string("b"))
        XCTAssertNotNil(task.engineState?["id"])
    }

    @MainActor private final class Asked: ProgramPrompter {
        var questions: [ProgramQuestion] = []
        nonisolated init() {}
        func show(_ question: ProgramQuestion) { questions.append(question) }
        func hide(_ question: ProgramQuestion) {}
        func remind(_ question: ProgramQuestion) {}
    }
    private var desk: ProgramDesk?

    /// Asked about a file: the module reads three bytes of it by its code, and answers with a file of that name.
    func testAModuleSaysWhatAFileIs() async throws {
        let read = #"{"op":"handle","handle":"f_________","method":"read","offset":2,"length":3}"#, code = read.range(of: "f_")!.lowerBound.utf16Offset(in: read)
        let reply = #"{"op":"reply","id":1,"result":{"name":"L","files":[{"name":"XXXX.txt"},{"name":"b"}]}}"#, name = reply.range(of: "XXXX")!.lowerBound.utf16Offset(in: reply)
        let plugin = try install(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "\(Self.wat(read))")
          (data (i32.const 1024) "\(Self.wat(reply))")
          (func $find (param $word i32) (result i32)
            (local $at i32)
            (local.set $at (i32.const 4096))
            (loop $on
              (if (i32.eq (i32.load (local.get $at)) (local.get $word)) (then (return (local.get $at))))
              (local.set $at (i32.add (local.get $at) (i32.const 1)))
              (br_if $on (i32.lt_u (local.get $at) (i32.const 12000))))
            unreachable)
          (func (export "_start")
            (local $at i32)
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            ;; :"f_ and the eight digits after it
            (local.set $at (i32.add (call $find (i32.const 0x5f66223a)) (i32.const 4)))
            (i64.store (i32.const \(code + 2)) (i64.load (local.get $at)))
            (drop (call $call (i32.const 0) (i32.const \(read.utf8.count)) (i32.const 20000) (i32.const 100)))
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            ;; ult":"
            (local.set $at (i32.add (call $find (i32.const 0x22746c75)) (i32.const 6)))
            (i32.store (i32.const \(1024 + name)) (i32.load (local.get $at)))
            (drop (call $call (i32.const 1024) (i32.const \(reply.utf8.count)) (i32.const 20000) (i32.const 100)))))
        """)
        desk = ProgramDesk(coordinator: coordinator)
        try register(plugin)
        let folder = root.appendingPathComponent("picked"), copy = folder.appendingPathComponent("my.list")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("abcdefg".utf8).write(to: copy)
        XCTAssertEqual(coordinator.engines(for: .picked("my.list"), file: "my.list").map(\.ref), [plugin.engineRef])
        let plan = try await coordinator.workOut(EngineOffer(try PickedFile(copy, engine: plugin.engineRef!)))
        XCTAssertEqual(plan.files.map(\.name), ["\(Data("cde".utf8).base64EncodedString()).txt", "b"])
        XCTAssertEqual(plan.answer.name, "L")
        plan.release()

        // One that never answers, and one that breaks.
        for (body, said) in [("", "ended without an answer"), ("unreachable", "unreachable")] {
            let plugin = try install(module: #"(module (memory (export "memory") 1) (func (export "_start") \#(body)))"#)
            try register(plugin)
            do {
                _ = try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: "\(server.baseURL)/data.bin")!)), with: OpenOffer(engine: plugin.id))
                XCTFail("no answer is no yes")
            } catch { XCTAssertTrue(error.localizedDescription.contains(said), error.localizedDescription) }
        }
    }

    /// The reports are the ones every engine makes.
    func testAModuleReportsAnExpiredLogin() async throws {
        let progress = #"{"op":"progress","received":2,"expected":6,"uploadRate":7}"#, state = #"{"op":"state","needsLogin":"site","message":"Again"}"#
        let id = try await run(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "\(Self.wat(progress))")
          (data (i32.const 512) "\(Self.wat(state))")
          (func (export "_start")
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 0) (i32.const \(progress.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 512) (i32.const \(state.utf8.count)) (i32.const 4096) (i32.const 8192)))))
        """)
        try await waitUntil("the login is asked for") { self.store.task(id)?.needsLogin != nil }
        XCTAssertEqual(store.task(id)?.needsLogin, "site")
        XCTAssertEqual(store.task(id)?.state, .needsUser)
        XCTAssertEqual(store.task(id)?.entries.first?.error, "Again")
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

    func testAModuleHearsWhatIsPlayed() async throws {
        let prefix = #"{"op":"save","value":"#
        let id = try await run(module: """
        (module
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 2000) "\(Self.wat(prefix))")
          (func (export "_start")
            (local $len i32)
            (drop (call $next (i32.const 2021) (i32.const 30000)))
            ;; save the next message as it came
            (local.set $len (call $next (i32.const 2021) (i32.const 30000)))
            (i32.store8 (i32.add (i32.const 2021) (local.get $len)) (i32.const 125))
            (drop (call $call (i32.const 2000) (i32.add (local.get $len) (i32.const 22)) (i32.const 40000) (i32.const 1000)))))
        """)
        try await waitUntil("running") { self.store.task(id)?.entries.first?.state == .downloading }
        coordinator.want([(id, try XCTUnwrap(store.task(id)?.entries.first?.id))])
        let task = try await finished(id)
        XCTAssertEqual(task.engineState?["type"], .string("priority"))
        XCTAssertEqual(task.engineState?["files"], .array([.object(["path": .string("data.bin"), "rank": .number(1), "ranges": .array([.array([.number(0), .number(33_554_432)])]), "times": .array([])])]))
    }

    /// The folder is named while the module runs: `/task` is still the same one for it.
    func testAModuleNamesItsFolder() async throws {
        let name = #"{"op":"setFileName","name":"named"}"#
        let id = try await run(module: """
        (module
          (import "wasi_snapshot_preview1" "path_open" (func $open (param i32 i32 i32 i32 i32 i64 i64 i32 i32) (result i32)))
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "\(Self.wat(name))")
          (data (i32.const 1024) "\(Self.wat(Self.completed))")
          (data (i32.const 2000) "before.txt")
          (data (i32.const 2100) "after.txt")
          (func $make (param $path i32) (param $len i32)
            (if (call $open (i32.const 3) (i32.const 0) (local.get $path) (local.get $len) (i32.const 1) (i64.const 64) (i64.const 0) (i32.const 0) (i32.const 3000))
              (then unreachable)))
          (func (export "_start")
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            (call $make (i32.const 2000) (i32.const 10))
            (drop (call $call (i32.const 0) (i32.const \(name.utf8.count)) (i32.const 4096) (i32.const 8192)))
            ;; the app says something (an option changed) once the folder has moved
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            (call $make (i32.const 2100) (i32.const 9))
            (drop (call $call (i32.const 1024) (i32.const \(Self.completed.utf8.count)) (i32.const 4096) (i32.const 8192)))))
        """) { task in
            task.kind = .folder
            task.folderName = nil
        }
        let folder = layout.downloadsRoot.appendingPathComponent("named")
        try await waitUntil("named") { FileManager.default.fileExists(atPath: folder.appendingPathComponent("before.txt").path) }
        coordinator.update(id, .options(["go": .bool(true)]))
        let task = try await finished(id)
        XCTAssertNil(task.entries.first?.error)
        XCTAssertEqual(task.folderName, "named")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["after.txt", "before.txt"])
    }

    /// A module cannot leave a link in its folder that leads the app out of it: neither the file the app
    /// fetches for it nor the one it says it made may be somewhere else.
    func testNoLinkLeadsTheAppOutOfTheTasksFolder() async throws {
        let others = layout.supportRoot.appendingPathComponent("Others")
        try FileManager.default.createDirectory(at: others, withIntermediateDirectories: true)
        try Data("not yours".utf8).write(to: others.appendingPathComponent("secret.txt"))
        let create = #"{"op":"create","files":[{"name":"planted.bin","path":"out","request":"\#(server.baseURL)/data.bin"}]}"#
        let files = #"{"op":"files","files":[{"path":"out/secret.txt","size":9,"received":9}]}"#
        let target = "../../../Others" // from Staging/tasks/<id>
        let id = try await run(module: """
        (module
          (import "wasi_snapshot_preview1" "path_symlink" (func $symlink (param i32 i32 i32 i32 i32) (result i32)))
          (import "indium" "next" (func $next (param i32 i32) (result i32)))
          (import "indium" "call" (func $call (param i32 i32 i32 i32) (result i32)))
          (memory (export "memory") 1)
          (data (i32.const 0) "\(Self.wat(create))")
          (data (i32.const 512) "\(Self.wat(files))")
          (data (i32.const 1024) "\(Self.wat(Self.completed))")
          \(Self.over)
          (data (i32.const 2000) "\(target)")
          (data (i32.const 3000) "out")
          (func (export "_start")
            (if (i32.ne (call $symlink (i32.const 2000) (i32.const \(target.utf8.count)) (i32.const 3) (i32.const 3000) (i32.const 3)) (i32.const 63))
              (then unreachable))
            (drop (call $next (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 0) (i32.const \(create.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (block $done
              (loop $wait
                (drop (call $next (i32.const 4096) (i32.const 8192)))
                (br_if $done (call $over))
                (br $wait)))
            (drop (call $call (i32.const 512) (i32.const \(files.utf8.count)) (i32.const 4096) (i32.const 8192)))
            (drop (call $call (i32.const 1024) (i32.const \(Self.completed.utf8.count)) (i32.const 4096) (i32.const 8192)))))
        """)
        let task = try await finished(id)
        XCTAssertNil(task.entries.first?.error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: others.path), ["secret.txt"])
        XCTAssertFalse(((try? FileManager.default.subpathsOfDirectory(atPath: layout.downloadsRoot.path)) ?? []).contains { $0.contains("secret") })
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
        try register(plugin)
        let id = try await coordinator.make("\(server.baseURL)/bundle.tar.gz")
        let task = try await finished(id, seconds: 60)
        XCTAssertTrue(task.entries.allSatisfy { $0.state == .completed }, task.entries.compactMap(\.error).joined())
        XCTAssertEqual(Set(task.entries.map { $0.path.isEmpty ? $0.name : "\($0.path)/\($0.name)" }), ["a.txt", "docs/b.txt"])
        XCTAssertEqual(task.kind, .folder, "several files came out")
        XCTAssertEqual([task.folderName, task.title], ["bundle", "bundle"], "the archive's own folder, not one more around it")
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
    /// Whether the message at 4096 says that a subtask is over: `"event":"fi...` or `"event":"fa...`, wherever it is.
    private static let over = """
    (func $over (result i32)
      (local $at i32)
      (loop $next
        (if (i32.and (i32.eq (i32.load (i32.add (i32.const 4096) (local.get $at))) (i32.const 0x6e657665))
                     (i32.and (i32.eq (i32.load8_u (i32.add (i32.const 4100) (local.get $at))) (i32.const 116))
                              (i32.eq (i32.load8_u (i32.add (i32.const 4104) (local.get $at))) (i32.const 102))))
          (then (return (i32.const 1))))
        (local.set $at (i32.add (local.get $at) (i32.const 1)))
        (br_if $next (i32.lt_u (local.get $at) (i32.const 1500))))
      (i32.const 0))
    """

    private static func wat(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func install(module wat: String) throws -> InstalledPlugin {
        let dir = root.appendingPathComponent("src/wat-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        { "id": "watdemo", "name": "WAT", "version": "1.0.0", "type": "task",
          "engine": { "env": "wasm", "entry": "engine.wasm", "accepts": { "urls": ["*://127.0.0.1/*"] }, "parameters": ["url", { "file": ["list"] }], "permissions": { "network": ["127.0.0.1"] } } }
        """.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        try Data(try wat2wasm(wat)).write(to: dir.appendingPathComponent("engine.wasm"))
        return try registry.install(from: dir, namespace: "local")
    }

    /// A task for /data.bin on this module; it is not asked first.
    private func run(module wat: String, _ change: (inout DownloadTask) -> Void = { _ in }) async throws -> UUID {
        let plugin = try install(module: wat)
        try register(plugin)
        var task = DownloadTask.made(of: [ResolvedFile(name: "data.bin", request: TaskRequest(url: URL(string: "\(server.baseURL)/data.bin")!))],
                                     engine: plugin.engineRef!, source: TaskSource(pluginID: plugin.id))
        change(&task)
        coordinator.add(task)
        return task.id
    }

    private func register(_ plugin: InstalledPlugin) throws {
        let engine = WasmEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store) { [unowned self] in
            PluginScriptContext(plugin: plugin, settings: [:], storage: self.registry.storage(for: plugin.id),
                                logger: { [logs] level, message in logs.append("\(level.rawValue): \(message)") })
        }
        engine.coordinator = coordinator
        engine.desk = desk
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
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
