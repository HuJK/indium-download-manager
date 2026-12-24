import AVFoundation
@testable import DMApple
import DMCore
import DMMedia
import DMRuntime
import DMTestSupport
import XCTest

/// Gopeed blobs with the real FFmpeg, made and saved by the extension's own engine.
/// The platform-neutral parts are in DMKit's GopeedEventTests and PluginFormatTests.
final class GopeedAppleTests: XCTestCase {
    private static let fixtures = TestFixtures.runtime
    private let logs = LogCollector()
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("gopeed-apple-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func makeHost(_ fixture: String, hosts: [String], storage: KeyValueStore = MemoryKeyValueStore(),
                          blobs: GopeedBlobRegistry? = nil, media: (any MediaCore)? = FFmpeg()) throws -> GopeedExtensionHost {
        let directory = Self.fixtures.appendingPathComponent(fixture)
        return GopeedExtensionHost(directory: directory, manifest: try GopeedManifest.load(from: directory),
                                   storage: storage,
                                   network: NetworkPolicy(allowedHosts: hosts.map { HostPattern($0) }),
                                   logger: logs.logger, hostVersion: "0.2.0-test",
                                   transport: StubURLProtocol.transport(), blobs: blobs, media: media)
    }

    private func stubMedia() throws {
        let media = Self.fixtures.appendingPathComponent("media")
        for (name, type) in [("video", "video/mp4"), ("audio", "audio/mp4")] {
            let body = try Data(contentsOf: media.appendingPathComponent("\(name).m4s"))
            StubURLProtocol.stub("https://media.example.test/\(name).m4s",
                                 .init(headers: ["Content-Type": type, "Content-Length": "\(body.count)"], body: body))
        }
    }

    func testBlobsMergeWithAVFoundation() async throws {
        try stubMedia()
        let blobs = GopeedBlobRegistry(directory: tempRoot.appendingPathComponent("blobs"))
        let host = try makeHost("blob-merge", hosts: ["media.example.test"], blobs: blobs)
        let resource = try await host.resolve(TaskRequest(url: URL(string: "https://media.example.test/watch/1")!))
        let files = try XCTUnwrap(resource?.files)
        let merged = try await blobs.open(files[0].request.url)
        try await assertMergedMedia(merged.file, title: "Fixture")
        let factory = try await blobs.open(files[2].request.url)
        try await assertMergedMedia(factory.file, title: nil)
    }

    @MainActor
    func testBlobsFromOnStartAreProducedByTheExtensionsOwnEngine() async throws {
        let setup = try makeSetup()
        let id = try await setup.addPlaylist()
        try await waitUntil { setup.store.task(id)?.entries.allSatisfy { [.completed, .failed].contains($0.state) } ?? false }

        let done = try XCTUnwrap(setup.store.task(id))
        XCTAssertEqual(done.entries.map(\.state), [.completed, .completed, .completed], "\(done.entries.compactMap(\.error))")
        XCTAssertEqual(done.engine, .gopeed)
        XCTAssertEqual(done.entries.compactMap(\.savedPath).sorted(),
                       ["playlist/1. video.mp4", "playlist/2. video.mp4", "playlist/notes.txt"])
        XCTAssertEqual(setup.storage.get("starts:1"), "1", "one onStart per start")
        XCTAssertEqual(setup.storage.get("starts:2"), "1")
        let folder = setup.layout.downloadsRoot.appendingPathComponent("playlist")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
                       ["1. video.mp4", "2. video.mp4", "notes.txt"], "no duplicate files")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("notes.txt"), encoding: .utf8), "notes")
        try await assertMergedMedia(folder.appendingPathComponent("1. video.mp4"), title: nil)
    }

    @MainActor
    func testJSWorkInTheBackgroundWaitsForTheForeground() async throws {
        let setup = try makeSetup()
        setup.coordinator.appDidEnterBackground()
        let id = try await setup.addPlaylist()
        func videos() -> [TaskEntry] { setup.store.task(id)?.entries.filter { $0.name.hasSuffix("video.mp4") } ?? [] }
        XCTAssertEqual(videos().count, 2)
        try await waitUntil { videos().allSatisfy { $0.state == .needsForeground } }
        XCTAssertNil(setup.storage.get("starts:1"), "no onStart while in the background")

        setup.coordinator.appWillEnterForeground()
        try await waitUntil { setup.store.task(id)?.state == .completed }
        XCTAssertEqual(setup.storage.get("starts:1"), "1")
        XCTAssertEqual(setup.storage.get("starts:2"), "1")
    }

    // MARK: helpers

    @MainActor
    private struct Setup {
        let store: TaskStore
        let layout: StorageLayout
        let coordinator: TaskCoordinator
        let plugin: InstalledPlugin
        let storage: KeyValueStore
        let engine: GopeedEngine

        func addPlaylist() async throws -> UUID {
            let url = URL(string: "https://media.example.test/playlist/1")!
            let plan = try await coordinator.workOut(EngineOffer(TaskRequest(url: url)))
            XCTAssertFalse(plan.files.contains { $0.request.isBlob })
            let new = try NewTask([(plan, nil)], source: TaskSource(originURL: url))
            try coordinator.add(new)
            return new.task.id
        }
    }

    @MainActor
    private func makeSetup() throws -> Setup {
        try stubMedia()
        StubURLProtocol.stub("https://media.example.test/notes.txt",
                             .init(headers: ["Content-Type": "text/plain"], body: Data("notes".utf8)))
        let layout = StorageLayout(downloadsRoot: tempRoot.appendingPathComponent("Docs"),
                                   supportRoot: tempRoot.appendingPathComponent("Support"))
        let store = TaskStore(fileURL: layout.tasksFile)
        let coordinator = TaskCoordinator(store: store, layout: layout)
        coordinator.transfers = HTTPTransferService(ledger: TransferLedger(fileURL: nil), transport: StubURLProtocol.transport(),
                                                    stagingDir: layout.stagingDir)
        coordinator.register(URLSessionEngine(store: store, layout: layout, identifier: "gopeed-apple", background: false) {
            $0.protocolClasses = [StubURLProtocol.self]
        })
        let registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        let source = tempRoot.appendingPathComponent("src/blob-on-start")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.fixtures.appendingPathComponent("blob-on-start"), to: source)
        let plugin = try registry.install(from: source, namespace: "local")
        let blobs = GopeedBlobRegistry(directory: tempRoot.appendingPathComponent("blobs"))
        let storage = registry.storage(for: plugin.id)
        let makeHost: @MainActor () -> GopeedExtensionHost? = { [logs] in
            GopeedExtensionHost(directory: plugin.directory, manifest: GopeedManifest(converted: plugin.manifest)!,
                                storage: storage, network: NetworkPolicy(allowedHosts: [HostPattern("media.example.test")]),
                                logger: logs.logger, hostVersion: "0.4.0-test", transport: StubURLProtocol.transport(),
                                blobs: blobs, media: FFmpeg())
        }
        let engine = GopeedEngine(store: store, blobs: blobs) { [makeHost()].compactMap { $0 } }
        engine.coordinator = coordinator
        coordinator.register(engine, declaration: .gopeed(registry.gopeedExtensions))
        coordinator.register(ContentEngine(store: store, layout: layout))
        return Setup(store: store, layout: layout, coordinator: coordinator, plugin: plugin, storage: storage, engine: engine)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("timed out", file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func assertMergedMedia(_ url: URL, title: String?, file: StaticString = #filePath,
                                   line: UInt = #line) async throws {
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1, file: file, line: line)
        XCTAssertEqual(audio.count, 1, file: file, line: line)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 2, accuracy: 0.2, file: file, line: line)
        if let title {
            let items = try await asset.load(.commonMetadata)
            let value = try await items.first { $0.commonKey == .commonKeyTitle }?.load(.stringValue)
            XCTAssertEqual(value, title, file: file, line: line)
        }
    }
}
