import Foundation

/// What a container's programs print, on its way to the app. The Linux library takes a descriptor to write to, on Windows one
/// of the C runtime's, which a `Pipe` there does not have.
final class OutputPipe: @unchecked Sendable {
    /// Where the programs write. The library makes a copy of its own.
    let writer: Int32
    private let lock = NSLock()
    private var isClosed = false

    /// When the programs have theirs, or will not come.
    func closeWriter() {
        let first = lock.withLock { () -> Bool in
            defer { isClosed = true }
            return !isClosed
        }
        if first { end() }
    }

    #if os(Windows)
    private let reader: Int32

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard _pipe(&ends, 65536, _O_BINARY | _O_NOINHERIT) == 0 else { throw LinuxError(24) }
        (reader, writer) = (ends[0], ends[1])
    }

    deinit { _close(reader) }

    /// The next of it, waiting for some; nil once nobody can write any more.
    func read() -> Data? {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let count = _read(reader, &chunk, UInt32(chunk.count))
        return count > 0 ? Data(chunk[..<Int(count)]) : nil
    }

    private func end() { _close(writer) }
    #else
    private let pipe = Pipe()

    init() throws { writer = pipe.fileHandleForWriting.fileDescriptor }

    /// The next of it, waiting for some; nil once nobody can write any more.
    func read() -> Data? {
        let chunk = pipe.fileHandleForReading.availableData
        return chunk.isEmpty ? nil : chunk
    }

    private func end() { try? pipe.fileHandleForWriting.close() }
    #endif
}
