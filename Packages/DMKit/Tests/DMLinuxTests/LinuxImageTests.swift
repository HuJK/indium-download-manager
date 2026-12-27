import DMCore
@testable import DMLinux
import XCTest

/// An image comes with the transport it was given, and only the one that was asked for becomes a layer.
final class LinuxImageTests: XCTestCase {
    private final class Server: HTTPTransport, @unchecked Sendable {
        private let archive: Data, lock = NSLock()
        private var seen: [HTTPRequest] = []
        var requests: [HTTPRequest] { lock.withLock { seen } }
        init(archive: Data) { self.archive = archive }

        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            lock.withLock { seen.append(request) }
            return switch request.url.path {
            case "/moved": HTTPResponse(url: request.url, status: 302, headers: [HTTPHeader("Location", "https://other.test/image")], body: .data(Data()))
            case "/image": HTTPResponse(url: request.url, status: 200, headers: [], body: .data(archive))
            // It never ends by itself.
            case "/endless": HTTPResponse(url: request.url, status: 200, headers: [], body: HTTPBody(AsyncThrowingStream { $0.yield(Data(count: 1)) }, cancel: {}))
            default: HTTPResponse(url: request.url, status: 404, headers: [], body: .data(Data("none".utf8)))
            }
        }
    }

    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        guard LinuxBackend.isAvailable else { throw XCTSkip("no Linux backend on this platform") }
        root = fm.temporaryDirectory.appendingPathComponent("linux-image-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("system/etc"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("system/etc/issue"))
    }

    override func tearDown() { if let root { try? fm.removeItem(at: root) } }

    func testWhatIsFetchedIsChecked() async throws {
        let archive = root.appendingPathComponent("image.tar.gz")
        try Guests.pack(root.appendingPathComponent("system"), to: archive)
        let (size, hash) = try LinuxImageStore.digest(archive)
        let folder = root.appendingPathComponent("images"), server = Server(archive: try Data(contentsOf: archive))
        let store = LinuxImageStore(folder: folder, transport: server)
        func image(_ path: String, _ hash: String, _ size: Int64) -> LinuxImage {
            LinuxImage(name: "alpine:3", url: URL(string: "https://images.test/\(path)")!, sha256: hash, size: size)
        }
        let isNot = #"The Linux image "alpine:3" doesn't match its hash"#
        for (wrong, says) in [(image("gone", hash, size), "Couldn't download the Linux image (HTTP 404)"), (image("image", String(repeating: "0", count: 64), size), isNot),
                              (image("image", hash, size - 1), isNot), (image("image", hash, size + 1), isNot)] {
            do {
                _ = try await store.layer(for: wrong)
                XCTFail("\(wrong.url) \(wrong.size) became a layer")
            } catch { XCTAssertEqual(error.localizedDescription, says) }
        }
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        let layer = try await store.layer(for: image("moved", hash, size))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [layer.lastPathComponent])
        // The other server is told nothing.
        XCTAssertEqual(server.requests.suffix(2).map(\.url.host), ["images.test", "other.test"])
        XCTAssertEqual(server.requests.flatMap(\.headers), [])
        // It is there now.
        let again = try await store.layer(for: image("gone", hash, size))
        XCTAssertEqual(again, layer)
    }

    func testCancelling() async throws {
        let store = LinuxImageStore(folder: root.appendingPathComponent("images"), transport: Server(archive: Data()))
        let fetching = Task { try await store.layer(for: LinuxImage(name: "alpine:3", url: URL(string: "https://images.test/endless")!, sha256: "", size: 1000)) }
        try await Task.sleep(nanoseconds: 100_000_000)
        fetching.cancel()
        do {
            _ = try await fetching.value
            XCTFail("it became a layer")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }
}
