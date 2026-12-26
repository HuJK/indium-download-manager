import Foundation

/// The place of a test's source, for tests that read files of the repository. A test may run on another machine than
/// it was built on (an Android device): INDIUM_SOURCES is where that one has its copy of the repository.
/// Call it with `#filePath`.
public func sourceFile(_ path: String) -> URL {
    let file = URL(fileURLWithPath: path)
    guard let copy = ProcessInfo.processInfo.environment["INDIUM_SOURCES"] else { return file }
    // This file is Packages/DMKit/Sources/DMTestSupport/SourceFolder.swift.
    let top = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    guard file.path.hasPrefix(top.path + "/") else { return file }
    return URL(fileURLWithPath: copy).appendingPathComponent(String(file.path.dropFirst(top.path.count + 1)))
}

/// What starts the programs a test needs (go, tar), by their names. Android keeps it elsewhere, and has them from
/// Android/scripts/test-tools.sh.
public let envProgram = URL(fileURLWithPath: ["/usr/bin/env", "/system/bin/env"].first { FileManager.default.fileExists(atPath: $0) } ?? "/usr/bin/env")
