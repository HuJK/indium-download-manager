import DMCore
import Foundation

extension DownloadTask {
    /// The finished file (file task) or folder (folder task), if it exists on disk.
    func openURL(in layout: StorageLayout) -> URL? {
        let url: URL?
        if kind == .folder, let folder = folderName {
            url = layout.directory(directory, in: outside).appendingPathComponent(folder)
        } else {
            url = entries.first?.savedPath.map { layout.root(outside).appendingPathComponent($0) }
        }
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}

/// What the user does with the files of a task.
extension AppModel {
    func files(of id: UUID) -> TaskFiles? { store.task(id).map { TaskFiles($0) } }

    /// Where the user finds a file or a folder of the list; nil while there is none.
    func place(of item: TaskFiles.Item, in owner: UUID) -> URL? {
        if let file = item.file { return store.task(file.task).flatMap { coordinator.finishedFile(file.entry, of: $0) } }
        guard let folder = folder(of: owner)?.appendingPathComponent(item.path, isDirectory: true), FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return folder
    }

    private func folder(of id: UUID) -> URL? {
        store.task(id).flatMap { $0.kind == .folder && $0.folderName != nil ? coordinator.folder(for: $0) : nil }
    }

    func move(_ from: IndexSet, to: Int, in folder: String, of owner: UUID) {
        if let files = files(of: owner) { store.update(owner) { $0.fileOrder = files.moved(from, to: to, in: folder) } }
    }

    func rename(_ item: TaskFiles.Item, to name: String, in owner: UUID) {
        do {
            if let file = item.file { return try coordinator.renameFile(file.entry.id, of: file.task, to: name) }
            try coordinator.renameFolder(item.path, of: owner, to: name)
        } catch { showBanner(error.localizedDescription) }
    }

    func delete(_ item: TaskFiles.Item, in owner: UUID) {
        let files = item.file.map { [$0] } ?? files(of: owner)?.all(in: item.path).compactMap(\.file) ?? []
        for (task, files) in Dictionary(grouping: files, by: \.task) { coordinator.deleteFiles(Set(files.map(\.entry.id)), of: task) }
    }

    /// The task has nothing else, and goes with it.
    func isAll(_ item: TaskFiles.Item, of owner: UUID) -> Bool {
        let all = files(of: owner)?.all(in: "").compactMap(\.file).count ?? 0
        return (item.file.map { _ in 1 } ?? files(of: owner)?.all(in: item.path).compactMap(\.file).count ?? 0) == all
    }

    private func inside(_ item: TaskFiles.Item, of owner: UUID) -> [TaskFiles.File] { item.file.map { [$0] } ?? files(of: owner)?.all(in: item.path).compactMap(\.file) ?? [] }

    func canChange(_ item: TaskFiles.Item, in owner: UUID) -> Bool { inside(item, of: owner).allSatisfy { coordinator.canChange($0.entry.id, of: $0.task) } }
    func canDelete(_ item: TaskFiles.Item, in owner: UUID) -> Bool { inside(item, of: owner).allSatisfy { coordinator.canDelete($0.entry.id, of: $0.task) } }

    /// Whether the user wants it before the others; nil: that makes no difference any more.
    func isFirst(_ item: TaskFiles.Item, in owner: UUID) -> Bool? {
        let left = inside(item, of: owner).filter { $0.entry.savedPath == nil && $0.entry.state != .completed }
        guard !left.isEmpty, files(of: owner)?.all(in: "").compactMap(\.file).count ?? 0 > 1 else { return nil }
        return left.allSatisfy { store.task($0.task)?.filesFirst?.contains($0.entry.id) == true }
    }
    func setFirst(_ item: TaskFiles.Item, _ isFirst: Bool, in owner: UUID) {
        for (task, files) in Dictionary(grouping: inside(item, of: owner), by: \.task) { coordinator.setFirst(Set(files.map(\.entry.id)), isFirst, of: task) }
    }

    func canFetchAgain(_ item: TaskFiles.Item, in owner: UUID) -> Bool {
        let all = Dictionary(grouping: inside(item, of: owner), by: \.task)
        return !all.isEmpty && all.allSatisfy { coordinator.canFetchAgain(Set($1.map(\.entry.id)), of: $0) }
    }
    func fetchAgain(_ item: TaskFiles.Item, in owner: UUID) {
        for (task, files) in Dictionary(grouping: inside(item, of: owner), by: \.task) { coordinator.fetchAgain(Set(files.map(\.entry.id)), of: task) }
    }

    /// Finished, or an engine that lets it be read on the way.
    func canPlay(_ item: TaskFiles.Item) -> Bool {
        guard let file = item.file, MediaKind(item.name) != nil, let task = store.task(file.task) else { return false }
        if coordinator.finishedFile(file.entry, of: task) != nil { return true }
        return file.entry.state != .needsUser && coordinator.playsUnfinished(file.entry.id, in: file.task)
    }

    /// Its turn may come: film or sound that is here, or on its way.
    func mayPlay(_ item: TaskFiles.Item) -> Bool {
        guard let file = item.file, MediaKind(item.name) != nil else { return false }
        return file.entry.savedPath != nil || ![.failed, .needsUser].contains(file.entry.state)
    }
}
