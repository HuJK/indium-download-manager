@testable import DMMarket
import XCTest

final class TarTests: XCTestCase {
    private let longPath = (1...12).map { "directory\($0)" }.joined(separator: "/") + "/file.js"

    private var sampleEntries: [TarArchive.Entry] {
        [
            .file("manifest.json", Data(#"{"name":"demo"}"#.utf8)),
            .directory("dist"),
            .file("dist/index.js", Data(repeating: UInt8(ascii: "x"), count: 1500)),
            .file("bin/run.sh", Data("#!/bin/sh\n".utf8), executable: true),
            .file("empty.txt", Data()),
            .file("\u{4E2D}\u{6587}/\u{540D}\u{7A31}.txt", Data("ok".utf8)),
            .file(longPath, Data("long".utf8)),
        ]
    }

    func testRoundTripAndDeterminism() throws {
        let data = try TarArchive.write(sampleEntries)
        XCTAssertEqual(data.count % 512, 0)
        XCTAssertEqual(try TarArchive.write(sampleEntries.reversed()), data, "input order must not matter")

        let read = try TarArchive.read(data)
        XCTAssertEqual(read.map(\.path), sampleEntries.map(\.path).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        XCTAssertEqual(Set(read), Set(sampleEntries))
    }

    func testPackAndExtractDirectory() throws {
        let source = try makeTemporaryDirectory()
        let fm = FileManager.default
        for entry in sampleEntries {
            let url = source.appendingPathComponent(entry.path)
            try fm.createDirectory(at: entry.kind == .directory ? url : url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if entry.kind == .file {
                try entry.data.write(to: url)
                try fm.setAttributes([.posixPermissions: entry.executable ? 0o755 : 0o600], ofItemAtPath: url.path)
            }
        }
        try fm.createDirectory(at: source.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: source.appendingPathComponent(".DS_Store"))

        let packed = try TarArchive.pack(directory: source)
        let paths = try TarArchive.read(packed).map(\.path)
        XCTAssertFalse(paths.contains { $0.hasPrefix(".git") || $0 == ".DS_Store" })
        XCTAssertTrue(paths.contains("\u{4E2D}\u{6587}"), "intermediate directories are archived too")

        let target = try makeTemporaryDirectory()
        try TarArchive.extract(packed, to: target)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(longPath)), Data("long".utf8))
        #if !os(Windows) // there are no modes
        XCTAssertTrue(fm.isExecutableFile(atPath: target.appendingPathComponent("bin/run.sh").path))
        let mode = try fm.attributesOfItem(atPath: target.appendingPathComponent("manifest.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o644, "modes are normalised, not copied")
        #endif
        // Re-packing the extracted tree reproduces the same bytes.
        XCTAssertEqual(try TarArchive.pack(directory: target), packed)
    }

    func testPackRejectsSymlinks() throws {
        let source = try makeTemporaryDirectory()
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("passwd").path, withDestinationPath: "/etc/passwd")
        assertMarketError(.unsupportedEntry(path: "passwd", type: "symbolic link")) { try TarArchive.pack(directory: source) }
    }

    func testPathTraversalRejected() throws {
        for path in ["../evil.js", "a/../../evil.js", "/etc/passwd", "./a", "a//b"] {
            let archive = try rawArchive([(path, TarHeader.typeFile, Data("x".utf8))])
            assertMarketError(.unsafePath(path)) { try TarArchive.read(archive) }
        }
        // The writer refuses to produce such paths in the first place.
        assertMarketError(.unsafePath("../x")) { try TarArchive.write([.file("../x", Data())]) }
    }

    func testLinksAndDevicesRejected() throws {
        let cases: [(UInt8, String)] = [
            (UInt8(ascii: "2"), "symbolic link"),
            (UInt8(ascii: "1"), "hard link"),
            (UInt8(ascii: "3"), "character device"),
            (UInt8(ascii: "6"), "FIFO"),
            (UInt8(ascii: "x"), "pax extended header"),
        ]
        for (type, name) in cases {
            let archive = try rawArchive([("link", type, Data())], linkname: "/etc/passwd")
            assertMarketError(.unsupportedEntry(path: "link", type: name)) { try TarArchive.read(archive) }
        }
        // Nothing is left behind when extraction is refused.
        let target = try makeTemporaryDirectory()
        let archive = try rawArchive([("ok.txt", TarHeader.typeFile, Data("a".utf8)), ("link", UInt8(ascii: "2"), Data())])
        XCTAssertThrowsError(try TarArchive.extract(archive, to: target))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    func testLimitsAndMalformedArchives() throws {
        let data = try TarArchive.write(sampleEntries)
        assertMarketError(.archiveTooLarge(limit: 1024)) { try TarArchive.read(data, limits: .init(maxArchiveSize: 1024)) }
        assertMarketError(.tooManyEntries(limit: 2)) { try TarArchive.read(data, limits: .init(maxEntries: 2)) }

        assertMarketError(.malformedArchive("missing end-of-archive marker")) { try TarArchive.read(data.prefix(512 * 2)) }
        var corrupted = data
        corrupted[0] ^= 0x01
        assertMarketError(.malformedArchive("bad header checksum")) { try TarArchive.read(corrupted) }
        let duplicate = try rawArchive([("a", TarHeader.typeFile, Data()), ("a", TarHeader.typeFile, Data())])
        assertMarketError(.duplicateEntry("a")) { try TarArchive.read(duplicate) }
    }

    #if os(macOS)
    /// Interoperability: the system tar (bsdtar) reads our output, and we read its ustar output.
    func testSystemTarInterop() throws {
        let dir = try makeTemporaryDirectory()
        let ours = dir.appendingPathComponent("ours.tar")
        try TarArchive.write(sampleEntries).write(to: ours)
        let listing = try runTar(["-tf", ours.path], in: dir)
        XCTAssertTrue(listing.contains(longPath))
        XCTAssertTrue(listing.contains("dist/index.js"))

        let tree = dir.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: tree.appendingPathComponent("sub/a.txt"))
        let theirs = dir.appendingPathComponent("theirs.tar")
        _ = try runTar(["--format", "ustar", "-cf", theirs.path, "sub"], in: tree)
        let entries = try TarArchive.read(Data(contentsOf: theirs))
        XCTAssertEqual(entries.first { $0.path == "sub/a.txt" }?.data, Data("hello".utf8))
    }

    private func runTar(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ["COPYFILE_DISABLE": "1"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: output, as: UTF8.self)
    }
    #endif

    /// Hand-built archive that bypasses the writer's path checks.
    private func rawArchive(_ entries: [(String, UInt8, Data)], linkname: String = "") throws -> Data {
        var out = Data()
        for (name, type, data) in entries {
            out.append(contentsOf: try TarHeader(name: name, mode: 0o644, size: Int64(data.count), typeflag: type, linkname: linkname).encode())
            out.append(data)
            out.append(Data(count: (512 - data.count % 512) % 512))
        }
        out.append(Data(count: 1024))
        return out
    }
}
