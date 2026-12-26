import Foundation

extension Process {
    /// What it is to run: a program of the system's, as it is found in PATH. False: there is none of that name.
    public func set(_ tool: String, _ arguments: [String]) -> Bool {
        #if os(Windows)
        let path = ProcessInfo.processInfo.environment.first { $0.key.uppercased() == "PATH" }?.value ?? ""
        let places = path.split(separator: ";").map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent(tool + ".exe") }
        guard let found = places.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return false }
        executableURL = found
        self.arguments = arguments
        #else
        executableURL = envProgram
        self.arguments = [tool] + arguments
        #endif
        return true
    }
}
