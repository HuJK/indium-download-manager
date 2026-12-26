@testable import DMMarket
import DMTestSupport
import Foundation
import XCTest

/// A git repository with a signing key of its own.
struct GitAuthor {
    struct Commit {
        var id: String
        var release: ReleaseCommit
    }

    let directory: URL
    let key: AuthorKey
    let printedFingerprint: String

    init(in directory: URL) throws {
        self.directory = directory
        let keyFile = directory.appendingPathComponent("key")
        #if os(Windows)
        // Foundation loses an argument there that is empty.
        try Data("@ssh-keygen -q -t ed25519 -N \"\" -C release -f key".utf8).write(to: directory.appendingPathComponent("make-key.cmd"))
        _ = try Self.run("cmd", ["/c", "make-key.cmd"], in: directory)
        #else
        _ = try Self.run("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "release", "-f", keyFile.path], in: directory)
        #endif
        key = try AuthorKey(openSSH: try String(contentsOf: directory.appendingPathComponent("key.pub"), encoding: .utf8))
        printedFingerprint = try String(Self.run("ssh-keygen", ["-lf", keyFile.path + ".pub"], in: directory).split(separator: " ")[1])
        _ = try Self.run("git", ["init", "-q", "repo"], in: directory)
    }

    func commit(_ message: String, signed: Bool = true) throws -> Commit {
        let repo = directory.appendingPathComponent("repo")
        _ = try Self.run("git", ["-c", "user.name=Author", "-c", "user.email=author@example.invalid", "-c", "gpg.format=ssh",
                                 "-c", "user.signingkey=\(directory.path)/key.pub", "commit", "-q", "--allow-empty",
                                 signed ? "-S" : "--no-gpg-sign", "-m", message], in: repo)
        let id = try Self.run("git", ["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        return Commit(id: id, release: try ReleaseCommit(raw: Data(try Self.run("git", ["cat-file", "commit", "HEAD"], in: repo).utf8)))
    }

    static func run(_ tool: String, _ arguments: [String], in directory: URL) throws -> String {
        let process = Process(), output = Pipe()
        guard process.set(tool, arguments) else { throw XCTSkip("no \(tool) on this computer") }
        process.currentDirectoryURL = directory
        process.standardOutput = output
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["SSH_AUTH_SOCK"] = nil
        process.environment = environment
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NSError(domain: "\(tool) \(arguments.first ?? "")", code: Int(process.terminationStatus)) }
        return String(decoding: data, as: UTF8.self)
    }
}
