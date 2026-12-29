import DMCore
@testable import DMRuntime
import DMTestSupport
import DMWasm
import Foundation
import XCTest

/// Samples/indium-plugin-unpack, as it is in the repository: archives are fetched by a subtask and unpacked in the task's
/// folder. (After a change of its source, build it again as its README says.)
@MainActor
final class UnpackSampleTests: XCTestCase {
    override class func setUp() { Engines.chosen }

    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var server: TestHTTPServer!
    private var engine: PluginTaskEngine!
    private let logs = ProgramTests.Lines()
    static let sample = sourceFile(#filePath).appendingPathComponent("../../../../../Samples/indium-plugin-unpack").standardizedFileURL

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("unpack-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.register(HTTPDownloadEngine(store: store, layout: layout, transport: URLSessionTransport.shared))
        let files = root.appendingPathComponent("served")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        server = try TestHTTPServer { request in
            (try? Data(contentsOf: files.appendingPathComponent(String(request.path.dropFirst())))).map { .init(body: $0) } ?? .init(status: 404)
        }
        let folder = root.appendingPathComponent("src/unpack")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["plugin.json", "unpack.wasm", "locales"] {
            try FileManager.default.copyItem(at: Self.sample.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
        let registry = PluginRegistry(layout: layout, builtinDirectory: nil, languages: ["en"]), plugin = try registry.install(from: folder, namespace: "local")
        engine = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store, environment: .wasm) { [logs] in
            PluginScriptContext(plugin: plugin, settings: [:], storage: registry.storage(for: plugin.id), logger: logs.logger)
        }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testATarGzKeepsItsFolder() async throws {
        try pack("bundle.tar.gz", ["bundle/a.txt": "first file\n", "bundle/docs/b.txt": String(repeating: "second ", count: 1000)]) { ["tar", "-czf", $0, "bundle"] }
        let task = try await unpack("bundle.tar.gz")
        XCTAssertEqual(names(task), ["a.txt", "docs/b.txt"])
        XCTAssertEqual([task.folderName, task.title], ["bundle", "bundle"], "the archive's own folder, not one more around it")
        XCTAssertEqual(try text("bundle/a.txt"), "first file\n")
        XCTAssertEqual(try text("bundle/docs/b.txt"), String(repeating: "second ", count: 1000))
    }

    /// More files than an instance of the first interpreter lived through (it had no poll: Go's garbage collection failed).
    func testThousandsOfFiles() async throws {
        try pack("many.zip", Dictionary(uniqueKeysWithValues: (0..<3000).map { ("d\($0 % 50)/\($0).txt", "file \($0)") })) { ["zip", "-qr", $0, "."] }
        let task = try await unpack("many.zip", seconds: 60)
        XCTAssertEqual(task.entries.count, 3000)
        XCTAssertEqual(try text("many/d7/2957.txt"), "file 2957")
    }

    func testOneFileInAGzip() async throws {
        try pack("notes.txt.gz", ["notes.txt": "hello"]) { ["sh", "-c", "gzip -c notes.txt > \($0)"] }
        let task = try await unpack("notes.txt.gz")
        XCTAssertEqual(names(task), ["notes.txt"])
        XCTAssertEqual(try text(try XCTUnwrap(task.entries.first?.savedPath)), "hello")
    }

    func testWhatIsNoArchiveFailsWithItsReason() async throws {
        try pack("bad.zip", ["x": "x"]) { ["sh", "-c", "echo 'not a zip' > \($0)"] }
        let id = try await coordinator.make("\(server.baseURL)/bad.zip")
        try await wait("it fails", 20) { self.store.task(id)?.state == .failed }
        XCTAssertEqual(store.task(id)?.entries.first?.error?.hasPrefix("Unknown kind of archive"), true, store.task(id)?.entries.first?.error ?? "")
    }

    /// It computes without a pause; the pause is heard all the same, and it goes on from the archive it has.
    func testItCanBePausedWhileItUnpacks() async throws {
        let big = root.appendingPathComponent("big")
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        var noise = (0..<(1 << 20)).map { _ in UInt64.random(in: 0...(.max)) }.withUnsafeBytes { Data($0) }
        // Compiled code is through with what cannot be packed before anybody sees it at work, and with the rest too on a quick
        // computer: then there is more of it.
        if Engines.translate { noise = noise.base64EncodedData().prefix(8 << 20) }
        var count = 0, id = UUID()
        for more in [10, 10, 20] {
            for i in count..<(count + more) { try noise.write(to: big.appendingPathComponent("\(i).bin")) }
            count += more
            try run(["tar", "-czf", root.appendingPathComponent("served/big.tar.gz").path, "."], in: big)
            id = try await coordinator.make("\(server.baseURL)/big.tar.gz")
            try await wait("it unpacks", 60) { self.store.liveProgress[id]?.phase == "Unpacking" || [.completed, .failed].contains(self.store.task(id)?.state) }
            if store.task(id)?.state != .completed { break }
            coordinator.delete(id, deleteFiles: true)
        }
        coordinator.pause(id)
        XCTAssertEqual(store.task(id)?.state, .paused)
        coordinator.resume(id)
        try await wait("done", 60) { self.store.task(id)?.state == .completed || self.store.task(id)?.state == .failed }
        XCTAssertEqual(store.task(id)?.state, .completed, store.task(id)?.entries.first?.error ?? "")
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent("big/9.bin")), noise)
    }

    /// The definition a plug-in's repository carries is the one there is.
    func testItsDefinitionIsTheRealOne() throws {
        let real = Self.sample.appendingPathComponent("../../Wasm/wit/indium.wit").standardizedFileURL
        XCTAssertEqual(try Data(contentsOf: Self.sample.appendingPathComponent("wit/indium.wit")), try Data(contentsOf: real), "copy Wasm/wit/indium.wit there, and build it again")
    }

    // MARK: Helpers

    private func pack(_ name: String, _ files: [String: String], _ command: (String) -> [String]) throws {
        let folder = root.appendingPathComponent("pack-\(name)")
        for (path, text) in files {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try run(command(root.appendingPathComponent("served/\(name)").path), in: folder)
    }

    private func run(_ command: [String], in folder: URL) throws {
        let process = Process()
        guard process.set(command[0], Array(command.dropFirst())) else { throw XCTSkip("\(command[0]) is needed") }
        process.currentDirectoryURL = folder
        #if !os(Windows) && !os(Android)
        process.environment = ["PATH": "/usr/bin:/bin", "COPYFILE_DISABLE": "1"]
        #endif
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func unpack(_ name: String, seconds: Double = 30) async throws -> DownloadTask {
        let id = try await coordinator.make("\(server.baseURL)/\(name)")
        try await wait("\(name) is unpacked", seconds) { [.completed, .failed].contains(self.store.task(id)?.state) }
        let task = try XCTUnwrap(store.task(id))
        XCTAssertEqual(task.state, .completed, (task.entries.first?.error ?? "") + logs.all.suffix(5).joined(separator: "\n"))
        return task
    }

    private func names(_ task: DownloadTask) -> Set<String> { Set(task.entries.map { $0.path.isEmpty ? $0.name : "\($0.path)/\($0.name)" }) }
    private func text(_ path: String) throws -> String { try String(contentsOf: layout.downloadsRoot.appendingPathComponent(path), encoding: .utf8) }

    private func wait(_ what: String, _ seconds: Double, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else {
                XCTFail("\(what)\n" + logs.all.suffix(12).joined(separator: "\n"))
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
