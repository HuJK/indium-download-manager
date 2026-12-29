import Foundation

/// The files of a task as its page lists them: folders one can go into, and the order the user gave them, which is the
/// app's alone (user decision 2026-12-24).
public struct TaskFiles: Hashable, Sendable {
    public struct File: Hashable, Sendable {
        public var task: UUID
        public var entry: TaskEntry
    }

    public struct Item: Identifiable, Hashable, Sendable {
        /// The entry's id, or a folder's path with "/" at its end: what the order is kept in.
        public var id: String
        public var name: String
        /// Inside the task's folder.
        public var path: String
        /// Nil: a folder.
        public var file: File?

        public var isFolder: Bool { file == nil }
    }

    private var files: [(path: [String], file: File)] = []
    private var order: [String: Int]

    public init(_ task: DownloadTask) {
        order = Dictionary((task.fileOrder ?? []).enumerated().map { ($1, $0) }) { first, _ in first }
        files = task.entries.map { entry in
            let name = entry.name.isEmpty ? FileNames.name(from: entry.request.url) ?? entry.request.url.lastPathComponent : entry.name
            return (entry.path.split(separator: "/").map(String.init) + [name], File(task: task.id, entry: entry))
        }
    }

    /// What is in a folder ("" is the task's own): folders first, then files, unless the user put them another way.
    public func items(in folder: String = "") -> [Item] {
        let above = folder.split(separator: "/").map(String.init)
        var folders: [Item] = [], here: [Item] = [], seen = Set<String>()
        for (path, file) in files where path.count > above.count && path.starts(with: above) {
            let name = path[above.count], place = (above + [name]).joined(separator: "/")
            if path.count == above.count + 1 {
                here.append(Item(id: file.entry.id.uuidString, name: name, path: place, file: file))
            } else if seen.insert(name).inserted {
                folders.append(Item(id: place + "/", name: name, path: place))
            }
        }
        let all = folders + here
        guard !order.isEmpty else { return all }
        return all.enumerated().sorted { (order[$0.element.id] ?? .max, $0.offset) < (order[$1.element.id] ?? .max, $1.offset) }.map(\.element)
    }

    /// Every file in a folder and the folders in it, as they come in the lists.
    public func all(in folder: String = "") -> [Item] { items(in: folder).flatMap { $0.isFolder ? all(in: $0.path) : [$0] } }

    /// The order to keep once the user moved rows of one folder.
    public func moved(_ from: IndexSet, to: Int, in folder: String = "") -> [String] {
        var ids = items(in: folder).map(\.id)
        let moving = from.map { ids[$0] }, place = to - from.filter { $0 < to }.count
        for index in from.reversed() { ids.remove(at: index) }
        ids.insert(contentsOf: moving, at: place)
        let kept = order.sorted { $0.value < $1.value }.map(\.key).filter { !ids.contains($0) }
        return kept + ids
    }

    public static func == (a: TaskFiles, b: TaskFiles) -> Bool { a.order == b.order && a.files.map(\.file) == b.files.map(\.file) && a.files.map(\.path) == b.files.map(\.path) }
    public func hash(into hasher: inout Hasher) { hasher.combine(files.map(\.path)) }
}

/// Why a file could not be renamed.
public enum FileNameError: Error, LocalizedError, Equatable {
    case empty
    case taken(String)
    case unfinished

    public var errorDescription: String? {
        switch self {
        case .empty: L("The name can't be empty")
        case .taken(let name): L("\"\(name)\" already exists")
        case .unfinished: L("The file can be renamed once it is finished")
        }
    }
}

extension TaskCoordinator {
    /// Where a finished file is.
    public func finishedFile(_ entry: TaskEntry, of task: DownloadTask) -> URL? {
        guard let saved = entry.savedPath, let layout else { return nil }
        let file = layout.root(for: task).appendingPathComponent(saved)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// Gives a file of a task another name.
    public func renameFile(_ entryID: UUID, of taskID: UUID, to name: String) throws {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { return }
        let name = FileNames.sanitize(name.trimmingCharacters(in: .whitespacesAndNewlines), fallback: "")
        guard !name.isEmpty else { throw FileNameError.empty }
        guard name != entry.name else { return }
        try move(entry, of: task, to: entry.path.isEmpty ? name : entry.path + "/" + name)
    }

    /// Gives a folder in a task's folder another name: every file in it moves.
    public func renameFolder(_ path: String, of taskID: UUID, to name: String) throws {
        let name = FileNames.sanitize(name.trimmingCharacters(in: .whitespacesAndNewlines), fallback: "")
        guard !name.isEmpty else { throw FileNameError.empty }
        let above = path.split(separator: "/").dropLast().joined(separator: "/")
        let target = above.isEmpty ? name : above + "/" + name
        guard target != path else { return }
        guard let task = store.task(taskID) else { return }
        if task.entries.contains(where: { $0.path == target || $0.path.hasPrefix(target + "/") || $0.innerPath == target }) { throw FileNameError.taken(name) }
        for entry in task.entries where entry.path == path || entry.path.hasPrefix(path + "/") {
            try move(entry, of: task, to: target + entry.innerPath.dropFirst(path.count))
        }
    }

    private func move(_ entry: TaskEntry, of task: DownloadTask, to path: String) throws {
        let parts = path.split(separator: "/").map(String.init), name = parts.last ?? path
        if task.entries.contains(where: { $0.id != entry.id && $0.innerPath.lowercased() == path.lowercased() }) { throw FileNameError.taken(name) }
        // The name of a one-file task's file is the task's to give until the file is placed.
        if task.canMove { return try edit(task.id, TaskPlacement(title: task.hasOwnTitle ? nil : name, name: name, directory: task.directory, outside: task.outside)) }
        var saved = entry.savedPath, from: URL?, to: URL?
        if let old = saved, let layout {
            // The file may be called otherwise than its entry ("a (1).mp4"): what counts is where it is.
            let base = old.split(separator: "/").dropLast(entry.path.split(separator: "/").count + 1).map(String.init)
            saved = (base + parts).joined(separator: "/")
            from = layout.root(for: task).appendingPathComponent(old)
            to = layout.root(for: task).appendingPathComponent(saved!)
            if let from, let to, FileManager.default.fileExists(atPath: to.path), from.path.lowercased() != to.path.lowercased() { throw FileNameError.taken(name) }
        }
        switch engine(for: task.engine)?.rename(task.id, entry.id, to: path) ?? .refused {
        case .done: break
        case .refused where saved == nil: throw FileNameError.unfinished
        case .app, .refused:
            guard let from, let to else { break }
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try from.move(to: to)
            removeEmptyFolders(from.deletingLastPathComponent(), depth: entry.path.split(separator: "/").count)
        }
        store.update(task.id) { task in
            guard let i = task.entries.firstIndex(where: { $0.id == entry.id }) else { return }
            task.entries[i].name = name
            task.entries[i].path = parts.dropLast().joined(separator: "/")
            task.entries[i].savedPath = saved
            if task.kind != .folder, !task.hasOwnTitle { task.title = name }
        }
    }

    /// Whether the user can rename a file, or take it away (`canDelete`), now.
    public func canChange(_ entryID: UUID, of taskID: UUID) -> Bool {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { return false }
        return entry.savedPath != nil || task.entries.count == 1 || engine(for: task.engine)?.handles.contains(.rename) == true
    }

    public func canDelete(_ entryID: UUID, of taskID: UUID) -> Bool {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.id == entryID }) else { return false }
        return entry.savedPath != nil || task.entries.count == 1 || engine(for: task.engine)?.handles.contains(.leaveOut) == true
    }

    /// Deletes files of a task; the task goes with its last one.
    public func deleteFiles(_ entryIDs: Set<UUID>, of taskID: UUID) {
        guard let task = store.task(taskID) else { return }
        let going = task.entries.filter { entryIDs.contains($0.id) }
        guard !going.isEmpty else { return }
        guard going.count < task.entries.count else { return delete(taskID, deleteFiles: true) }
        let answer = engine(for: task.engine)?.leaveOut(taskID, Set(going.map(\.id))) ?? .refused
        let gone = going.filter { answer != .refused || $0.savedPath != nil }
        if answer != .done, let layout {
            for entry in gone {
                guard let saved = entry.savedPath else { continue }
                let file = layout.root(for: task).appendingPathComponent(saved)
                try? FileManager.default.removeItem(at: file)
                removeEmptyFolders(file.deletingLastPathComponent(), depth: entry.path.split(separator: "/").count)
            }
        }
        let ids = Set(gone.map(\.id))
        store.update(taskID) { task in
            task.entries.removeAll { ids.contains($0.id) }
            task.leftOut = (task.leftOut ?? []) + gone.map(\.innerPath)
        }
    }

    private func removeEmptyFolders(_ folder: URL, depth: Int) {
        var folder = folder
        for _ in 0..<depth {
            guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true else { return }
            try? FileManager.default.removeItem(at: folder)
            folder.deleteLastPathComponent()
        }
    }
}
