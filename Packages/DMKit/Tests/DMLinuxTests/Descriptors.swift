@testable import DMLinux
import Foundation
#if canImport(WinSDK)
import WinSDK
#elseif canImport(Android)
import Android
#endif

/// A file for the programs of a container to write to, as the library takes one.
func descriptor(writing file: URL) throws -> Int32 {
    #if os(Windows)
    var fd: Int32 = -1
    guard _sopen_s(&fd, file.path, _O_WRONLY | _O_CREAT | _O_BINARY | _O_NOINHERIT, _SH_DENYNO, _S_IREAD | _S_IWRITE) == 0 else { throw LinuxError(2, file.path) }
    #else
    let fd = open(file.path, O_WRONLY | O_CREAT, 0o644)
    guard fd >= 0 else { throw LinuxError(2, file.path) }
    #endif
    return fd
}

func closeDescriptor(_ fd: Int32) {
    #if os(Windows)
    _ = _close(fd)
    #else
    _ = close(fd)
    #endif
}

/// Whose the host's files are to a container: the user the app runs as. Windows has no numbers for that.
var hostOwner: String {
    #if os(Windows)
    "0:0"
    #else
    "\(getuid()):\(getgid())"
    #endif
}

/// Says a word to a container's port and returns all it answers.
func talk(_ fd: Int32, _ word: String) throws -> String {
    var answer = Data()
    #if os(Windows)
    let connection = SOCKET(fd)
    defer { closesocket(connection) }
    let sent = word.withCString { send(connection, $0, Int32(strlen($0)), 0) }
    guard sent > 0 else { throw LinuxError(5, word) }
    var chunk = [CChar](repeating: 0, count: 4096)
    while case let count = recv(connection, &chunk, Int32(chunk.count), 0), count > 0 { answer.append(contentsOf: chunk[..<Int(count)].map { UInt8(bitPattern: $0) }) }
    #else
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: Data(word.utf8))
    answer = handle.readDataToEndOfFile()
    #endif
    return String(decoding: answer, as: UTF8.self)
}

/// Sends to a port (if there is anything to send) and returns what comes back first; nil: nothing did in that time.
/// - Parameter host: an IPv4 address; with `v6` it is `::1`.
func askOnce(_ data: Data, host: String = "127.0.0.1", port: UInt16, tcp: Bool, v6: Bool = false, seconds: Double) -> Data? {
    var address = sockaddr_storage()
    withUnsafeMutableBytes(of: &address) {
        $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self)
        if v6 { $0[8 + 15] = 1 } else { for (i, part) in host.split(separator: ".").enumerated() where i < 4 { $0[4 + i] = UInt8(part) ?? 0 } }
    }
    let family = v6 ? AF_INET6 : AF_INET, size = v6 ? 28 : 16
    address.ss_family = .init(family)
    var buffer = [UInt8](repeating: 0, count: 4096)
    #if os(Windows)
    let handle = socket(family, tcp ? SOCK_STREAM : SOCK_DGRAM, 0)
    defer { closesocket(handle) }
    var wait = DWORD(seconds * 1000)
    _ = withUnsafePointer(to: &wait) { $0.withMemoryRebound(to: CChar.self, capacity: 4) { setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, $0, 4) } }
    guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(handle, $0, Int32(size)) } }) == 0,
          data.isEmpty || data.withUnsafeBytes({ send(handle, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count), 0) }) == Int32(data.count) else { return nil }
    let count = buffer.withUnsafeMutableBytes { Int(recv(handle, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count), 0)) }
    #else
    #if canImport(Glibc)
    let handle = socket(family, Int32((tcp ? SOCK_STREAM : SOCK_DGRAM).rawValue), 0)
    #else
    let handle = socket(family, tcp ? SOCK_STREAM : SOCK_DGRAM, 0)
    #endif
    defer { close(handle) }
    var wait = timeval(tv_sec: .init(seconds), tv_usec: .init((seconds - seconds.rounded(.down)) * 1_000_000))
    setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(handle, $0, socklen_t(size)) } }) == 0,
          data.isEmpty || data.withUnsafeBytes({ send(handle, $0.baseAddress!, $0.count, 0) }) == data.count else { return nil }
    let count = recv(handle, &buffer, buffer.count, 0)
    #endif
    return count > 0 ? Data(buffer[..<count]) : nil
}
