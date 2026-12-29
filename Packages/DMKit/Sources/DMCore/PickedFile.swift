import Foundation

/// A file the user picked for a task (user decision 2026-12-24): the app copied it at once, and the original is left
/// alone. An engine gets this in place of an address, and asks it for what it needs. The copy goes with the task that is
/// made of it, or when nobody wants it; after a restart of the app the engine is given another one for the same copy.
@MainActor
public final class PickedFile: TaskHandle {
    public let kind = TaskHandleKind.file, canWait = true
    public let engine: EngineRef
    public nonisolated let name: String
    public nonisolated let size: Int64
    /// A media type, when its ending has one.
    public nonisolated let type: String?
    /// The copy.
    public private(set) var file: URL
    /// A task has it: it goes with the task.
    private var isTaken = false

    /// The most that is read at once.
    public nonisolated static let largestPiece = 16 << 20

    /// - Parameter file: the copy, in a folder of its own.
    public init(_ file: URL, engine: EngineRef, type: String? = nil) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw UserFacingError(L("\"\(file.lastPathComponent)\" is not a file")) }
        self.file = file
        self.engine = engine
        self.type = type
        name = file.lastPathComponent
        size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func stringify() -> String { name + "\n" + ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    public var request: TaskRequest { .picked(name) }
    public var gone: String? { FileManager.default.fileExists(atPath: file.path) ? nil : L("The file is no longer there. Pick it again") }

    public func release() {
        guard !isTaken else { return }
        isTaken = true
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
    /// A task keeps the file it was made of, whatever its engine makes of it.
    public func discard() {}

    /// So much of it from a place on; less at its end, nothing after it.
    public nonisolated func read(_ offset: Int64, _ length: Int, from file: URL) throws -> Data {
        guard offset >= 0, length >= 0, length <= Self.largestPiece else { throw UserFacingError("read: an offset, and a length of at most \(Self.largestPiece) bytes") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: length) ?? Data()
    }

    public func read(_ offset: Int64, _ length: Int) throws -> Data { try read(offset, length, from: file) }

    /// Puts a copy into a task's folder.
    public func save(_ path: String, in folder: URL) throws {
        let target = try EngineFolder.url(path, in: folder, making: true), fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.copy(whole: file, to: target)
    }

    /// The task has it now.
    func move(to folder: URL) throws {
        let fm = FileManager.default, old = file.deletingLastPathComponent()
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: old, to: folder)
        file = folder.appendingPathComponent(name)
        isTaken = true
    }

    /// The copy a task has.
    init?(of folder: URL, engine: EngineRef) {
        guard let name = try? FileManager.default.contentsOfDirectory(atPath: folder.path).first(where: { !$0.hasPrefix(".") }) else { return nil }
        file = folder.appendingPathComponent(name)
        self.name = name
        self.engine = engine
        type = nil
        size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
        isTaken = true
    }
}

extension StorageLayout {
    /// The files tasks were made of, each in its task's folder.
    public var pickedDir: URL { supportRoot.appendingPathComponent("Picked", isDirectory: true) }
    func pickedFolder(of task: UUID) -> URL { pickedDir.appendingPathComponent(task.uuidString, isDirectory: true) }
}
