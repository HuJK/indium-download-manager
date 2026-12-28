import XCTest
@testable import DMCore

private func req(_ s: String, body: String? = nil) -> TaskRequest {
    TaskRequest(url: URL(string: s)!, method: body == nil ? "GET" : "POST", body: body)
}

final class EngineSelectorTests: XCTestCase {
    private let selector = EngineSelector()

    private func auto(_ requests: [TaskRequest]) throws -> String {
        guard case .chosen(let ref) = try selector.select(.auto, for: requests) else {
            XCTFail("expected a choice"); return ""
        }
        return ref.id
    }

    func testAutomaticChoiceMatchesTheOldRules() throws {
        XCTAssertEqual(try auto([req("https://a.test/f.zip")]), EngineRef.http.id)
        XCTAssertEqual(try auto([req("http://a.test/f.zip", body: "a=1")]), EngineRef.http.id)
        // A blob: URL comes from a plugin, whose own engine is named for it; no engine takes it otherwise.
        XCTAssertThrowsError(try auto([req("blob:https://a.test/1")]))
        XCTAssertEqual(try auto([req("magnet:?xt=urn:btih:abc")]), EngineRef.libtorrent.id)
    }

    func testATorrentFileLinkGoesToBitTorrentNotToTheBackgroundEngine() throws {
        // The background engine also takes https, but the rule naming the file type is more specific.
        XCTAssertEqual(try auto([req("https://a.test/x.torrent")]), EngineRef.libtorrent.id)
        XCTAssertEqual(try auto([req("https://a.test/X.TORRENT")]), EngineRef.libtorrent.id)
        XCTAssertEqual(try auto([req("https://a.test/x.torrent?dl=1")]), EngineRef.libtorrent.id)
        // BitTorrent cannot send a body: a POST for a .torrent is fetched as a file.
        XCTAssertEqual(try auto([req("https://a.test/x.torrent", body: "id=1")]), EngineRef.http.id)
    }

    func testAskListsEveryEngineThatTakesTheRequestsBackgroundFirst() throws {
        XCTAssertEqual(try selector.select(.ask, for: [req("https://a.test/f.zip")]),
                       .ask([.http, .libcurl]))
        XCTAssertEqual(try selector.select(.ask, for: [req("https://a.test/x.torrent")]),
                       .ask([.libtorrent, .http, .libcurl]))
    }

    /// Only libcurl can do these: who cannot do them does not get the request, not even by name.
    func testARequestWithAProxyAFingerprintOrAnyCertificateGoesToLibcurl() throws {
        for options in [ConnectionOptions(proxy: "socks5h://127.0.0.1:9050"), ConnectionOptions(fingerprint: "chrome"), ConnectionOptions(skipVerify: true)] {
            var request = req("https://a.test/f.zip")
            request.connection = options
            XCTAssertEqual(try auto([request]), EngineRef.libcurl.id)
            XCTAssertEqual(try selector.select(.ask, for: [request]), .ask([.libcurl]))
            XCTAssertThrowsError(try selector.select(.named(EngineRef.http.id), for: [request])) {
                XCTAssertEqual($0 as? EngineSelectionError, .engineRejects(EngineRef.http.displayName))
            }
            XCTAssertEqual(try selector.select(.auto, for: [req("https://a.test/1"), request]), .chosen(.libcurl), "one engine for all of a task")
        }
    }

    func testTheWebObjectEngineIsNeverChosenForTypedWork() {
        XCTAssertThrowsError(try selector.select(.auto, for: [req("data:text/plain,hi")])) {
            XCTAssertEqual($0 as? EngineSelectionError, .unknownScheme("data:"))
        }
        XCTAssertThrowsError(try selector.select(.named(EngineRef.webObject.id), for: [req("https://a.test/")])) {
            XCTAssertEqual($0 as? EngineSelectionError, .needsHandle("Page File"))
        }
        XCTAssertFalse(selector.candidates(for: [req("https://a.test/")]).contains(.webObject))
    }

    func testANamedEngineIsUsedOrRefusedNeverSwapped() throws {
        XCTAssertEqual(try selector.select(.named("builtin/http"), for: [req("https://a.test/f")]), .chosen(.http))
        XCTAssertThrowsError(try selector.select(.named(EngineRef.libtorrent.id), for: [req("https://a.test/f")])) {
            XCTAssertEqual($0 as? EngineSelectionError, .engineRejects("libtorrent"))
        }
        XCTAssertThrowsError(try selector.select(.named("market/nope"), for: [req("https://a.test/f")])) {
            XCTAssertEqual($0 as? EngineSelectionError, .unknownEngine("market/nope"))
        }
    }

    func testNothingTakesUnknownSchemesOrNoRequests() {
        for choice in [EngineChoice.auto, .ask] {
            XCTAssertThrowsError(try selector.select(choice, for: [req("ftp://a.test/f")])) { XCTAssertEqual($0.localizedDescription, "Unknown URL scheme: ftp://") }
            XCTAssertThrowsError(try selector.select(choice, for: [])) { XCTAssertEqual($0 as? EngineSelectionError, .noEngine) }
        }
        XCTAssertEqual(EngineSelectionError.noEngine.localizedDescription, "No engine can download this address")
    }
}

@MainActor
class FakeEngine: DownloadEngine {
    nonisolated let ref: EngineRef
    var calls: [String] = []
    weak var store: TaskStore?

    init(_ ref: EngineRef, store: TaskStore? = nil) {
        self.ref = ref
        self.store = store
    }

    func start(_ taskID: UUID) { calls.append("start") }
    func pause(_ taskID: UUID) { calls.append("pause") }
    func cancel(_ taskID: UUID, deleteFiles: Bool) {
        calls.append(deleteFiles ? "cancel+files" : "cancel")
        store?.remove(taskID)
    }
}

@MainActor
final class FakeForegroundEngine: FakeEngine, ForegroundOnlyEngine {
    func enterBackground() { calls.append("background") }
    func enterForeground() { calls.append("foreground") }
}

@MainActor
final class TaskCoordinatorTests: XCTestCase {
    private var dir: URL!
    private var store: TaskStore!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("coordinator-\(UUID().uuidString)")
        store = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func task(_ engine: EngineRef) -> DownloadTask {
        DownloadTask(title: "t", kind: .file, engine: engine,
                     entries: [TaskEntry(name: "f", request: req("https://a.test/f"))])
    }

    func testTasksGoToTheirEngine() {
        let coordinator = TaskCoordinator(store: store)
        let http = FakeEngine(.http, store: store)
        let stream = FakeForegroundEngine(.pluginStream, store: store)
        coordinator.register(http)
        coordinator.register(stream)

        let a = task(.http), b = task(.pluginStream)
        coordinator.add(a)
        coordinator.add(b)
        XCTAssertEqual(store.tasks.map(\.id), [b.id, a.id])
        coordinator.pause(a.id)
        coordinator.resume(a.id)
        coordinator.delete(b.id, deleteFiles: true)
        XCTAssertEqual(http.calls, ["start", "pause", "start"])
        XCTAssertEqual(stream.calls, ["start", "cancel+files"])
        XCTAssertNil(store.task(b.id))
    }

    func testMissingBuiltinEnginesFallBackToHTTPButPluginEnginesDoNot() {
        let coordinator = TaskCoordinator(store: store)
        let http = FakeEngine(.http, store: store)
        coordinator.register(http)
        let lost = task(EngineRef(id: "market/gone", displayName: "Gone", backgroundCapable: false))
        coordinator.add(lost)
        coordinator.add(task(EngineRef(id: "builtin/later", displayName: "Later", backgroundCapable: true)))
        XCTAssertEqual(http.calls, ["start"], "a plugin's task is not downloaded as a plain link")
        XCTAssertEqual(store.task(lost.id)?.state, .needsUser)
        XCTAssertFalse(coordinator.isRegistered(EngineRef(id: "builtin/later", displayName: "", backgroundCapable: true)))
        XCTAssertFalse(coordinator.isRegistered(lost.engine))
    }

    func testDeletingATaskWithNoEngineJustRemovesTheRecord() {
        let coordinator = TaskCoordinator(store: store)
        let orphan = task(.libtorrent)
        store.add(orphan)
        coordinator.delete(orphan.id, deleteFiles: false)
        XCTAssertTrue(store.tasks.isEmpty)
    }

    func testOnlyForegroundOnlyEnginesHearAboutTheScene() {
        let coordinator = TaskCoordinator(store: store)
        let http = FakeEngine(.http)
        let stream = FakeForegroundEngine(.pluginStream)
        let torrent = FakeForegroundEngine(.libtorrent)
        [http, stream, torrent].forEach(coordinator.register)

        // The first "foreground" after launch is passed on: it restarts interrupted entries.
        coordinator.appWillEnterForeground()
        coordinator.appDidEnterBackground()
        coordinator.appWillEnterForeground()
        XCTAssertTrue(coordinator.isInForeground)
        XCTAssertEqual(http.calls, [])
        XCTAssertEqual(stream.calls, ["foreground", "background", "foreground"])
        XCTAssertEqual(torrent.calls, ["foreground", "background", "foreground"])
    }

    func testEnginesThatAreNotRunningAreNotOffered() throws {
        let coordinator = TaskCoordinator(store: store)
        coordinator.register(FakeEngine(.http))
        coordinator.register(FakeForegroundEngine(.pluginStream))
        // There is no libtorrent: a magnet link is as unknown as any other, a .torrent link is just a file.
        for (link, beginning) in [("magnet:?xt=urn:btih:abc", "magnet:"), ("idkurlscheme://thing", "idkurlscheme://")] {
            XCTAssertThrowsError(try coordinator.select(.auto, for: [req(link)])) { XCTAssertEqual($0 as? EngineSelectionError, .unknownScheme(beginning)) }
        }
        XCTAssertEqual(try coordinator.select(.auto, for: [req("https://a.test/x.torrent")]), .chosen(.http))
    }
}

extension EngineRef {
    /// Some foreground-only engine that is not one of the app's.
    static let pluginStream = EngineRef(id: "test/stream", displayName: "Stream", backgroundCapable: false)
}
