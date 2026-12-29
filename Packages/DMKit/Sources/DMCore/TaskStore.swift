import Foundation
import Observation

/// The tasks, persisted as one JSON file (`{ "version": 3, "tasks", "subtasks" }`).
/// Main-actor only; engines hop here to report.
@MainActor
@Observable
public final class TaskStore {
    public static let fileVersion = 3

    /// The user's, newest first.
    public private(set) var tasks: [DownloadTask] = []
    /// What tasks made for themselves, oldest first.
    public private(set) var subtasks: [DownloadTask] = []
    /// Both, for an engine: it does not matter to one whom it works for.
    public var allTasks: [DownloadTask] { tasks + subtasks }
    /// What engines last reported beyond the bytes: speed, phase, `taskInfo` values. Not saved.
    public private(set) var liveProgress: [UUID: EngineProgress] = [:]
    /// Called after a task changes or is removed (the coordinator's queue listens).
    @ObservationIgnored public var onTaskChange: ((UUID) -> Void)?
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var saveScheduled = false

    public init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    public func task(_ id: UUID) -> DownloadTask? { tasks.first { $0.id == id } ?? subtasks.first { $0.id == id } }

    public func subtasks(of id: UUID) -> [DownloadTask] { subtasks.filter { $0.parent == id } }

    /// The task that holds this entry: `hint` when it does, otherwise whichever task has it.
    public func taskID(holding entryID: UUID, hint: UUID? = nil) -> UUID? {
        if let hint, let task = task(hint), task.entries.contains(where: { $0.id == entryID }) { return hint }
        return allTasks.first { $0.entries.contains { $0.id == entryID } }?.id
    }

    public func add(_ task: DownloadTask) {
        if task.subtask == nil { tasks.insert(task, at: 0) } else { subtasks.append(task) }
        scheduleSave()
    }

    public func remove(_ id: UUID) {
        tasks.removeAll { $0.id == id }
        subtasks.removeAll { $0.id == id }
        liveProgress[id] = nil
        scheduleSave()
        onTaskChange?(id)
    }

    public func setLiveProgress(_ id: UUID, _ progress: EngineProgress?) {
        if progress == nil { keepInfo(id) }
        if liveProgress[id] != progress { liveProgress[id] = progress }
    }

    /// The `taskInfo` values last heard stay with a task that nobody reports about any more.
    func keepInfo(_ id: UUID) {
        guard let info = liveProgress[id]?.info, !info.isEmpty, let task = task(id), task.info != info else { return }
        update(id) { $0.info = info }
    }

    public func update(_ id: UUID, _ change: (inout DownloadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            guard let index = subtasks.firstIndex(where: { $0.id == id }) else { return }
            change(&subtasks[index])
            scheduleSave()
            onTaskChange?(id)
            return
        }
        change(&tasks[index])
        // A torrent counts as done once it starts seeding.
        if tasks[index].completedAt == nil, [.completed, .seeding].contains(tasks[index].state) {
            tasks[index].completedAt = Date()
        }
        if tasks[index].filesAgain != nil, tasks[index].state == .completed { tasks[index].filesAgain = nil }
        scheduleSave()
        onTaskChange?(id)
    }

    /// An entry's download got an HTTP error. A plugin's download that sent its login cookies and
    /// was refused (401 or 403) means the login expired (plan section 1.7): the task waits for the
    /// user to sign in again and goes on by itself (`TaskCoordinator.resumeAfterLogin`). Anything
    /// else fails the entry, and so does the same right after they signed in. Either way the error page's body is not shown as progress.
    public func recordHTTPFailure(task taskID: UUID, entry entryID: UUID, status: Int) {
        let expired = (status == 401 || status == 403) && task(taskID).map { task in
            task.parent.flatMap(self.task)?.signedInAgain != true && task.signedInAgain != true && task.loginPlugin != nil && task.entries.first { $0.id == entryID }?.request.usesCookieJar == true
        } == true
        if expired { update(taskID) { $0.needsLogin = $0.needsLogin ?? "" } }
        updateEntry(task: taskID, entry: entryID) {
            $0.receivedBytes = 0
            $0.expectedBytes = nil
            $0.state = expired ? .needsUser : .failed
            $0.error = expired ? L("The login has expired (HTTP \(status)). The task goes on by itself after you sign in again") : "HTTP \(status)"
        }
    }

    public func updateEntry(task taskID: UUID, entry entryID: UUID, _ change: (inout TaskEntry) -> Void) {
        guard let owner = self.taskID(holding: entryID, hint: taskID) else { return }
        update(owner) { task in
            guard let index = task.entries.firstIndex(where: { $0.id == entryID }) else { return }
            change(&task.entries[index])
        }
    }

    // MARK: Saving and loading

    /// Progress callbacks arrive many times a second; coalesce disk writes.
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.saveNow()
        }
    }

    public func saveNow() {
        saveScheduled = false
        do {
            Records.shared.keep(data: try Self.encoder.encode(StoredTasks(version: Self.fileVersion, tasks: tasks, subtasks: subtasks)), in: fileURL)
        } catch { NSLog("TaskStore: save failed: \(error)") }
    }

    /// Reads the file. One that cannot be read is moved aside rather than overwritten by the next save.
    private func load() {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if let file = try? Self.decoder.decode(StoredTasks.self, from: data) {
            tasks = file.tasks
            let ids = Set(tasks.map(\.id))
            subtasks = (file.subtasks ?? []).filter { $0.parent.map(ids.contains) == true }
            return
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let aside = fileURL.deletingLastPathComponent().appendingPathComponent("tasks.unreadable-\(stamp).json")
        NSLog("TaskStore: cannot read \(fileURL.path); moved to \(aside.lastPathComponent)")
        try? fm.moveItem(at: fileURL, to: aside)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// The task file.
struct StoredTasks: Codable {
    var version: Int
    var tasks: [DownloadTask]
    var subtasks: [DownloadTask]?
}

extension TaskStore {
    /// Moves a finished file from staging to its final place under the downloads root
    /// and marks the entry completed. Shared by all engines. When the move fails the entry has failed, and the file is kept (`placeKept`).
    public func placeFinishedFile(taskID: UUID, entryID: UUID, staged: URL, suggestedName: String?,
                                  layout: StorageLayout) {
        guard let owner = self.taskID(holding: entryID, hint: taskID) else {
            try? FileManager.default.removeItem(at: staged)
            return
        }
        placeFinishedFiles(taskID: owner, [entryID: staged], suggestedName: suggestedName, layout: layout)
    }

    /// Several of one task: there may be thousands, and the task changes once.
    public func placeFinishedFiles(taskID: UUID, _ files: [UUID: URL], suggestedName: String? = nil, layout: StorageLayout) {
        let fm = FileManager.default
        guard let task = task(taskID) else { return files.values.forEach { try? fm.removeItem(at: $0) } }
        let root = layout.root(for: task).standardizedFileURL.path
        var changes: [UUID: (inout TaskEntry) -> Void] = [:], usedLogin = false, wasNamed = true
        for entry in task.entries {
            guard let staged = files[entry.id] else { continue }
            // A name the task was added with (the user's, the plugin's) stays; only a nameless one takes the server's.
            let named = !entry.name.isEmpty
            let fallback = suggestedName.map { FileNames.sanitize($0) }
                ?? FileNames.name(from: entry.request.url) ?? "download"
            let target = FileNames.unique(layout.destination(for: entry, in: task, fallbackName: fallback))
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try staged.move(to: target)
            } catch {
                // Nothing is wrong with the file, and the page it is from may be gone.
                let kept = layout.kept(entry.id, of: task)
                var isKept = kept.standardizedFileURL == staged.standardizedFileURL
                if !isKept {
                    try? fm.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.removeItem(at: kept)
                    isKept = (try? staged.move(to: kept)) != nil
                }
                if !isKept { try? fm.removeItem(at: staged) }
                changes[entry.id] = {
                    $0.state = .failed
                    $0.error = error.told
                    $0.keptName = isKept ? fallback : nil
                }
                continue
            }
            let size = (try? fm.attributesOfItem(atPath: target.path)[.size] as? Int64) ?? nil
            let saved = target.standardizedFileURL.path, name = task.placedName(of: entry)
            (usedLogin, wasNamed) = (usedLogin || entry.request.usesCookieJar, wasNamed && named)
            changes[entry.id] = {
                $0.name = name.isEmpty ? target.lastPathComponent : name
                $0.savedPath = saved.hasPrefix(root + "/") ? String(saved.dropFirst(root.count + 1)) : target.lastPathComponent
                if let size { ($0.receivedBytes, $0.expectedBytes, $0.isEstimate) = (size, size, nil) }
                $0.state = .completed
                $0.error = nil
                $0.keptName = nil
            }
        }
        guard !changes.isEmpty else { return }
        update(taskID) { task in
            for i in task.entries.indices { changes[task.entries[i].id]?(&task.entries[i]) }
            // A one-file task added without a name is called by the file it got; a title the task was
            // added with (the user's in the new-task window) stays, and so does that of one that became
            // several files (an archive unpacked).
            if !wasNamed, task.kind != .folder, task.entries.count == 1, let name = task.entries.first?.name { task.title = name }
        }
        // The login works: when it runs out another time, the user is asked again.
        if usedLogin {
            for id in [taskID, task.parent].compactMap({ $0 }) where self.task(id)?.signedInAgain == true { update(id) { $0.signedInAgain = nil } }
        }
    }

    /// The files of a task that were whole and could not get to their place try that again: nothing is fetched for them.
    /// - Returns: why one still can't; nil: there are none left.
    func placeKept(_ taskID: UUID, layout: StorageLayout) -> String? {
        for entry in task(taskID)?.entries ?? [] {
            guard let name = entry.keptName, let task = task(taskID) else { continue }
            let file = layout.kept(entry.id, of: task)
            guard entry.state != .completed, FileManager.default.fileExists(atPath: file.path) else {
                updateEntry(task: taskID, entry: entry.id) { $0.keptName = nil }
                continue
            }
            placeFinishedFiles(taskID: taskID, [entry.id: file], suggestedName: name, layout: layout)
            if let now = self.task(taskID)?.entries.first(where: { $0.id == entry.id }), now.keptName != nil { return now.error ?? "" }
        }
        return nil
    }
}
