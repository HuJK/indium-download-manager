import Foundation
#if canImport(Android)
import Android
#endif

/// Lets nobody write in a folder, or everybody again. False: this user can write everywhere (root).
@discardableResult
public func setReadOnly(_ folder: URL, _ on: Bool) throws -> Bool {
    #if os(Windows)
    // What the folder's attributes say of writing is about the folder itself there, not what is in it.
    let process = Process(), windows = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
    process.executableURL = URL(fileURLWithPath: windows + "\\System32\\icacls.exe")
    let everyone = "*S-1-1-0"
    process.arguments = [folder.path.replacingOccurrences(of: "/", with: "\\")] + (on ? ["/deny", everyone + ":(W)"] : ["/remove:d", everyone])
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteNoPermission) }
    return true
    #else
    guard getuid() != 0 else { return false }
    try FileManager.default.setAttributes([.posixPermissions: on ? 0o555 : 0o755], ofItemAtPath: folder.path)
    return true
    #endif
}
