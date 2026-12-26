#if !os(Android) // with a server in Python
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import TorrentKit

/// HTTPS trackers and web seeds through libtorrent's OpenSSL, against a local TLS server
/// (Fixtures/tls/https_server.py, python3) whose "localhost" certificate is signed by
/// Fixtures/tls/test-ca.pem. No internet unless TORRENTKIT_NETWORK_TESTS=1.
final class HTTPSTests: XCTestCase {
    private var tempRoot: URL!
    private var sessions: [TorrentSession] = []
    private var server: Process?
    private var serverInput: Pipe?
    private let serverLog = LogBuffer()

    private var fixtures: URL {
        get throws { try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil)) }
    }
    private var testCA: URL { get throws { try fixtures.appendingPathComponent("tls/test-ca.pem") } }

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TorrentKitHTTPS-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        sessions.forEach { $0.shutdown() }
        sessions = []
        try? serverInput?.fileHandleForWriting.close()
        if let server, server.isRunning {
            server.terminate()
            let deadline = Date().addingTimeInterval(5)
            while server.isRunning, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        server = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: Tests

    func testBuiltWithOpenSSLAndBundledCAs() throws {
        XCTAssertTrue(TorrentSession.tlsVersion.hasPrefix("OpenSSL 3."), TorrentSession.tlsVersion)
        let bundle = try XCTUnwrap(TorrentSettings.bundledCACertificates)
        let pem = try String(contentsOf: bundle, encoding: .utf8)
        XCTAssertGreaterThan(pem.components(separatedBy: "BEGIN CERTIFICATE").count - 1, 100)
        XCTAssertEqual(TorrentSettings.default.caCertificates, bundle)
        XCTAssertEqual(TorrentSettings.localOnly().caCertificates, bundle)
    }

    func testHTTPSTrackerFindsSeeder() async throws {
        let port = try await startServer(files: tempRoot)
        let file = try makeFile("tracked.bin", size: 700_000)
        let data = try TorrentSession.createTorrent(at: file, trackers: ["https://localhost:\(port)/announce"])

        let seeder = try makeSession(ca: testCA)
        let seed = try seeder.add(TorrentAddParams(torrentData: data, savePath: file.deletingLastPathComponent().path))
        try await waitUntil("seeder ready") { seeder.status(seed)?.isSeeding == true }
        let seederPort = seeder.listenPort
        // The client can only find the seeder once the tracker knows it.
        try await waitUntil("seeder announced") { self.serverLog.contains("[tracker] port=\(seederPort) ") }

        let client = try makeSession(ca: testCA)
        let downloads = try makeDir("downloads")
        let id = try client.add(TorrentAddParams(torrentData: data, savePath: downloads.path))
        var alerts: [TorrentAlert] = []
        try await waitUntil("downloaded from the tracker's peer") {
            alerts += client.popAlerts()
            return client.status(id)?.isSeeding == true
        }
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("tracked.bin")), try Data(contentsOf: file))
        XCTAssertEqual(alerts.filter { $0.kind == .trackerError }.map(\.message), [])
    }

    func testHTTPSWebSeedWithoutPeers() async throws {
        let port = try await startServer(files: tempRoot.appendingPathComponent("seed"))
        let file = try makeFile("web.bin", size: 1_300_000)
        let data = try TorrentSession.createTorrent(at: file, webSeeds: ["https://localhost:\(port)/files/web.bin"])

        let client = try makeSession(ca: testCA)
        let downloads = try makeDir("downloads")
        let id = try client.add(TorrentAddParams(torrentData: data, savePath: downloads.path))
        try await waitUntil("downloaded from the web seed") { client.status(id)?.isSeeding == true }
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("web.bin")), try Data(contentsOf: file))
        XCTAssertTrue(serverLog.contains("[file] web.bin "))
    }

    /// The test server's certificate is not signed by any CA in the bundled (Mozilla) set, so
    /// with the default settings the TLS handshake must fail and the tracker never hears from us.
    func testUntrustedCertificateIsRejected() async throws {
        let port = try await startServer(files: tempRoot)
        let file = try makeFile("untrusted.bin", size: 50_000)
        let data = try TorrentSession.createTorrent(at: file, trackers: ["https://localhost:\(port)/announce"])

        let client = try makeSession(ca: TorrentSettings.bundledCACertificates)
        let id = try client.add(TorrentAddParams(torrentData: data, savePath: try makeDir("downloads").path))
        var trackerError: TorrentAlert?
        try await waitUntil("tracker error") {
            trackerError = client.popAlerts().first { $0.kind == .trackerError && $0.torrent == id } ?? trackerError
            return trackerError != nil
        }
        let message = [trackerError?.error, trackerError?.message].compactMap { $0 }.joined(separator: " | ")
        XCTAssertTrue(message.lowercased().contains("certificate"), message)
        XCTAssertFalse(serverLog.contains("[tracker]"))
    }

    /// Real-world check of the bundled CAs and OpenSSL against a public HTTPS host: downloads
    /// libtorrent's license file from GitHub as a web seed. Opt in with TORRENTKIT_NETWORK_TESTS=1.
    func testPublicHTTPSWebSeedWithBundledCAs() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TORRENTKIT_NETWORK_TESTS"] == "1",
                          "set TORRENTKIT_NETWORK_TESTS=1 to run tests that use the internet")
        let url = "https://raw.githubusercontent.com/arvidn/libtorrent/v2.0.16/COPYING"
        // Fetched first (through URLSession) so the torrent describes exactly what the host serves.
        let (body, _) = try await URLSession.shared.data(from: URL(string: url)!)
        let file = try makeDir("seed").appendingPathComponent("COPYING")
        try body.write(to: file)
        let data = try TorrentSession.createTorrent(at: file, webSeeds: [url])

        let client = try makeSession(ca: TorrentSettings.bundledCACertificates)
        let downloads = try makeDir("downloads")
        let id = try client.add(TorrentAddParams(torrentData: data, savePath: downloads.path))
        try await waitUntil("downloaded from GitHub") { client.status(id)?.isSeeding == true }
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("COPYING")), body)
    }

    // MARK: Helpers

    private struct Timeout: Error {}

    private final class LogBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ data: Data) {
            lock.lock()
            text += String(decoding: data, as: UTF8.self)
            lock.unlock()
        }
        func contains(_ s: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return text.contains(s)
        }
    }

    /// Starts Fixtures/tls/https_server.py serving `files`; returns its port.
    private func startServer(files: URL) async throws -> Int {
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let tls = try fixtures.appendingPathComponent("tls")
        let process = Process()
        #if os(Windows)
        let places = (ProcessInfo.processInfo.environment["Path"] ?? "").split(separator: ";").map { URL(fileURLWithPath: String($0)).appendingPathComponent("python.exe") }
        // (Windows itself has one that only opens its store.)
        guard let python = places.first(where: { !$0.path.contains("WindowsApps") && FileManager.default.fileExists(atPath: $0.path) }) else { throw XCTSkip("python is needed for the HTTPS tests") }
        process.executableURL = python
        let first: [String] = []
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let first = ["python3"]
        #endif
        process.arguments = first + ["-u", tls.appendingPathComponent("https_server.py").path,
                             tls.appendingPathComponent("localhost.pem").path, files.path]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let log = serverLog
        // (Nothing calls a `readabilityHandler` on Windows.)
        Thread.detachNewThread {
            while case let data = errors.fileHandleForReading.availableData, !data.isEmpty { log.append(data) }
        }
        do {
            try process.run()
        } catch {
            throw XCTSkip("python3 is needed for the HTTPS tests: \(error.localizedDescription)")
        }
        server = process
        serverInput = input
        var said = Data()
        while !said.contains(UInt8(ascii: "\n")) {
            let more = output.fileHandleForReading.availableData
            if more.isEmpty { break }
            said += more
        }
        if let port = Int(String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) { return port }
        throw XCTSkip("the HTTPS test server did not start (python3 with the ssl module is needed)")
    }

    private func makeSession(ca: URL?) throws -> TorrentSession {
        var settings = TorrentSettings.localOnly()
        settings.caCertificates = ca
        let session = try TorrentSession(settings: settings)
        sessions.append(session)
        return session
    }

    private func makeDir(_ name: String) throws -> URL {
        let url = tempRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A random file in <temp>/seed/.
    private func makeFile(_ name: String, size: Int) throws -> URL {
        let url = try makeDir("seed").appendingPathComponent(name)
        var generator = SystemRandomNumberGenerator()
        try Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }).write(to: url)
        return url
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 60,
                           file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for \(what)", file: file, line: line)
                throw Timeout()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
#endif
