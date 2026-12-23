import Foundation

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

    /// A file name without its ending ("a.tar.gz" and "a.mp4" are "a"). An ending is letters and digits,
    /// with a letter: "Film 2.0", "Mr. Fox" and "Film.2026" have none.
    public static func stem(_ name: String) -> String {
        let ending = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        guard !stem.isEmpty, (1...8).contains(ending.count), ending.contains(where: \.isLetter),
              ending.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return name }
        return stem.lowercased().hasSuffix(".tar") && stem.count > 4 ? String(stem.dropLast(4)) : stem
    }

    /// A file name taken from the URL's last path component, or nil if it has none.
    public static func name(from url: URL) -> String? {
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

    public init(downloadsRoot: URL, supportRoot: URL) {
        self.downloadsRoot = downloadsRoot
        self.supportRoot = supportRoot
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

    /// A folder the user picked under the downloads root (`a/b`, never above it); the root for nil.
    public func directory(_ relative: String?) -> URL {
        let path = FileNames.sanitizePath(relative ?? "")
        return path.isEmpty ? downloadsRoot : downloadsRoot.appendingPathComponent(path, isDirectory: true)
    }

    /// A folder directly inside `directory` (the downloads root for nil), or nil for a name that would
    /// point anywhere else (empty, ".", "..", or with a separator). Deleting a group's folder goes through this.
    public func folder(named name: String, in directory: String? = nil) -> URL? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else { return nil }
        return self.directory(directory).appendingPathComponent(name, isDirectory: true)
    }

    /// Where a task's files go, before its own folder: its group's folder, or the folder the user
    /// picked for it.
    public func base(for task: DownloadTask, group: TaskGroup? = nil) -> URL {
        if let group, task.groupID == group.id {
            return directory(group.directory)
                .appendingPathComponent(FileNames.sanitize(group.folderName, fallback: "download"), isDirectory: true)
        }
        return directory(task.directory)
    }

    /// Where an entry's file goes, before collision handling: the group's folder, then the task's
    /// own folder, then the entry's sub-folder.
    public func destination(for entry: TaskEntry, in task: DownloadTask, group: TaskGroup? = nil,
                            fallbackName: String) -> URL {
        var dir = base(for: task, group: group)
        if task.kind == .folder, let folder = task.folderName {
            dir.appendPathComponent(folder, isDirectory: true)
        }
        let sub = FileNames.sanitizePath(entry.path)
        if !sub.isEmpty { dir.appendPathComponent(sub, isDirectory: true) }
        let own = task.placedName(of: entry)
        let name = own.isEmpty ? fallbackName : FileNames.sanitize(own)
        return dir.appendingPathComponent(name)
    }
}
