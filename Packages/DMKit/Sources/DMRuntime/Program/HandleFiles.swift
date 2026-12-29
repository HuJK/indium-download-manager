import DMCore
import Foundation

/// The files and folders a program has, by their ids. Every way to them asks here, every time: the functions of `file` and
/// `folder`, the shorter ways some environments have to those, and a mount. So all of them end together, and none of them may
/// do more than another.
package final class HandleFiles: @unchecked Sendable {
    package struct Item {
        package var kind: HandleKind
        package var writable = false
        /// For a file: its name, in a folder of its own.
        package var name: String?
        /// Where the folder is now; nil: its disk is not connected.
        package var folder: @Sendable () -> URL?

        package init(kind: HandleKind, writable: Bool = false, name: String? = nil, folder: @escaping @Sendable () -> URL?) {
            self.kind = kind
            self.writable = writable
            self.name = name
            self.folder = folder
        }
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]
    /// Told when something is not the program's any more: where its environment shows it, it has to go.
    @MainActor package var gone: ((String) -> Void)?

    package init() {}

    package subscript(_ id: String) -> Item? { lock.withLock { items[id] } }
    package func give(_ id: String, _ item: Item) { lock.withLock { items[id] = item } }

    /// It is not the program's any more.
    @MainActor
    package func take(_ id: String) {
        lock.withLock { items[id] = nil }
        gone?(id)
    }

    /// Where a file or a folder is now.
    package func place(_ id: String, writing: Bool = false) throws -> (item: Item, folder: URL) {
        guard let item = self[id] else { throw JSHostError("InvalidStateError", "it is gone") }
        guard let folder = item.folder() else { throw JSHostError("InvalidStateError", "this folder is not there: its disk is not connected, or it was deleted") }
        if writing, !item.writable { throw Self.readOnly }
        return (item, folder)
    }

    package static let readOnly = JSHostError("NotAllowedError", "this can only be read")
    /// The most that is read at once.
    package static let largestPiece = PickedFile.largestPiece

    // MARK: What the functions do

    /// `file.read`, `folder.read`: the bytes themselves.
    package func read(_ kind: HandleKind, _ args: JSHostValue) throws -> Data {
        guard let offset = args["offset"]?.doubleValue.flatMap({ UInt64(exactly: $0) }), let length = args["length"]?.doubleValue.flatMap({ Int(exactly: $0) }),
              (0...Self.largestPiece).contains(length) else { throw JSHostError.typeError("read needs an offset, and a length of at most \(Self.largestPiece) bytes") }
        let (item, folder) = try find(kind, args)
        let url = try inside(folder, item.name ?? args["path"]?.stringValue ?? "")
        guard Self.isFile(url) else { throw Self.missing(args["path"]?.stringValue) }
        return try Self.telling {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: length) ?? Data()
        }
    }

    /// `folder.write`. Without an offset it is the whole file.
    package func write(_ args: JSHostValue, _ data: Data) throws {
        let (_, folder) = try find(.folder, args, writing: true)
        let url = try inside(folder, args["path"]?.stringValue ?? "", making: true), offset = args["offset"]?.doubleValue
        try Self.telling {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let offset else { return try data.write(quickly: url) }
            guard let place = UInt64(exactly: offset) else { throw JSHostError.typeError("the offset is a whole number") }
            if !FileManager.default.fileExists(atPath: url.path) { try Data().write(quickly: url) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: place)
            try handle.write(contentsOf: data)
            try handle.settle()
        }
    }

    /// The other functions of `folder`.
    package func folder(_ operation: String, _ args: JSHostValue) throws -> JSHostValue {
        let changes = ["make", "move", "remove"].contains(operation), path = args["path"]?.stringValue ?? "", fm = FileManager.default
        let (_, folder) = try find(.folder, args, writing: changes)
        switch operation {
        case "info":
            return FolderAbilities(of: folder).wire
        case "list":
            let url = path.split(separator: "/").allSatisfy({ $0 == "." }) ? folder : try inside(folder, path)
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            guard let found = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)) else { throw Self.missing(path) }
            return .array(found.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { one in
                // Links and the like are nothing a program could use.
                guard let values = try? one.resourceValues(forKeys: keys), values.isDirectory == true || values.isRegularFile == true else { return nil }
                return ["name": .string(one.lastPathComponent), "folder": .bool(values.isDirectory == true),
                        "size": values.isDirectory == true ? .null : .number(Double(values.fileSize ?? 0)),
                        "modified": values.contentModificationDate.map { .number($0.timeIntervalSince1970) } ?? .null]
            })
        case "make":
            let url = try inside(folder, path, making: true)
            try Self.telling { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        case "move":
            let from = try inside(folder, path), to = try inside(folder, args["to"]?.stringValue ?? "", making: true)
            guard fm.fileExists(atPath: from.path) else { throw Self.missing(path) }
            try Self.telling {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                // As `rename` does it: a file takes the place of a file.
                if Self.isFile(from), Self.isFile(to), from.path != to.path { try from.takePlace(of: to) } else { try from.move(to: to) }
            }
        case "remove":
            let url = try inside(folder, path)
            guard fm.fileExists(atPath: url.path) else { throw Self.missing(path) }
            // What is in a folder is the user's: it goes only when a program names it.
            if !Self.isFile(url), try !fm.contentsOfDirectory(atPath: url.path).isEmpty { throw JSHostError("InvalidModificationError", "the folder is not empty") }
            try Self.telling { try fm.removeItem(at: url) }
        default: throw JSHostError.typeError("a folder has no function \(operation)")
        }
        return .null
    }

    // MARK: Paths

    private func find(_ kind: HandleKind, _ args: JSHostValue, writing: Bool = false) throws -> (Item, URL) {
        guard let id = args["id"]?.stringValue, self[id]?.kind == kind else { throw kind.gone() }
        let (item, folder) = try place(id, writing: writing)
        return (item, folder)
    }

    private func inside(_ folder: URL, _ path: String, making: Bool = false) throws -> URL {
        do { return try EngineFolder.url(path, in: folder, making: making) } catch let refusal as FolderAbilities.Refusal {
            throw JSHostError.typeError(refusal.description)
        } catch { throw JSHostError.typeError("not a path inside the folder: \(path)") }
    }

    private static func isFile(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    private static func missing(_ path: String?) -> JSHostError { JSHostError("NotFoundError", "there is no \(path ?? "file")") }

    private static func telling<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch let error as JSHostError { throw error } catch { throw JSHostError("Error", error.localizedDescription) }
    }
}
