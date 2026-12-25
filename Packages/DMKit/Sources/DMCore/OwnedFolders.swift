import Foundation

/// The folders tasks own (plan section 0): deleting a folder task with its files removes the whole
/// folder, so nothing else may be put inside one. A folder no task owns (one the user made, or one a
/// removed task left behind) is free to use as a category.
public struct OwnedFolders: Sendable {
    /// Folder (relative to the downloads root or its place, folded) -> the title of the task that owns it.
    private var owners: [String: String] = [:]

    public init(tasks: [DownloadTask]) {
        for task in tasks where task.kind == .folder {
            if let folder = task.folderName { add(folder, in: task.directory, of: task.outside, title: task.title) }
        }
    }

    private mutating func add(_ folder: String, in directory: String?, of place: UUID?, title: String) {
        guard !folder.isEmpty else { return }
        owners[Self.root(place) + Self.key((directory ?? "") + "/" + folder)] = title
    }

    private static func root(_ place: UUID?) -> String { place.map { $0.uuidString + ":" } ?? "" }

    /// Two spellings of one folder: the disk may ignore case, and does not tell an accented letter from the letter + its accent.
    private static func key(_ path: String) -> String {
        FileNames.sanitizePath(path).precomposedStringWithCanonicalMapping.lowercased()
    }

    /// The title of the task whose folder `directory` is, or is inside of; nil when it is free (the
    /// downloads root always is).
    public func owner(of directory: String?, in place: UUID? = nil) -> String? {
        guard !owners.isEmpty else { return nil }
        var parts = Self.key(directory ?? "").split(separator: "/")
        while !parts.isEmpty {
            if let title = owners[Self.root(place) + parts.joined(separator: "/")] { return title }
            parts.removeLast()
        }
        return nil
    }
}

/// The folder picked for a task belongs to another one.
public struct FolderOwnedError: LocalizedError, Equatable {
    public var folder: String
    public var owner: String

    public var errorDescription: String? {
        L("\"\(folder)\" is the folder of the task \"\(owner)\" and is deleted when that task and its files are. Choose another folder.")
    }
}

extension TaskStore {
    public var ownedFolders: OwnedFolders { OwnedFolders(tasks: tasks) }
}
