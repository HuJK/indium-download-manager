import DMCore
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
        #if os(Android)
        // It has few of them. (Elsewhere a test may add a place to PATH after this.)
        guard (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains(where: { FileManager.default.isExecutableFile(atPath: "\($0)/\(tool)") }) else { return false }
        #endif
        executableURL = envProgram
        self.arguments = [tool] + arguments
        #endif
        return true
    }

    /// An archive of what is in a folder, or of some of it, for a container: all of it root's. False: it did not work.
    public static func pack(_ folder: URL, _ names: [String] = ["."], to archive: URL) throws -> Bool {
        let process = Process()
        #if os(Windows)
        // The files there do not say which of them are programs. (And a path as this one makes may be longer than Windows takes any other.)
        let script = """
        import os, sys, tarfile
        out, folder, *names = sys.argv[1:]
        def at(n): return chr(92) * 2 + '?' + chr(92) + os.path.abspath(folder + '/' + n)
        def root(i):
            i.uid = i.gid = 0; i.uname = i.gname = 'root'; i.linkname = i.linkname.replace(chr(92), '/')
            if i.isreg(): i.mode = 0o755 if open(at(i.name), 'rb').read(4) == b'\\x7fELF' else 0o644
            if i.isdir(): i.mode = 0o755
            return i
        with tarfile.open(out, 'w:gz' if out.endswith('gz') else 'w') as t:
            for n in names: t.add(at(n), n, filter=root)
        """
        guard process.set("python", ["-I", "-c", script, archive.path, folder.path] + names) else { return false }
        #else
        #if os(macOS)
        let owner = ["--uid", "0", "--gid", "0"]
        #else
        let owner = ["--owner=0", "--group=0"]
        #endif
        guard process.set("tar", ["--no-xattrs"] + owner + [archive.pathExtension == "gz" ? "-czf" : "-cf", archive.path, "-C", folder.path] + names) else { return false }
        process.environment = ProcessInfo.processInfo.environment.merging(["COPYFILE_DISABLE": "1"]) { $1 }
        #endif
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

/// As in the app: programs in WebAssembly and in the Linux environment cause faults on purpose, and have to get by the one who writes down
/// crashes. (On Windows, where it is asked before it is known whether somebody takes care of one.)
public enum CrashesAreRecorded {
    public static let begin: Void = {
        #if os(Windows)
        try? CrashRecorder.begin(file: FileManager.default.temporaryDirectory.appendingPathComponent("crash-\(ProcessInfo.processInfo.processIdentifier).txt"), about: "tests")
        #endif
    }()
}
