import DMCore
import DMLinux
@testable import DMRuntime
import DMTestSupport
import DMWasm
import Foundation
import XCTest

/// The first plug-in of the developer documentation as its pages have it for WASM and for Linux (website/site/examples):
/// built with the very commands the pages give, installed and run. Skipped where the website or the compiler is missing; for
/// Rust, `cargo` with the target wasm32-wasip3 has to be in PATH. (The JavaScript one is in DocumentationExamplesTests.)
@MainActor
final class DocumentationHelloTests: XCTestCase {
    override class func setUp() { Engines.chosen }

    /// INDIUM_DOC_EXAMPLES names the examples of another copy, as for DocumentationExamplesTests.
    private static let site = ProcessInfo.processInfo.environment["INDIUM_DOC_EXAMPLES"].map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        ?? sourceFile(#filePath).appendingPathComponent("../../../../../website/site").standardizedFileURL
    private var root: URL!
    private var folder: URL!
    private let logs = ProgramTests.Lines()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hello-\(UUID().uuidString)")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testWASM() async throws {
        try copy("hello-wasm")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("wit"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.site.appendingPathComponent("../../Wasm/wit/indium.wit").standardizedFileURL, to: folder.appendingPathComponent("wit/indium.wit"))
        try build("wasm.md", "cargo", without: "rustup")
        try await run(.wasm)
    }

    func testLinux() async throws {
        guard LinuxBackend.isAvailable else { throw XCTSkip("no Linux backend on this platform") }
        try copy("hello-linux")
        try build("linux.md", "go")
        try await run(.linux(try LinuxProbe.environment(root)))
    }

    private func copy(_ name: String) throws {
        let example = Self.site.appendingPathComponent("examples/\(name)")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: example.path), "no website folder")
        folder = root.appendingPathComponent("src/\(name)")
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: example, to: folder)
    }

    /// The first commands of the page, all of its block.
    private func build(_ page: String, _ compiler: String, without setup: String? = nil) throws {
        guard try shell("command -v \(compiler)").status == 0 else { throw XCTSkip("no \(compiler)") }
        let text = try String(contentsOf: Self.site.appendingPathComponent("content/docs/\(page)"), encoding: .utf8)
        let block = try XCTUnwrap(text.firstMatch(of: #/(?s)```sh\n(.*?)```/#)).1
        let lines = block.split(separator: "\n").filter { line in setup.map { !line.hasPrefix($0) } ?? true }
        XCTAssertTrue(lines.contains { $0.contains("\(compiler) build") }, "the block that builds is the first one")
        let result = try shell((["set -e"] + lines).joined(separator: "\n"))
        XCTAssertEqual(result.status, 0, result.output)
    }

    private func shell(_ script: String) throws -> (status: Int32, output: String) {
        #if os(Windows)
        throw XCTSkip("the documentation's commands are for a POSIX shell")
        #endif
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = folder
        // Only what is on this computer already.
        process.environment = ProcessInfo.processInfo.environment.merging(["GOPROXY": "off", "GONOSUMDB": "*", "GOFLAGS": "-mod=mod", "CARGO_NET_OFFLINE": "true", "COPYFILE_DISABLE": "1"]) { $1 }
        process.environment?["PATH", default: "/usr/bin:/bin"] += ":/opt/homebrew/bin:/usr/local/go/bin"
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    private func run(_ environment: ProgramEnvironment) async throws {
        let layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        let store = TaskStore(fileURL: layout.tasksFile), coordinator = TaskCoordinator(store: store, layout: layout)
        let registry = PluginRegistry(layout: layout, builtinDirectory: nil), plugin = try registry.install(from: folder, namespace: "local")
        let context: @MainActor () -> PluginScriptContext = { [logs] in
            PluginScriptContext(plugin: plugin, settings: [:], storage: registry.storage(for: plugin.id), logger: logs.logger)
        }
        let engine: any DownloadEngine
        if plugin.manifest.runtime != nil {
            let daemon = PluginDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, dataFolder: registry.stateFile("data", for: plugin.id), environment: environment, context: context)
            daemon.coordinator = coordinator
            engine = daemon
        } else {
            let own = PluginTaskEngine(ref: plugin.engineRef!, area: plugin.manifest.engine!, store: store, environment: environment, context: context)
            own.coordinator = coordinator
            engine = own
        }
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let found = try await coordinator.workOut(EngineOffer(TaskRequest(url: URL(string: "hello://world")!)))
        XCTAssertEqual(found.files.map(\.name), ["world.txt"])
        let id = try await coordinator.make("hello://world"), deadline = Date().addingTimeInterval(30)
        while ![.completed, .failed].contains(store.task(id)?.state), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(store.task(id)?.state, .completed, (store.task(id)?.entries.first?.error ?? "") + logs.all.suffix(8).joined(separator: "\n"))
        XCTAssertEqual(try String(contentsOf: layout.downloadsRoot.appendingPathComponent("world.txt"), encoding: .utf8), "Hello")
    }
}
