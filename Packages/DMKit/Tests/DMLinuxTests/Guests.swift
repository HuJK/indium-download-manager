import DMTestSupport
import Foundation
import XCTest

/// The programs these tests run in containers, and the archives they come in. On a computer without Go they are taken from the
/// folder INDIUM_GUESTS, made elsewhere (Windows/scripts/guests.sh).
enum Guests {
    private static let made = ProcessInfo.processInfo.environment["INDIUM_GUESTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }

    /// Runs a program of the computer's; false: it said no, or is not there.
    @discardableResult
    static func run(_ words: [String], in folder: URL, _ environment: [String: String] = [:]) throws -> Bool {
        let process = Process()
        guard process.set(words[0], Array(words.dropFirst())) else { return false }
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(["COPYFILE_DISABLE": "1"]) { $1 }.merging(environment) { $1 }
        #if !os(Windows)
        process.environment?["PATH", default: "/usr/bin:/bin"] += ":/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin"
        #endif
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// The program whose source is in the folder `source`, for a container, at `place`.
    static func program(_ source: URL, to place: URL) throws {
        if let made {
            let program = made.appendingPathComponent(source.lastPathComponent)
            guard FileManager.default.fileExists(atPath: program.path) else { throw XCTSkip("\(program.path) is missing") }
            return try FileManager.default.copyItem(at: program, to: place)
        }
        guard try run(["go", "build", "-o", place.path, "."], in: source, ["GOOS": "linux", "GOARCH": "arm64", "CGO_ENABLED": "0"]) else {
            throw XCTSkip("the test program did not build (Go missing?)")
        }
    }

    /// Runs such a program on this computer; false: it said no, or there is none.
    static func runHere(_ source: URL, _ words: [String]) throws -> Bool {
        guard let made else { return try run(["go", "run", "."] + words, in: source) }
        #if os(Windows)
        let program = made.appendingPathComponent("host/" + source.lastPathComponent + ".exe")
        #else
        let program = made.appendingPathComponent("host/" + source.lastPathComponent)
        #endif
        return try FileManager.default.isExecutableFile(atPath: program.path) && run([program.path] + words, in: source)
    }

    /// An archive of what is in a folder, or of some of it, all of it root's.
    static func pack(_ folder: URL, _ names: [String] = ["."], to archive: URL) throws {
        let isPacked = try Process.pack(folder, names, to: archive)
        XCTAssertTrue(isPacked, archive.lastPathComponent)
    }

    /// The sample daemon's overlay, built by its own script.
    static func overlay(of sample: URL, to place: URL) throws {
        if let made { return try FileManager.default.copyItem(at: made.appendingPathComponent("linux-fetch.zip"), to: place) }
        guard try run(["bash", sample.appendingPathComponent("build.sh").path, place.path], in: sample) else { throw XCTSkip("the sample's daemon did not build (Go missing?)") }
    }
}
