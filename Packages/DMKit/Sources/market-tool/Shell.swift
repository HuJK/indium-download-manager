import Foundation

/// Running git, docker and gh.
enum Shell {
    struct Failure: Error, LocalizedError {
        var errorDescription: String?
    }

    /// Runs a command, its output going to standard error: standard output is for results.
    static func run(_ command: [String], in directory: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.standardError
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(errorDescription: "\(command.prefix(3).joined(separator: " ")) failed (exit \(process.terminationStatus))")
        }
    }

    static func data(_ command: [String], in directory: URL? = nil, quiet: Bool = true) throws -> Data {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.currentDirectoryURL = directory
        process.standardOutput = pipe
        if quiet { process.standardError = FileHandle.nullDevice }
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(errorDescription: "\(command.prefix(3).joined(separator: " ")) failed (exit \(process.terminationStatus))")
        }
        return data
    }

    static func text(_ command: [String], in directory: URL? = nil, quiet: Bool = true) throws -> String {
        String(decoding: try data(command, in: directory, quiet: quiet), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
