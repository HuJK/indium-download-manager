import DMCore
@testable import DMLinux
import XCTest
@testable import Indium

@MainActor
final class PluginTests: XCTestCase {
    private var model: AppModel { .shared }

    /// What the full edition's two parts bring along (AppTests/MacStoreTests has the opposite).
    func testLinksAndFilesOfBothParts() throws {
        let hash = "0123456789abcdef0123456789abcdef"
        for (link, engine, name) in [("magnet:?xt=urn:btih:\(hash)01234567&dn=A%20film", "builtin/libtorrent", "A film"), ("https://a.test/x.torrent", "builtin/libtorrent", "x.torrent"),
                                     ("ed2k://|file|a b.bin|7|\(hash)|/", "builtin/ed2k", "a b.bin")] {
            let url = try XCTUnwrap(LinkText.url(link))
            XCTAssertEqual(model.coordinator.engines(for: TaskRequest(url: url)).first?.ref.id, engine, link)
            XCTAssertEqual(FileNames.name(from: url), name)
            XCTAssertEqual(LinkText.text(of: url), link)
        }
        XCTAssertEqual(model.fileEndings, ["emulecollection", "torrent"])
        XCTAssertEqual(["builtin/libtorrent", "builtin/ed2k"].map { model.plugins.plugin($0)?.manifest.name }, ["BitTorrent", "ed2k"])
    }

    /// A program for Linux, in the app with its own signature: that says whether it may run as the Mac's own code.
    func testLinux() async throws {
        try Stage.requireOwnHome()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-\(UUID().uuidString)"), base = root.appendingPathComponent("base")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("bin"), withIntermediateDirectories: true)
        func run(_ words: [String], in folder: URL) throws -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = words
            process.currentDirectoryURL = folder
            process.environment = ProcessInfo.processInfo.environment.merging(["GOOS": "linux", "GOARCH": "arm64", "CGO_ENABLED": "0", "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                                                                               "HOME": root.path, "GOFLAGS": "-mod=mod"]) { $1 }
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let source = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../Packages/DMKit/Tests/DMLinuxTests/files").standardizedFileURL
        guard try run(["go", "build", "-o", base.appendingPathComponent("bin/files").path, "."], in: source) else { throw XCTSkip("Go missing?") }
        let archive = root.appendingPathComponent("base.tar.gz")
        XCTAssertTrue(try run(["tar", "--no-xattrs", "--uid", "0", "--gid", "0", "-czf", archive.path, "-C", base.path, "."], in: root))
        let (size, sha) = try LinuxImageStore.digest(archive)
        let environment = LinuxEnvironment(folder: root.appendingPathComponent("Linux"), catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
        let backend = environment.backend, guest = try await environment.open(key: "test", image: "alpine:3.22.8")
        XCTAssertTrue(LinuxBackend.translates)
        let number = try XCTUnwrap(backend.allocate()), output = Pipe(), fd = output.fileHandleForWriting.fileDescriptor
        defer { backend.release(number) }
        let words = ProcessInfo.processInfo.environment["INDIUM_LINUX_WORDS"]?.split(separator: " ").map(String.init) ?? ["hashes"]
        _ = try await backend.run { try backend.start(number, network: [], root: guest, argv: ["/bin/files"] + words, env: ["PATH=/bin", "GOMAXPROCS=1"], output: fd) }
        try output.fileHandleForWriting.close()
        let said = await Task.detached { String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
        print("LINUX", said.replacingOccurrences(of: "\n", with: "; ").prefix(300))
        XCTAssertTrue(words != ["hashes"] || said.contains("sha256 "), said)
        _ = await environment.close(root: guest)
    }
}
