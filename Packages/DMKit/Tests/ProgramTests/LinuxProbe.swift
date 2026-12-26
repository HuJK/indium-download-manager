@testable import DMLinux
import Foundation
import DMTestSupport
import XCTest

/// The container of the probe's daemon: a static executable (needs Go), with a few folders in the place of Alpine, so that
/// nothing is downloaded.
enum LinuxProbe {
    static func environment(_ root: URL, overlay: URL) throws -> LinuxEnvironment {
        let pack = root.appendingPathComponent("pack")
        try FileManager.default.createDirectory(at: pack.appendingPathComponent("opt"), withIntermediateDirectories: true)
        guard try run("go", ["build", "-o", pack.appendingPathComponent("opt/probe").path, "."], in: ProgramTests.probe.appendingPathComponent("linux")) else {
            throw XCTSkip("the probe did not build (Go missing?)")
        }
        XCTAssertTrue(try run("zip", ["-qr", overlay.path, "opt"], in: pack))
        return try environment(root)
    }

    /// Those few folders alone.
    static func environment(_ root: URL) throws -> LinuxEnvironment {
        let base = root.appendingPathComponent("image"), archive = root.appendingPathComponent("image.tar.gz")
        for folder in ["etc", "root", "tmp", "usr/bin"].map(base.appendingPathComponent) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("test\n".utf8).write(to: base.appendingPathComponent("etc/alpine-release"))
        XCTAssertTrue(try run("tar", ["-czf", archive.path, "-C", base.path, "."], in: root))
        let (size, sha) = try LinuxImageStore.digest(archive)
        // One backend for each process.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("program-linux-\(ProcessInfo.processInfo.processIdentifier)")
        return LinuxEnvironment(folder: folder, catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
    }

    private static func run(_ tool: String, _ arguments: [String], in folder: URL) throws -> Bool {
        let process = Process()
        guard process.set(tool, arguments) else { throw XCTSkip("\(tool) is needed") }
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(["CGO_ENABLED": "0", "GOOS": "linux", "GOARCH": "arm64", "COPYFILE_DISABLE": "1"]) { $1 }
        #if !os(Windows)
        process.environment?["PATH", default: "/usr/bin:/bin"] += ":/opt/homebrew/bin:/usr/local/go/bin"
        #endif
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
