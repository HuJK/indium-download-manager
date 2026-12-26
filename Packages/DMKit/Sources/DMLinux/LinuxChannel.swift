import DMCore
import DMRuntime
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#elseif canImport(Android)
import Android
#endif

// The connection's descriptor in each system's words. Outside the class: there the names are its own.
#if os(Windows)
// The library gives a SOCKET as an int; Windows keeps them small enough for it.
private func readSome(_ fd: Int32, _ chunk: inout [UInt8]) -> Int {
    chunk.withUnsafeMutableBytes { Int(recv(SOCKET(fd), $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count), 0)) }
}
private func writeSome(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    Int(send(SOCKET(fd), bytes.assumingMemoryBound(to: CChar.self), Int32(min(count, 1 << 20)), 0))
}
private func shutDown(_ fd: Int32) { _ = shutdown(SOCKET(fd), SD_BOTH) }
private func closeSocket(_ fd: Int32) { _ = closesocket(SOCKET(fd)) }
#else
private func readSome(_ fd: Int32, _ chunk: inout [UInt8]) -> Int { read(fd, &chunk, chunk.count) }
private func writeSome(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { write(fd, bytes, count) }
private func shutDown(_ fd: Int32) { _ = shutdown(fd, Int32(SHUT_RDWR)) }
private func closeSocket(_ fd: Int32) { _ = close(fd) }
#endif

/// The line protocol between the app and a Linux daemon: one JSON object per line, both ways, over a vsock connection to the
/// port the plugin declared. Only the app can open one, and a port is the container's own (plan section 13).
final class LinuxChannel: @unchecked Sendable {
    private let fd: Int32
    private let writes = DispatchQueue(label: "indium.linux.channel.write")
    private let lock = NSLock()
    private var closed = false
    /// The reading thread closes the socket when it ends.
    private var reading = false
    /// Lines longer than this end the connection.
    static let maxLine = 32 << 20

    private init(fd: Int32) { self.fd = fd }

    /// Connects to a container's port, trying again while the daemon is still starting.
    static func connect(_ container: Int32, port: Int, timeout: TimeInterval, alive: @escaping @Sendable () async -> Bool) async throws -> LinuxChannel {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let fd = LinuxBackend.shared.connect(container, port: port) { return LinuxChannel(fd: fd) }
            guard await alive() else { throw UserFacingError(L("The Linux plug-in ended before accepting connections")) }
            guard Date() < deadline else { throw UserFacingError(L("The Linux plug-in isn't accepting connections on port \(port)")) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Reads lines on a thread of its own until the connection ends; `message` and `ended` run on
    /// the main actor, in order.
    func receive(message: @escaping @MainActor (JSHostValue) -> Void, ended: @escaping @MainActor () -> Void) {
        lock.withLock { reading = true }
        let thread = Thread { [self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 65536)
            reading: while true {
                let n = readSome(fd, &chunk)
                if n <= 0 { break }
                buffer.append(contentsOf: chunk[0..<n])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard !line.isEmpty, let value = try? JSHostValue.parse(Data(line)) else { continue }
                    DispatchQueue.main.async { MainActor.assumeIsolated { message(value) } }
                }
                if buffer.count > Self.maxLine { break reading }
            }
            lock.withLock { closed = true }
            shutDown(fd)
            // Writes queued before this point finish first.
            writes.async { [fd] in closeSocket(fd) }
            DispatchQueue.main.async { MainActor.assumeIsolated { ended() } }
        }
        thread.name = "indium.linux.channel.read"
        thread.start()
    }

    func send(_ value: JSHostValue) {
        var data = Data(value.jsonString.utf8)
        data.append(0x0A)
        writes.async { [self] in
            guard !lock.withLock({ closed }) else { return }
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = writeSome(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n <= 0 { return }
                    offset += n
                }
            }
        }
    }

    func close() {
        let (first, reader) = lock.withLock { () -> (Bool, Bool) in
            defer { closed = true }
            return (!closed, reading)
        }
        guard first else { return }
        shutDown(fd)
        if !reader { writes.async { [fd] in closeSocket(fd) } }
    }
}
