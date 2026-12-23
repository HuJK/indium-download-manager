import Foundation
import Observation

/// The tasks and their groups, persisted as one JSON file (`{ "version": 2, "groups", "tasks" }`).
/// Main-actor only; engines hop here to report.
@MainActor
@Observable
public final class TaskStore {
    public static let fileVersion = 2

    /// Newest first.
    public private(set) var tasks: [DownloadTask] = []
    public private(set) var groups: [TaskGroup] = []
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

    public func task(_ id: UUID) -> DownloadTask? { tasks.first { $0.id == id } }

    public func group(_ id: UUID) -> TaskGroup? { groups.first { $0.id == id } }

    /// The group's tasks, newest first.
    public func tasks(inGroup id: UUID) -> [DownloadTask] { tasks.filter { $0.groupID == id } }

    /// The task that holds this entry: `hint` when it does, otherwise whichever task has it.
    public func taskID(holding entryID: UUID, hint: UUID) -> UUID? {
        if let task = task(hint), task.entries.contains(where: { $0.id == entryID }) { return hint }
        return tasks.first { $0.entries.contains { $0.id == entryID } }?.id
    }

    /// What the list shows, newest first: tasks without a group, and each group once, where its
    /// newest task is.
    public var listItems: [TaskListItem] {
        var items: [TaskListItem] = []
        var seen = Set<UUID>()
        for task in tasks {
            guard let groupID = task.groupID, let group = group(groupID) else {
                items.append(.task(task))
                continue
            }
            if seen.insert(groupID).inserted { items.append(.group(group, tasks(inGroup: groupID))) }
        }
        return items
    }

    public func add(_ task: DownloadTask) {
        tasks.insert(task, at: 0)
        scheduleSave()
    }

    /// Adds a group (if any) and its tasks, in the order given.
    public func add(_ batch: TaskBatch) {
        if let group = batch.group { groups.insert(group, at: 0) }
        tasks.insert(contentsOf: batch.tasks, at: 0)
        scheduleSave()
    }

    /// Removes a task. A group whose last task goes goes with it.
    public func remove(_ id: UUID) {
        let groupID = task(id)?.groupID
        tasks.removeAll { $0.id == id }
        if let groupID, !tasks.contains(where: { $0.groupID == groupID }) {
            groups.removeAll { $0.id == groupID }
        }
        liveProgress[id] = nil
        scheduleSave()
        onTaskChange?(id)
    }

    public func updateGroup(_ id: UUID, _ change: (inout TaskGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        change(&groups[index])
        scheduleSave()
    }

    /// Removes a group and whatever tasks it still has.
    public func removeGroup(_ id: UUID) {
        let removed = tasks.filter { $0.groupID == id }.map(\.id)
        tasks.removeAll { $0.groupID == id }
        groups.removeAll { $0.id == id }
        for task in removed { liveProgress[task] = nil }
        scheduleSave()
        for task in removed { onTaskChange?(task) }
    }

    public func setLiveProgress(_ id: UUID, _ progress: EngineProgress?) {
        liveProgress[id] = progress
    }

    public func update(_ id: UUID, _ change: (inout DownloadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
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
    /// else fails the entry. Either way the error page's body is not shown as progress.
    public func recordHTTPFailure(task taskID: UUID, entry entryID: UUID, status: Int) {
        let expired = (status == 401 || status == 403) && task(taskID).map { task in
            task.source.pluginID != nil && task.entries.first { $0.id == entryID }?.request.usesCookieJar == true
        } == true
        if expired { update(taskID) { $0.needsLogin = $0.needsLogin ?? "" } }
        updateEntry(task: taskID, entry: entryID) {
            $0.receivedBytes = 0
            $0.expectedBytes = nil
            $0.state = expired ? .needsUser : .failed
            $0.error = expired ? "登入已過期（HTTP \(status)），重新登入後會自動繼續" : "HTTP \(status)"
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
            let file = StoredTasks(version: Self.fileVersion, groups: groups, tasks: tasks)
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
            groups = file.groups
            tasks = file.tasks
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

/// One row of the download list.
public enum TaskListItem: Identifiable, Hashable, Sendable {
    case task(DownloadTask)
    case group(TaskGroup, [DownloadTask])

    public var id: UUID {
        switch self {
        case .task(let task): return task.id
        case .group(let group, _): return group.id
        }
    }
}

/// The task file.
struct StoredTasks: Codable {
    var version: Int
    var groups: [TaskGroup]
    var tasks: [DownloadTask]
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
        let group = task.groupID.flatMap { self.group($0) }
        let target = FileNames.unique(layout.destination(for: entry, in: task, group: group, fallbackName: fallback))
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: staged, to: target)
            let size = (try? fm.attributesOfItem(atPath: target.path)[.size] as? Int64) ?? nil
            let root = layout.downloadsRoot.standardizedFileURL.path
            let saved = target.standardizedFileURL.path
            updateEntry(task: taskID, entry: entryID) {
                let name = task.placedName(of: entry)
                $0.name = name.isEmpty ? target.lastPathComponent : name
                $0.savedPath = saved.hasPrefix(root + "/") ? String(saved.dropFirst(root.count + 1)) : target.lastPathComponent
                if let size { $0.receivedBytes = size; $0.expectedBytes = size }
                $0.state = .completed
                $0.error = nil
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
