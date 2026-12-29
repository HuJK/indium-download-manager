import Foundation
#if canImport(Android)
import Android
#endif

public enum FileNames {
    /// Makes one path component safe: no separators, no "..", no control characters, not empty.
    public static func sanitize(_ name: String, fallback: String = "file") -> String {
        var cleaned = name.unicodeScalars.map { scalar -> Character in
            if CharacterSet.controlCharacters.contains(scalar) || "/\\:".unicodeScalars.contains(scalar) {
                return "_"
            }
            return Character(scalar)
        }.reduce(into: "") { $0.append($1) }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 200 { cleaned = String(cleaned.prefix(200)) }
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// Sanitizes each component of a relative directory path ("a/b"), dropping "." and "..".
    public static func sanitizePath(_ path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map(String.init)
            .filter { $0 != "." && $0 != ".." && !$0.isEmpty }
            .map { sanitize($0) }
            .joined(separator: "/")
    }

    /// A path inside a task's folder as an engine said it: its files are there under these names. Only what is no plain
    /// relative path is made one.
    public static func kept(_ path: String) -> String {
        path.isEmpty ? "" : (try? EngineFolder.parts(path).joined(separator: "/")) ?? sanitizePath(path)
    }

    /// A file name without its ending ("a.tar.gz" and "a.mp4" are "a"). An ending is letters and digits,
    /// with a letter: "Film 2.0", "Mr. Fox" and "Film.2026" have none.
    public static func stem(_ name: String) -> String {
        let ending = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        guard !stem.isEmpty, (1...8).contains(ending.count), ending.contains(where: \.isLetter),
              ending.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return name }
        return stem.lowercased().hasSuffix(".tar") && stem.count > 4 ? String(stem.dropLast(4)) : stem
    }

    /// The file name a link says itself, or the URL's last path component; nil if it has none.
    public static func name(from url: URL) -> String? {
        if let file = LinkText.file(of: url) { return file.name }
        let last = url.lastPathComponent
        guard !last.isEmpty, last != "/" else { return nil }
        return sanitize(last.removingPercentEncoding ?? last)
    }

    /// Returns `url` if nothing exists there, otherwise "name (1).ext", "name (2).ext", ...
    public static func unique(_ url: URL, fileManager: FileManager = .default) -> URL {
        guard fileManager.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        for i in 1... {
            let candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)")
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }
}

/// On-disk layout. The downloads root is the app's Documents folder, which the Files app shows.
public struct StorageLayout: Sendable {
    public let downloadsRoot: URL
    public let supportRoot: URL
    /// The folders elsewhere that the user saves in.
    public let places: SavePlaces

    public init(downloadsRoot: URL, supportRoot: URL) {
        self.downloadsRoot = downloadsRoot
        self.supportRoot = supportRoot
        places = SavePlaces(file: supportRoot.appendingPathComponent("places.json"))
    }

    public static func standard(fileManager: FileManager = .default) -> StorageLayout {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Indium", isDirectory: true)
        return StorageLayout(downloadsRoot: docs, supportRoot: support)
    }

    public var tasksFile: URL { supportRoot.appendingPathComponent("tasks.json") }
    public var stagingDir: URL { supportRoot.appendingPathComponent("Staging", isDirectory: true) }
    public var resumeDataDir: URL { supportRoot.appendingPathComponent("ResumeData", isDirectory: true) }
    public var pluginsDir: URL { supportRoot.appendingPathComponent("Plugins", isDirectory: true) }
    public var pluginStateDir: URL { supportRoot.appendingPathComponent("PluginState", isDirectory: true) }
    public var marketStateFile: URL { supportRoot.appendingPathComponent("market-state.json") }
    public var marketSourcesFile: URL { supportRoot.appendingPathComponent("markets.json") }
    /// The last verified index of each market (`<market id>.json`), kept until the next fetch.
    public var marketIndexesDir: URL { supportRoot.appendingPathComponent("MarketIndexes", isDirectory: true) }

    public func resumeDataFile(for entryID: UUID) -> URL {
        resumeDataDir.appendingPathComponent(entryID.uuidString + ".resume")
    }

    /// What a task's `directory` and its files' `savedPath` are relative to: the downloads root, or the folder elsewhere the
    /// user picked. A subtask works in a folder apart until its files go to the task it works for.
    public func root(for task: DownloadTask) -> URL {
        guard task.subtask != nil else { return root(task.outside) }
        return staging(for: task).appendingPathComponent("subtasks", isDirectory: true).appendingPathComponent(task.id.uuidString, isDirectory: true)
    }

    /// - Parameter place: of `places`; nil: the downloads root. One that is not connected has a path nothing is at.
    public func root(_ place: UUID?) -> URL { place.map { places.url($0) ?? SavePlaces.nowhere } ?? downloadsRoot }

    /// Where a task's unfinished files are: on the disk they are for.
    public func staging(for task: DownloadTask) -> URL {
        task.outside.map { staging(in: $0, root($0)) } ?? stagingDir
    }

    /// Where files of a task are that are whole and could not get to their place yet, by their ids.
    func kept(_ entryID: UUID, of task: DownloadTask) -> URL {
        staging(for: task).appendingPathComponent("kept", isDirectory: true).appendingPathComponent(task.id.uuidString, isDirectory: true)
            .appendingPathComponent(entryID.uuidString)
    }

    /// The task is done, or gone, or its files are fetched once more.
    func dropKept(of taskID: UUID) {
        for staging in [stagingDir] + places.all.compactMap({ place in places.url(place.id).map { self.staging(in: place.id, $0) } }) {
            try? FileManager.default.removeItem(at: staging.appendingPathComponent("kept", isDirectory: true).appendingPathComponent(taskID.uuidString))
        }
    }

    /// The tasks that have some, on the app's own disk (`tidy` looks after the others).
    var tasksWithKept: [UUID] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stagingDir.appendingPathComponent("kept").path)) ?? []).compactMap(UUID.init(uuidString:))
    }

    /// One for each app that saves there: a disk goes from device to device.
    private func staging(in place: UUID, _ root: URL) -> URL {
        root.appendingPathComponent(SavePlaces.unfinished, isDirectory: true).appendingPathComponent(place.uuidString, isDirectory: true)
    }

    /// Removes what was left unfinished by tasks that are gone (deleted while the disk was not there).
    /// - Parameter known: the ids of tasks, their files and transfers.
    func tidy(_ place: UUID, known: Set<String>) {
        guard let root = places.url(place) else { return }
        let staging = staging(in: place, root), fm = FileManager.default
        let inner = ["tasks", "subtasks", "kept"], folders = inner.map { staging.appendingPathComponent($0) }
        for folder in [staging] + folders {
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where !inner.contains(name) {
                // "<id>.part", "transfer-<id>.part", "<id>", and "._<id>.part", which the system keeps beside one.
                let id = name.replacingOccurrences(of: "transfer-", with: "").drop { "._".contains($0) }.prefix(36)
                if !known.contains(String(id)) { try? fm.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
        for folder in folders + [staging, staging.deletingLastPathComponent()] { folder.removeIfEmpty() }
    }

    /// The folder picked for a task.
    public func directory(for task: DownloadTask) -> URL {
        let path = FileNames.sanitizePath(task.directory ?? "")
        return path.isEmpty ? root(for: task) : root(for: task).appendingPathComponent(path, isDirectory: true)
    }

    /// Deletes what a task has saved: its folder, or its files.
    public func removeFiles(of task: DownloadTask) {
        if task.kind == .folder, let folder = task.folderName {
            directory(for: task).appendingPathComponent(folder).discard()
        } else {
            for case let saved? in task.entries.map(\.savedPath) {
                root(for: task).appendingPathComponent(saved).discard()
            }
        }
    }

    /// A folder the user picked under a root (`a/b`, never above it); the root for nil.
    public func directory(_ relative: String?, in place: UUID? = nil) -> URL {
        let path = FileNames.sanitizePath(relative ?? "")
        return path.isEmpty ? root(place) : root(place).appendingPathComponent(path, isDirectory: true)
    }

    /// A folder directly inside `directory` (the downloads root for nil), or nil for a name that would
    /// point anywhere else (empty, ".", "..", or with a separator).
    public func folder(named name: String, in directory: String? = nil, of place: UUID? = nil) -> URL? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else { return nil }
        return self.directory(directory, in: place).appendingPathComponent(name, isDirectory: true)
    }

    /// Where an entry's file goes, before collision handling: the task's own folder in the one picked for it, then the
    /// entry's sub-folder.
    public func destination(for entry: TaskEntry, in task: DownloadTask, fallbackName: String) -> URL {
        var dir = directory(for: task)
        if task.kind == .folder, let folder = task.folderName {
            dir.appendPathComponent(folder, isDirectory: true)
        }
        // The names are what an engine called its files, or were made for people before: only what this disk does not take
        // is another.
        let abilities = FolderAbilities(of: dir)
        for part in FileNames.kept(entry.path).split(separator: "/") { dir.appendPathComponent(abilities.fitting(String(part)), isDirectory: true) }
        let own = FileNames.kept(task.placedName(of: entry)).replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent(abilities.fitting(own.isEmpty ? fallbackName : own))
    }
}
