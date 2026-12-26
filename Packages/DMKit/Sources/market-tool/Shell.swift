import Foundation

/// Running git, docker and gh.
enum Shell {
    struct Failure: Error, LocalizedError {
        var errorDescription: String?
    }

    /// The command as it is found in PATH.
    private static func process(_ command: [String]) throws -> Process {
        let process = Process()
        #if os(Windows)
        let environment = ProcessInfo.processInfo.environment, path = environment.first { $0.key.uppercased() == "PATH" }?.value ?? ""
        let places = path.split(separator: ";").map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent(command[0] + ".exe") }
        guard let found = places.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { throw Failure(errorDescription: "\(command[0]) was not found") }
        process.executableURL = found
        process.arguments = Array(command.dropFirst())
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        #endif
        return process
    }

    /// Runs a command, its output going to standard error: standard output is for results.
    static func run(_ command: [String], in directory: URL? = nil) throws {
        let process = try process(command)
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.standardError
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(errorDescription: "\(command.prefix(3).joined(separator: " ")) failed (exit \(process.terminationStatus))")
        }
    }

    static func data(_ command: [String], in directory: URL? = nil, quiet: Bool = true) throws -> Data {
        let process = try process(command), pipe = Pipe()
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
