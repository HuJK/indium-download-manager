import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

public extension Data {
    /// This becomes all there is in a file, or the file stays as it was. On Windows it is tried again when another program has the file
    /// for itself just then, as `URL.patiently` does: most of these are written again and again, and nobody looks whether it worked.
    /// On Linux and Android nobody waits for the disk, as Foundation would: that takes a second on a busy one, and much of
    /// this is written on the main thread.
    func write(whole file: URL) throws {
        #if os(Linux) || os(Android)
        try writeWithoutWaiting(file)
        #else
        #if os(Windows)
        for _ in 0..<10 {
            do { return try write(to: file, options: .atomic) } catch let error as CocoaError where [.fileWriteNoPermission, .fileWriteUnknown].contains(error.code) {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        #endif
        try write(to: file, options: .atomic)
        #endif
    }

    #if os(Linux) || os(Android)
    private func writeWithoutWaiting(_ file: URL) throws {
        let made = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).new").path
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO, userInfo: [NSFilePathErrorKey: file.path]) }
        let handle = open(made, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard handle >= 0 else { throw failure() }
        do {
            // Whoever could read the old one can read this one, and nobody else.
            var old = stat()
            if stat(file.path, &old) == 0 { fchmod(handle, old.st_mode & 0o7777) }
            try withUnsafeBytes { bytes in
                var done = 0
                while done < bytes.count {
                    #if canImport(Glibc)
                    let count = Glibc.write(handle, bytes.baseAddress! + done, bytes.count - done)
                    #else
                    let count = Android.write(handle, bytes.baseAddress! + done, bytes.count - done)
                    #endif
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw failure() }
                    done += count
                }
            }
            guard rename(made, file.path) == 0 else { throw failure() }
        } catch {
            close(handle)
            unlink(made)
            throw error
        }
        Settling.shared.add(handle, file.path)
    }
    #endif
}

public extension FileManager {
    /// `copyItem`, and the copy is ours, whoever has the first one. Foundation on Linux and Android would give the copy of a folder to the
    /// first one's owner, which only root may: and what an installed app brings with it is root's.
    func copy(ours source: URL, to target: URL) throws {
        #if os(Linux) || os(Android)
        guard try attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeDirectory else { return try copyItem(at: source, to: target) }
        try createDirectory(at: target, withIntermediateDirectories: false)
        for name in try contentsOfDirectory(atPath: source.path) {
            try copy(ours: source.appendingPathComponent(name), to: target.appendingPathComponent(name))
        }
        #else
        try copyItem(at: source, to: target)
        #endif
    }
}

#if !os(Windows)
/// (In a `FileHandle`, `close` is its own.)
private func closes(_ descriptor: Int32) -> Bool { close(descriptor) == 0 }
#endif

public extension FileHandle {
    /// Throws when there was no room for what was written. Some disks say it only when a file is closed, and until then every write
    /// goes well: a card in Android, a folder on a server. It does not wait for the disk itself.
    func settle() throws {
        #if !os(Windows)
        // Closed is a second descriptor of the same file: a `FileHandle` that could not be closed would try it again later.
        let second = dup(fileDescriptor)
        guard second < 0 || !closes(second) else { return }
        let why = POSIXErrorCode(rawValue: errno) ?? .EIO
        throw why == .ENOSPC ? CocoaError(.fileWriteOutOfSpace) : POSIXError(why)
        #endif
    }
}

#if os(Linux) || os(Android)
/// Files that were written, on their way to the disk: only the newest of each.
private final class Settling: @unchecked Sendable {
    static let shared = Settling()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "org.hujk.indium.settling", qos: .utility)
    private var waiting: [String: Int32] = [:]
    private var isBusy = false

    func add(_ handle: Int32, _ path: String) {
        let (old, begins) = lock.withLock { () -> (Int32?, Bool) in
            defer { isBusy = true }
            return (waiting.updateValue(handle, forKey: path), !isBusy)
        }
        if let old { close(old) }
        if begins { queue.async { self.run() } }
    }

    private func run() {
        while let handle = lock.withLock({ () -> Int32? in
            let next = waiting.popFirst()?.value
            if next == nil { isBusy = false }
            return next
        }) {
            fsync(handle)
            close(handle)
        }
    }
}
#endif
