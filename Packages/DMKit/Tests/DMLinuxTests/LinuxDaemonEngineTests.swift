import DMCore
@testable import DMLinux
import DMRuntime
import DMTestSupport
import Foundation
import XCTest

/// Daemon plugins in the Linux environment (plan section 13): the sample plugin's container is
/// built from an image and its overlay, takes `add`, runs a task with its own sockets in the
/// task's mounted folder, answers its own pages, and is held to the firewall.
@MainActor
final class LinuxDaemonEngineTests: XCTestCase {
    /// One backend per process: every test shares its filesystem.
    private static let environmentFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("indium-linux-tests-\(ProcessInfo.processInfo.processIdentifier)")

    private var root: URL!
    private var layout: StorageLayout!
    private var store: TaskStore!
    private var coordinator: TaskCoordinator!
    private var registry: PluginRegistry!
    private let log = Log()

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var all: [String] { lock.withLock { lines } }
        var logger: PluginLogger { { [self] level, line in lock.withLock { lines.append("\(level.rawValue): \(line)") } } }
    }

    override func setUp() async throws {
        guard LinuxBackend.isAvailable else { throw XCTSkip("no Linux backend on this platform") }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-\(UUID().uuidString)")
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testTheSampleRunsInItsContainerDownloadsInPiecesAndIsHeldToTheFirewall() async throws {
        let payload = Data((0..<3_000_000).map { UInt8(($0 * 7 + $0 / 4096) % 251) })
        let server = try TestHTTPServer { request in
            guard request.path == "/files/big.bin" else { return .init(status: 404) }
            if let range = request.headers["range"], range.hasPrefix("bytes=") {
                let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
                let from = bounds.first.flatMap { $0 } ?? 0
                let to = min((bounds.count > 1 ? bounds[1] : nil) ?? payload.count - 1, payload.count - 1)
                return .init(status: 206, headers: [("Content-Range", "bytes \(from)-\(to)/\(payload.count)"),
                                                    ("Content-Type", "application/octet-stream")],
                             body: payload.subdata(in: from..<(to + 1)))
            }
            return .init(headers: [("Content-Type", "application/octet-stream")], body: payload)
        }

        let plugin = try installSample()
        XCTAssertTrue(PluginOperations.canResolve(plugin.manifest))
        XCTAssertTrue(plugin.manifest.servesPagesFromRuntime)
        let environment = try makeEnvironment()
        let engine = LinuxDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, environment: environment,
                                       stateFolder: registry.stateFile("data", for: plugin.id).deletingLastPathComponent(),
                                       logger: log.logger)
        engine.coordinator = coordinator
        engine.idleTimeout = 600
        coordinator.register(engine, declaration: try XCTUnwrap(EngineDeclaration.plugin(plugin)))
        let operations = PluginOperations(registry: registry, gopeedHost: { _ in nil }, context: { _ in fatalError("no scripts") })
        operations.daemonAdd = { _, request, options in try await engine.add(request, options: options) }

        // add: the daemon looks at the link itself (from inside its container).
        let request = TaskRequest(url: URL(string: "mfetch://127.0.0.1:\(server.port)/files/big.bin")!)
        let resolved: PluginResolution?
        do {
            resolved = try await operations.resolve(request)
        } catch {
            XCTFail(log.all.suffix(30).joined(separator: "\n"))
            throw error
        }
        let resolution = try XCTUnwrap(resolved)
        XCTAssertEqual(resolution.resource.files.map(\.name), ["big.bin"])
        XCTAssertEqual(resolution.resource.files.first?.size, Int64(payload.count))
        XCTAssertEqual(resolution.resource.files.first?.request.url.absoluteString, "http://127.0.0.1:\(server.port)/files/big.bin")

        let batch = try TaskBatch.from(resolution.resource, source: TaskSource(pluginID: plugin.id), fallbackTitle: "x") { file in
            guard case .chosen(let ref) = try self.coordinator.select(.named(plugin.id), for: [file.request]) else {
                throw EngineSelectionError.noEngine
            }
            return ref
        }
        coordinator.add(batch)
        let id = try XCTUnwrap(batch.tasks.first?.id)
        try await waitUntil("download finishes", seconds: 120) {
            self.store.task(id)?.entries.allSatisfy { [.completed, .failed].contains($0.state) } ?? false
        }
        let task = try XCTUnwrap(store.task(id))
        XCTAssertEqual(task.entries.map(\.state), [.completed], log.all.suffix(20).joined(separator: "\n"))
        let saved = try XCTUnwrap(task.entries.first?.savedPath)
        XCTAssertEqual(try Data(contentsOf: layout.downloadsRoot.appendingPathComponent(saved)), payload)
        // Four connections, each a range.
        let ranges = Set(server.requests.compactMap { $0.headers["range"] }.filter { $0 != "bytes=0-0" })
        XCTAssertGreaterThanOrEqual(ranges.count, 4, "\(ranges)")

        // Its page is served by the daemon (ui.serve: runtime).
        let status = await engine.request(PluginHTTPRequest(method: "GET", path: "/api/status", query: nil, headers: [:], body: nil))
        XCTAssertEqual(status.status, 200)
        let json = try JSONSerialization.jsonObject(with: status.body) as? [String: Any]
        XCTAssertTrue((json?["kernel"] as? String)?.contains("ish") ?? false, "\(String(decoding: status.body, as: UTF8.self))")
        XCTAssertEqual((json?["jobs"] as? [[String: Any]])?.first?["state"] as? String, "completed")
        let page = await engine.request(PluginHTTPRequest(method: "GET", path: "/", query: nil, headers: [:], body: nil))
        XCTAssertTrue(String(decoding: page.body, as: UTF8.self).contains("多連線下載"))

        // The firewall: nothing goes to port 5353 unless the rule is lifted (the full build's setting).
        func probe(_ query: String) async throws -> [String: Any] {
            let reply = await engine.request(PluginHTTPRequest(method: "GET", path: "/api/probe", query: query, headers: [:], body: nil))
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        }
        let mdns = try await probe("proto=udp&host=127.0.0.1&port=5353")
        XCTAssertEqual(mdns["ok"] as? Bool, false)
        XCTAssertTrue((mdns["error"] as? String)?.contains("operation not permitted") ?? false, "\(mdns)")
        environment.dropMDNS = false
        let lifted = try await probe("proto=udp&host=127.0.0.1&port=5353")
        environment.dropMDNS = true
        XCTAssertEqual(lifted["ok"] as? Bool, true, "\(lifted)")
        let local = try await probe("proto=tcp&host=127.0.0.1&port=\(server.port)")
        XCTAssertEqual(local["ok"] as? Bool, true, "\(local)")

        engine.shutDown()
        XCTAssertFalse(engine.isRunning)
    }

    /// Nothing to do for a while: the container is closed, and the next line starts it again, several times.
    func testItStartsAgainAfterItWasIdle() async throws {
        let server = try TestHTTPServer { _ in .init(headers: [("Content-Type", "application/octet-stream")], body: Data(count: 1000)) }
        let plugin = try installSample()
        let engine = LinuxDaemonEngine(plugin: plugin, ref: plugin.engineRef!, store: store, environment: try makeEnvironment(),
                                       stateFolder: registry.stateFile("data", for: plugin.id).deletingLastPathComponent(),
                                       logger: log.logger)
        engine.coordinator = coordinator
        engine.idleTimeout = 0.3
        for round in 1...4 {
            let request = TaskRequest(url: URL(string: "mfetch://127.0.0.1:\(server.port)/\(round).bin")!)
            do {
                let resource = try await engine.add(request, options: [:])
                XCTAssertEqual(resource?.resource.files.map(\.name), ["\(round).bin"])
            } catch {
                return XCTFail("round \(round): \(error.localizedDescription)\n" + log.all.suffix(20).joined(separator: "\n"))
            }
            try await waitUntil("closed when idle") { !engine.isRunning }
        }
    }

    func testAnImageMustBePinnedLightAndKnown() throws {
        let catalog = LinuxImageCatalog.builtIn
        XCTAssertEqual(try catalog.image(for: "alpine:3.22.8").size, 3_971_704)
        XCTAssertThrowsError(try catalog.image(for: "alpine"))
        XCTAssertThrowsError(try catalog.image(for: "alpine:latest"))
        XCTAssertThrowsError(try catalog.image(for: "fedora:41"))
        XCTAssertThrowsError(try catalog.image(for: "debian:13"))
    }

    // MARK: Helpers

    /// The sample with its overlay built from source (needs Go).
    private func installSample() throws -> InstalledPlugin {
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Samples/indium-plugin-linux-fetch").standardizedFileURL
        let dir = root.appendingPathComponent("src/linux-fetch")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sample.appendingPathComponent("plugin.json"), to: dir.appendingPathComponent("plugin.json"))
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/bin/bash")
        build.arguments = [sample.appendingPathComponent("build.sh").path, dir.appendingPathComponent("overlay.zip").path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin"
        build.environment = env
        try build.run()
        build.waitUntilExit()
        guard build.terminationStatus == 0 else { throw XCTSkip("the sample's daemon did not build (Go missing?)") }
        return try registry.install(from: dir, namespace: "local")
    }

    /// The sample's daemon is a static executable: a few folders stand in for Alpine, so the test
    /// needs no network. Same name, its own hash.
    private func makeEnvironment() throws -> LinuxEnvironment {
        let base = root.appendingPathComponent("image")
        for dir in ["etc", "root", "tmp", "usr/bin"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try Data("test\n".utf8).write(to: base.appendingPathComponent("etc/alpine-release"))
        let archive = root.appendingPathComponent("image.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", base.path, "."]
        tar.environment = ["COPYFILE_DISABLE": "1"]
        try tar.run()
        tar.waitUntilExit()
        let (size, sha) = try LinuxImageStore.digest(archive)
        return LinuxEnvironment(folder: Self.environmentFolder,
                                catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
    }

    private func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)\n" + log.all.suffix(30).joined(separator: "\n")) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
