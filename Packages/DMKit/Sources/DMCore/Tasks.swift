import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Which engine runs a task. Built-in engines have fixed ids; plugin engines use "<market>/<plugin>".
public struct EngineRef: Codable, Hashable, Sendable {
    public var id: String
    public var displayName: String
    /// True only for engines that keep running while the app is suspended (background URLSession).
    public var backgroundCapable: Bool

    public init(id: String, displayName: String, backgroundCapable: Bool) {
        self.id = id
        self.displayName = displayName
        self.backgroundCapable = backgroundCapable
    }

    /// HTTP(S) downloads: a background URLSession on Apple platforms (`URLSessionEngine`), libcurl
    /// elsewhere (`HTTPDownloadEngine`).
    public static let http = EngineRef(id: "builtin/http", displayName: httpDisplayName, backgroundCapable: true)

    #if canImport(Darwin)
    private static let httpDisplayName = "URLSession"
    #else
    private static let httpDisplayName = "HTTP"
    #endif
    /// WKDownload, used for downloads URLSession cannot replay (blob:, POST forms). Foreground only.
    public static let webKit = EngineRef(id: "builtin/webkit", displayName: "WebKit", backgroundCapable: false)
    /// HLS and DASH streams (plan section 11): segments are delegated transfers, so they keep
    /// downloading in the background; decrypting and joining them needs the app.
    public static let hls = EngineRef(id: "builtin/hls", displayName: "HLS / DASH", backgroundCapable: true)
    /// MSE 錄製: a web page moved into the task; what its player loads is recorded while it plays.
    public static let recorder = EngineRef(id: "builtin/recorder", displayName: "MSE 錄製", backgroundCapable: false)
    /// BitTorrent (libtorrent, in TorrentKit). Foreground only on iOS.
    public static let libtorrent = EngineRef(id: "builtin/libtorrent", displayName: "libtorrent", backgroundCapable: false)
}

public enum TaskKind: String, Codable, Sendable {
    /// One file, whatever else its engine makes.
    case file
    /// A folder of its own under the downloads root, where its engine writes.
    case folder
    /// How many files there will be is only known at the end (a plugin's engine, a recording, a magnet
    /// link): then it becomes one of the other two, and stays that.
    case unknown
}

extension EngineRef {
    /// What a task for one address is on this engine, unless something says more.
    public var taskKind: TaskKind { id.hasPrefix("builtin/") && id != Self.recorder.id ? .file : .unknown }
}

public enum TaskState: String, Codable, Sendable {
    case queued
    case downloading
    case paused
    /// Paused because its engine cannot run in the background; resumes when the app is active.
    case needsForeground
    /// Download finished but the engine keeps serving it (BitTorrent). The host must not reclaim the engine.
    case seeding
    case completed
    case failed
    /// The engine needs the user to do something first (sign in again, answer a prompt).
    case needsUser

    /// The state shown for several files or tasks together: anything still moving wins, then
    /// anything that needs the user. Nothing at all counts as completed.
    public static func combined<S: Sequence>(_ states: S) -> TaskState where S.Element == TaskState {
        let states = Set(states)
        if states.isEmpty { return .completed }
        if states.contains(.downloading) { return .downloading }
        if states.contains(.failed) { return .failed }
        if states.contains(.needsUser) { return .needsUser }
        if states.contains(.needsForeground) { return .needsForeground }
        if states.contains(.paused) { return .paused }
        if states.contains(.queued) { return .queued }
        if states.contains(.seeding) { return .seeding }
        return .completed
    }

    public var isActive: Bool { [.queued, .downloading, .seeding].contains(self) }
}

/// One file inside a task.
public struct TaskEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// File name; may be empty until the server suggests one.
    public var name: String
    /// Directory inside the task folder ("" = root).
    public var path: String
    public var request: TaskRequest
    public var expectedBytes: Int64?
    public var receivedBytes: Int64
    public var state: TaskState
    public var error: String?
    /// Where the finished file was saved, relative to the downloads root.
    public var savedPath: String?

    public init(id: UUID = UUID(), name: String, path: String = "", request: TaskRequest,
                expectedBytes: Int64? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.request = request
        self.expectedBytes = expectedBytes
        self.receivedBytes = 0
        self.state = .queued
    }
}

/// Where a task came from, for display and for routing plugin hooks.
public struct TaskSource: Codable, Hashable, Sendable {
    /// Full plugin id ("builtin/webdownload", "official/twitter", ...), nil when the user typed a URL.
    public var pluginID: String?
    /// The page or link the user started from.
    public var originURL: URL?

    public init(pluginID: String? = nil, originURL: URL? = nil) {
        self.pluginID = pluginID
        self.originURL = originURL
    }
}

/// Tasks that came from one input, such as a link a plugin resolved into several files. The list
/// shows them as one row; their files share the group's folder.
public struct TaskGroup: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    /// Folder under the downloads root that every task of the group writes into. Fixed when the
    /// group is created.
    public var folderName: String
    /// The folder the user picked for it in the new-task window, relative to the downloads root
    /// (`folderName` goes inside); nil: the downloads root.
    public var directory: String?
    public var source: TaskSource
    public var createdAt: Date

    public init(id: UUID = UUID(), title: String, folderName: String, source: TaskSource = TaskSource(),
                createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.folderName = folderName
        self.source = source
        self.createdAt = createdAt
    }
}

/// A download task: one engine and the files it writes. Usually one file; a BitTorrent torrent
/// has a folder of them. A link resolved into several files becomes a group of tasks instead
/// (`TaskBatch`), one task per file.
public struct DownloadTask: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var kind: TaskKind
    public var engine: EngineRef
    public var source: TaskSource
    public var createdAt: Date
    public var completedAt: Date?
    /// Folder name for the task's own files (folder tasks only): under the group's folder when the
    /// task is in a group, otherwise under the downloads root. Fixed once there is one; until then (a
    /// plugin's engine names it later, `setFileName`) the engine works in a folder apart.
    public var folderName: String?
    /// The name the user gave its file or folder: no engine changes it.
    public var chosenName: String?
    /// The name its engine gave it (`setFileName`), when the user gave none.
    public var engineName: String?
    /// The user named the task itself.
    public var titleChosen: Bool?
    /// The group the task belongs to, if any.
    public var groupID: UUID?
    /// The folder the user picked in the new-task window, relative to the downloads root: the task's
    /// own folder or file goes inside (a task in a group goes by its group's). Nil: the downloads root.
    public var directory: String?
    /// The daemon plugin that holds this task's handle (plan section 7): it may add files, pause and
    /// resume without asking again. Nil once the user took it back, or the plugin was turned off.
    public var managedBy: String?

    /// One folder task for all these files (`indium.tasks.create`), every file on one engine.
    public static func folder(named name: String, files: [ResolvedFile], engine: EngineRef, source: TaskSource) -> DownloadTask {
        let folder = FileNames.sanitize(name, fallback: "download")
        let entries = files.map { file in
            let name = file.name.isEmpty ? (FileNames.name(from: file.request.url) ?? "download") : file.name
            return TaskEntry(name: FileNames.sanitize(name, fallback: "download"), path: FileNames.sanitizePath(file.path),
                             request: file.request, expectedBytes: file.size)
        }
        return DownloadTask(title: folder, kind: .folder, engine: engine, source: source, folderName: folder, entries: entries,
                            descriptor: TaskDescriptor(engine: engine.id, input: source.originURL?.absoluteString, name: folder,
                                                       requests: entries.map { .request($0.request) }))
    }
    /// The task's files. (Called entries in the code; "檔案" in the plan.)
    public var entries: [TaskEntry]
    /// What the task downloads (plan section 3). Nil for tasks saved before descriptors existed;
    /// `effectiveDescriptor` makes one from the files then.
    public var descriptor: TaskDescriptor?
    /// The small state the engine last asked to keep (`save`), handed back on its next `start`.
    public var engineState: JSONValue?
    /// Set while the task waits for a free slot in the coordinator's queue (the order is by this time).
    public var queuedAt: Date?
    /// Set while the task waits for the user to sign in again (its engine reported `needsLogin`): the
    /// account id, empty for the plugin's first one. Signing in resumes it.
    public var needsLogin: String?

    public init(id: UUID = UUID(), title: String, kind: TaskKind, engine: EngineRef,
                source: TaskSource = TaskSource(), folderName: String? = nil, groupID: UUID? = nil,
                entries: [TaskEntry], descriptor: TaskDescriptor? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.engine = engine
        self.source = source
        self.createdAt = Date()
        self.folderName = folderName
        self.groupID = groupID
        self.entries = entries
        self.descriptor = descriptor
    }

    /// Whether its file's name and folder can still change: a one-file task outside a group whose
    /// file was not placed yet (a folder task's engine writes straight into its folder).
    public var canMove: Bool {
        (kind == .unknown || kind == .file && entries.count == 1) && groupID == nil && entries.allSatisfy { $0.savedPath == nil }
    }

    /// Its engine works in a folder apart (`Staging/tasks/<id>`), and the app takes out what is to stay.
    public var worksApart: Bool { kind != .folder || folderName == nil }

    /// What its one file is called in the end: the user's name, else the engine's, else the file's own.
    public var finalName: String { chosenName ?? engineName ?? entries.first?.name ?? "" }

    /// What a file of the task is called when it is placed. A name without an ending takes the file's.
    func placedName(of entry: TaskEntry) -> String {
        guard kind != .folder, entries.count == 1, let name = chosenName ?? engineName else { return entry.name }
        let ending = (entry.name as NSString).pathExtension
        return FileNames.stem(name) == name && !ending.isEmpty && engine.taskKind != .file ? name + "." + ending : name
    }

    /// Waiting in the coordinator's queue (shown as 排隊中), not started yet.
    public var isWaitingInQueue: Bool { queuedAt != nil }

    public var receivedBytes: Int64 { entries.reduce(0) { $0 + $1.receivedBytes } }

    /// Nil while any entry's size is unknown.
    public var expectedBytes: Int64? {
        var total: Int64 = 0
        for entry in entries {
            guard let size = entry.expectedBytes, size >= 0 else { return nil }
            total += size
        }
        return total
    }

    /// 0...1, or nil when the total size is unknown.
    public var fractionCompleted: Double? {
        if state == .completed || state == .seeding { return 1 }
        guard let total = expectedBytes, total > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(total))
    }

    /// Aggregate state of all entries.
    public var state: TaskState { .combined(entries.map(\.state)) }

    public var isActive: Bool { state.isActive }
}

/// Totals over several tasks, for a group's row.
public struct TaskTotals: Hashable, Sendable {
    public var state: TaskState
    public var receivedBytes: Int64
    /// Nil while any task's size is unknown.
    public var expectedBytes: Int64?
    public var taskCount: Int
    /// The engine every task uses, or nil when they use different ones.
    public var commonEngine: EngineRef?

    public init(_ tasks: [DownloadTask]) {
        state = .combined(tasks.map(\.state))
        receivedBytes = tasks.reduce(0) { $0 + $1.receivedBytes }
        var total: Int64? = 0
        for task in tasks {
            guard let size = task.expectedBytes, let sum = total else { total = nil; break }
            total = sum + size
        }
        expectedBytes = total
        taskCount = tasks.count
        let engines = Set(tasks.map(\.engine.id))
        commonEngine = engines.count == 1 ? tasks.first?.engine : nil
    }

    /// 0...1, or nil when the total size is unknown.
    public var fractionCompleted: Double? {
        if state == .completed || state == .seeding { return 1 }
        guard let total = expectedBytes, total > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(total))
    }

    public var isActive: Bool { state.isActive }

    /// The same work for the system's own progress bar, which has no "unknown" and whose task is ended
    /// sooner when it shows no progress: bytes so far, and those with what is left. A size nobody knows
    /// is always another gigabyte, so the bar goes on and never fills.
    public static func systemProgress(_ tasks: [DownloadTask]) -> (completed: Int64, total: Int64) {
        var done: Int64 = 0, left: Int64 = 0, unknown = false
        for task in tasks {
            done += task.receivedBytes
            if let size = task.expectedBytes, size > 0 { left += max(0, size - task.receivedBytes) } else { unknown = true }
        }
        return (done, max(1, done + left + (unknown ? 1 << 30 : 0)))
    }
}

/// What one input adds: a single task, or a group with one task per file.
public struct TaskBatch: Sendable {
    public var group: TaskGroup?
    public var tasks: [DownloadTask]

    public init(group: TaskGroup? = nil, tasks: [DownloadTask]) {
        self.group = group
        self.tasks = tasks
    }

    /// What the list shows for it.
    public var title: String { group?.title ?? tasks.first?.title ?? "" }

    /// The new-task window's two fixed fields: the name and title go to the group, or to the one
    /// task; the folder goes to everything.
    public mutating func place(_ placement: TaskPlacement) {
        let directory = placement.cleanDirectory
        if var group {
            if let name = placement.cleanName { group.folderName = name }
            if let title = placement.cleanTitle ?? placement.cleanName { group.title = title }
            group.directory = directory
            self.group = group
            for i in tasks.indices { tasks[i].directory = directory }
            return
        }
        for i in tasks.indices {
            tasks[i].directory = directory
            guard tasks.count == 1 else { continue }
            tasks[i].place(name: placement.cleanName, title: placement.cleanTitle)
        }
    }

    /// One file, with no name for the whole result and no sub-folder, becomes one task. Anything
    /// else becomes a group: the result's name is the folder, and each file is a task of its own on
    /// the engine `engine` picks for it (as Gopeed sends each file to the protocol its URL calls for).
    public static func from(_ resource: ResolvedResource, source: TaskSource, fallbackTitle: String,
                            engine: (ResolvedFile) throws -> EngineRef) rethrows -> TaskBatch {
        let single = resource.files.count == 1 && (resource.name ?? "").isEmpty && resource.files[0].path.isEmpty
        if single {
            let file = resource.files[0]
            let ref = try engine(file)
            let task = DownloadTask(title: file.name.isEmpty ? fallbackTitle : file.name, kind: resource.oneFile == true ? .file : ref.taskKind,
                                    engine: ref, source: source, entries: [Self.entry(file)],
                                    descriptor: Self.descriptor(file, engine: ref, source: source))
            return TaskBatch(tasks: [task])
        }
        let folder = FileNames.sanitize(resource.name ?? fallbackTitle, fallback: "download")
        let group = TaskGroup(title: folder, folderName: folder, source: source)
        let tasks = try resource.files.map { file in
            let title = file.name.isEmpty ? (FileNames.name(from: file.request.url) ?? folder) : file.name
            let ref = try engine(file)
            return DownloadTask(title: title, kind: ref.taskKind, engine: ref, source: source,
                                groupID: group.id, entries: [Self.entry(file)],
                                descriptor: Self.descriptor(file, engine: ref, source: source))
        }
        return TaskBatch(group: group, tasks: tasks)
    }

    private static func descriptor(_ file: ResolvedFile, engine: EngineRef, source: TaskSource) -> TaskDescriptor {
        TaskDescriptor(engine: engine.id, input: (file.request.rawURL ?? source.originURL)?.absoluteString,
                       name: file.name.isEmpty ? nil : file.name, requests: [.request(file.request)])
    }

    private static func entry(_ file: ResolvedFile) -> TaskEntry {
        TaskEntry(name: file.name, path: file.path, request: file.request, expectedBytes: file.size)
    }
}

/// What the user set in the new-task window's two fixed fields (plan section 7, 新任務一律經過使用者):
/// the task's name, and where it goes under the downloads root. Nil or blank fields keep the defaults.
public struct TaskPlacement: Codable, Hashable, Sendable {
    /// What the list calls the task; nil: its file (or folder) name.
    public var title: String?
    /// The file's name (a one-file task) or the folder's (a folder task, a group).
    public var name: String?
    /// A folder under the downloads root (`Movies/2026`); nil: the root.
    public var directory: String?

    public init(title: String? = nil, name: String? = nil, directory: String? = nil) {
        self.title = title
        self.name = name
        self.directory = directory
    }

    public var cleanTitle: String? {
        let title = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    public var cleanName: String? {
        let name = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : FileNames.sanitize(name)
    }

    /// Without `..` or anything else that leaves the downloads root.
    public var cleanDirectory: String? {
        let path = FileNames.sanitizePath(directory ?? "")
        return path.isEmpty ? nil : path
    }
}

extension DownloadTask {
    /// The name and title from the new-task window: the name is the file's (a file task) or the
    /// folder's (a folder task); the title follows the name unless it was set too.
    ///
    /// `running`: its engine may have begun, and a plugin's keeps the file under the name it has until the end.
    public mutating func place(name: String?, title: String?, running: Bool = false) {
        if let name {
            chosenName = name
            if kind == .folder {
                folderName = name
            } else {
                if entries.count == 1, !running || engine.taskKind == .file { entries[0].name = name }
                descriptor?.name = name
            }
        }
        if title != nil { titleChosen = true }
        if let title = title ?? name { self.title = title }
    }

    /// One task holding every file of a resolver result: a file task for one file, otherwise a
    /// folder task. The engines handle such tasks (a torrent is one); the app adds resolver results
    /// as a `TaskBatch` instead, one task per file.
    public static func from(_ resource: ResolvedResource, engine: EngineRef, source: TaskSource,
                            fallbackTitle: String) -> DownloadTask {
        let entries = resource.files.map {
            TaskEntry(name: $0.name, path: $0.path, request: $0.request, expectedBytes: $0.size)
        }
        if resource.files.count == 1, resource.name == nil || resource.name?.isEmpty == true,
           resource.files[0].path.isEmpty {
            let name = resource.files[0].name
            return DownloadTask(title: name.isEmpty ? fallbackTitle : name, kind: .file,
                                engine: engine, source: source, entries: entries)
        }
        let folder = FileNames.sanitize(resource.name ?? fallbackTitle, fallback: "download")
        return DownloadTask(title: folder, kind: .folder, engine: engine, source: source,
                            folderName: folder, entries: entries)
    }
}
