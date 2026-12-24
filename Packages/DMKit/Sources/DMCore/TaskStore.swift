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
    public func taskID(holding entryID: UUID, hint: UUID) -> UUID? {
        if let task = task(hint), task.entries.contains(where: { $0.id == entryID }) { return hint }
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
        liveProgress[id] = progress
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
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let file = StoredTasks(version: Self.fileVersion, tasks: tasks, subtasks: subtasks)
            try Self.encoder.encode(file).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("TaskStore: save failed: \(error)")
        }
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
    /// and marks the entry completed (or failed if the move fails). Shared by all engines.
    public func placeFinishedFile(taskID: UUID, entryID: UUID, staged: URL, suggestedName: String?,
                                  layout: StorageLayout) {
        let fm = FileManager.default
        guard let owner = self.taskID(holding: entryID, hint: taskID), let task = task(owner),
              let entry = task.entries.first(where: { $0.id == entryID }) else {
            try? fm.removeItem(at: staged)
            return
        }
        let taskID = owner
        // A name the task was added with (the user's, the plugin's) stays; only a nameless one takes the server's.
        let named = !entry.name.isEmpty
        let fallback = suggestedName.map { FileNames.sanitize($0) }
            ?? FileNames.name(from: entry.request.url) ?? "download"
        let target = FileNames.unique(layout.destination(for: entry, in: task, fallbackName: fallback))
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: staged, to: target)
            let size = (try? fm.attributesOfItem(atPath: target.path)[.size] as? Int64) ?? nil
            let root = layout.root(for: task).standardizedFileURL.path
            let saved = target.standardizedFileURL.path
            updateEntry(task: taskID, entry: entryID) {
                let name = task.placedName(of: entry)
                $0.name = name.isEmpty ? target.lastPathComponent : name
                $0.savedPath = saved.hasPrefix(root + "/") ? String(saved.dropFirst(root.count + 1)) : target.lastPathComponent
                if let size { ($0.receivedBytes, $0.expectedBytes, $0.isEstimate) = (size, size, nil) }
                $0.state = .completed
                $0.error = nil
            }
            // The login works: when it runs out another time, the user is asked again.
            if entry.request.usesCookieJar {
                for id in [taskID, task.parent].compactMap({ $0 }) where self.task(id)?.signedInAgain == true { update(id) { $0.signedInAgain = nil } }
            }
            // A one-file task added without a name is called by the file it got; a title the task was
            // added with (the user's in the new-task window) stays, and so does that of one that became
            // several files (an archive unpacked).
            if !named, let updated = self.task(taskID), updated.kind != .folder, updated.entries.count == 1,
               let name = updated.entries.first?.name {
                update(taskID) { $0.title = name }
            }
        } catch {
            try? fm.removeItem(at: staged)
            updateEntry(task: taskID, entry: entryID) {
                $0.state = .failed
                $0.error = error.localizedDescription
            }
        }
    }
}
