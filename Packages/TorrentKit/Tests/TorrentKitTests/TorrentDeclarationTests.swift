import DMCore
@testable import TorrentKit
import XCTest

/// What the engine tells the app of itself: nobody else there knows what a torrent is.
@MainActor
final class TorrentDeclarationTests: XCTestCase {
    private var dir: URL!
    private var coordinator: TaskCoordinator!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("declared-\(UUID().uuidString)")
        coordinator = TaskCoordinator(store: TaskStore(fileURL: dir.appendingPathComponent("tasks.json")), declarations: EngineDeclaration.builtins + [.libtorrent])
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func request(_ link: String) -> TaskRequest { TaskRequest(url: URL(string: link)!) }

    func testLinksAndFiles() {
        let selector = coordinator.selector
        for link in ["magnet:?xt=urn:btih:ab", "https://a.test/x.torrent", "https://a.test/X.TORRENT?dl=1"] {
            XCTAssertEqual(selector.candidates(for: [request(link)]).first?.ref, .libtorrent, link)
        }
        XCTAssertEqual(selector.candidates(for: [request("https://a.test/x.zip")]).first?.ref, .http)
        XCTAssertEqual(selector.candidates(forFile: "a.torrent").map(\.ref), [.libtorrent])
        // An extension that sets a proxy for every address leaves it to us.
        XCTAssertTrue(selector.isForOneAlone(request("https://a.test/x.torrent")))
        XCTAssertFalse(selector.isForOneAlone(request("https://a.test/x.zip")))
    }

    func testNamesInMagnetLinks() {
        XCTAssertEqual(FileNames.name(from: URL(string: "magnet:?xt=urn:btih:ab&dn=A%20film%2F1")!), FileNames.sanitize("A film/1"))
        XCTAssertNil(FileNames.name(from: URL(string: "magnet:?xt=urn:btih:ab")!))
        XCTAssertNil(FileNames.name(from: URL(string: "magnet:?xt=urn:btih:ab&dn=")!))
    }

    func testASubtaskDoesNotSeed() { XCTAssertEqual(coordinator.selector.declaration(for: EngineRef.libtorrent.id)?.subtaskOptions, ["seeding": .string("off")]) }
}
