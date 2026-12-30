import Foundation

/// The files in which the app remembers what the user chose, and how far everything is. What cannot be written now, with
/// the disk full, is kept, written as soon as it can be, and somebody hears of it (`onTrouble`).
public final class Records: @unchecked Sendable {
    public static let shared = Records()

    private struct Unsaved {
        var data: Data
        /// Its folder is there: once that is gone, nobody wants the file any more.
        var hasFolder: Bool
    }

    private let lock = NSLock()
    private var unsaved: [URL: Unsaved] = [:]
    private var isTrying = false
    private var told = Date.distantPast
    private let pause, silence: TimeInterval
    private let write: @Sendable (Data, URL) throws -> Void
    private var _onTrouble: (@Sendable (String) -> Void)?

    /// Called with the reason when something cannot be written; again only after a while.
    public var onTrouble: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onTrouble } }
        set { lock.withLock { _onTrouble = newValue } }
    }

    /// - Parameters:
    ///   - pause: between two tries.
    ///   - silence: nobody has to hear of the same thing more often.
    public init(pause: TimeInterval = 10, silence: TimeInterval = 600, write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(whole: $1) }) {
        (self.pause, self.silence, self.write) = (pause, silence, write)
    }

    public func keep(_ value: some Encodable, in file: URL) {
        do { keep(data: try JSONEncoder().encode(value), in: file) } catch { NSLog("[records] \(file.lastPathComponent): \(error)") }
    }

    public func keep(data: Data, in file: URL) {
        let folder = file.deletingLastPathComponent()
        let (trouble, tell) = lock.withLock { () -> (Error?, ((String) -> Void)?) in
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try write(data, file)
                unsaved[file] = nil
                return (nil, nil)
            } catch {
                unsaved[file] = Unsaved(data: data, hasFolder: FileManager.default.fileExists(atPath: folder.path))
                if !isTrying {
                    isTrying = true
                    Task.detached { [self] in await tryAgain() }
                }
                guard told.addingTimeInterval(silence) < Date() else { return (error, nil) }
                told = Date()
                return (error, _onTrouble)
            }
        }
        guard let trouble else { return }
        NSLog("[records] \(file.lastPathComponent) cannot be written: \(trouble)")
        tell?(trouble.told)
    }

    /// What was kept last, also while it is not in the file.
    public func data(_ file: URL) -> Data? { lock.withLock { unsaved[file]?.data } ?? (try? Data(contentsOf: file)) }

    public func remove(_ file: URL) {
        lock.withLock {
            unsaved[file] = nil
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func tryAgain() async {
        while true {
            try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            let isDone = lock.withLock { () -> Bool in
                for (file, left) in unsaved {
                    let folder = file.deletingLastPathComponent()
                    if left.hasFolder, !FileManager.default.fileExists(atPath: folder.path) {
                        unsaved[file] = nil
                        continue
                    }
                    do {
                        // (Not one that was there: it may go just now, and would come back.)
                        if !left.hasFolder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                        try write(left.data, file)
                        unsaved[file] = nil
                    } catch { break }
                }
                if unsaved.isEmpty { isTrying = false }
                return unsaved.isEmpty
            }
            if isDone { return }
        }
    }

    /// Foundation's error, or the system's in it.
    static func isFull(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.Code.fileWriteOutOfSpace.rawValue { return true }
        #if os(Windows)
        let full = [ENOSPC]
        #else
        let full = [ENOSPC, EDQUOT]
        #endif
        if error.domain == NSPOSIXErrorDomain, full.contains(Int32(error.code)) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isFull) ?? false
    }
}

extension Error {
    /// What the user reads of it. The systems have many names for a full disk.
    var told: String { Records.isFull(self) ? L("Not enough space") : localizedDescription }
}
