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

    /// A built-in engine is what it is now, not as an older version, or the app in another language, wrote it down.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        self = try Self.builtins.first { $0.id == id }
            ?? EngineRef(id: id, displayName: c.decode(String.self, forKey: .displayName), backgroundCapable: c.decode(Bool.self, forKey: .backgroundCapable))
    }

    static let builtins = [http, webObject, hls, webMSE, libcurl, gopeed]

    /// HTTP(S) downloads: a background URLSession on Apple platforms (`URLSessionEngine`), libcurl
    /// elsewhere (`HTTPDownloadEngine`).
    public static let http = EngineRef(id: "builtin/http", displayName: httpDisplayName, backgroundCapable: true)

    #if canImport(Darwin)
    private static let httpDisplayName = "URLSession"
    #else
    private static let httpDisplayName = "HTTP"
    #endif
    /// WKDownload, used for downloads URLSession cannot replay (blob:, POST forms). Foreground only.
    public static let webObject = EngineRef(id: "builtin/webobj", displayName: L("Page File"), backgroundCapable: false)
    /// HLS and DASH streams (plan section 11): segments are delegated transfers, so they keep
    /// downloading in the background; decrypting and joining them needs the app.
    public static let hls = EngineRef(id: "builtin/hls", displayName: "HLS / DASH", backgroundCapable: true)
    /// MSE recording: a web page moved into the task; what its player loads is recorded while it plays.
    public static let webMSE = EngineRef(id: "builtin/webmse", displayName: L("MSE Recording"), backgroundCapable: false)
    /// HTTP through libcurl (DMCurl), with a proxy, a browser's fingerprint or any certificate. Foreground only on iOS.
    public static let libcurl = EngineRef(id: "builtin/libcurl", displayName: "libcurl", backgroundCapable: false)
    /// The Task every Gopeed extension shares: it runs their event scripts and downloads with subtasks.
    public static let gopeed = EngineRef(id: "builtin/gopeed", displayName: "Gopeed", backgroundCapable: false)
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
    /// Whether the app brings this engine along: any plug-in may use it.
    public static func isOwn(_ id: String) -> Bool { id.hasPrefix("builtin/") }

    /// What a task for one address is on this engine, unless something says more.
    public var taskKind: TaskKind { id.hasPrefix("builtin/") && ![Self.webMSE.id, Self.gopeed.id].contains(id) ? .file : .unknown }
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

    /// The state shown for several files or tasks together: anything still moving wins, then what waits (for the
    /// user first); failed is only what has nothing left to do. Nothing at all counts as completed.
    public static func combined<S: Sequence>(_ states: S) -> TaskState where S.Element == TaskState {
        let states = Set(states)
        if states.isEmpty { return .completed }
        if states.contains(.downloading) { return .downloading }
        if states.contains(.needsUser) { return .needsUser }
        if states.contains(.needsForeground) { return .needsForeground }
        if states.contains(.paused) { return .paused }
        if states.contains(.queued) { return .queued }
        if states.contains(.failed) { return .failed }
        if states.contains(.seeding) { return .seeding }
        return .completed
    }

    public var isActive: Bool { [.queued, .downloading, .seeding].contains(self) }
    /// What `start` is for: not a file that is here, and not one that has failed or asks the user, unless they said to go on with it.
    public var isToDo: Bool { [.queued, .downloading, .paused, .needsForeground].contains(self) }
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
    /// `expectedBytes` is a guess: nobody knows yet how long the file becomes.
    public var isEstimate: Bool?
    public var receivedBytes: Int64
    public var state: TaskState
    public var error: String?
    /// Where the finished file was saved, relative to the downloads root.
    public var savedPath: String?
    /// All of it is here, but it could not get to its place (the disk was full): it is kept, and tries that again when the task starts
    /// (`TaskStore.placeKept`). What it is called when it has no name.
    public var keptName: String?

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

    /// The file's size, unless it is unknown or a guess.
    public var knownBytes: Int64? { isEstimate == true ? nil : expectedBytes.flatMap { $0 > 0 ? $0 : nil } }
}

/// Where a task came from, for display and for routing plugin hooks.
public struct TaskSource: Codable, Hashable, Sendable {
    /// Full plugin id ("official/webdownload", "local/album", ...), nil when the user typed a URL.
    public var pluginID: String?
    /// The page or link the user started from.
    public var originURL: URL?

    public init(pluginID: String? = nil, originURL: URL? = nil) {
        self.pluginID = pluginID
        self.originURL = originURL
    }
}

/// A download task: one engine and the files it writes, one or a folder of them (a torrent, an album, a list of
/// addresses pasted together). It is what the user counts: what one new-task window made of one thing.
public struct DownloadTask: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var kind: TaskKind
    public var engine: EngineRef
    public var source: TaskSource
    public var createdAt: Date
    public var completedAt: Date?
    /// Folder name for the task's own files (folder tasks only), under the downloads root or the folder picked there.
    /// Fixed once there is one; until then (a plugin's engine names it later, `setFileName`) the engine works in a
    /// folder apart.
    public var folderName: String?
    /// The name the user gave its file or folder: no engine changes it.
    public var chosenName: String?
    /// The name its engine gave it (`setFileName`), when the user gave none.
    public var engineName: String?
    /// The user named the task itself.
    public var titleChosen: Bool?
    /// The request brought the title: it does not follow the file's name when the engine names that.
    public var titleGiven: Bool?
    /// The folder the user picked in the new-task window, relative to the downloads root: the task's
    /// own folder or file goes inside. Nil: the downloads root.
    public var directory: String?
    /// The folder outside the app's own space that the user picked to save in (`SavePlaces`): `directory` is in there then.
    public var outside: UUID?
    /// It stopped because that folder is gone or its disk is full, and goes on when that is over.
    public var waitsForDisk: Bool?
    /// The daemon plugin that holds this task's handle (plan section 7): it may add files, pause and
    /// resume without asking again. Nil once the user took it back, or the plugin was turned off.
    public var managedBy: String?

    /// Set for a subtask: the task it works for has it, and the list does not show it.
    public var subtask: Subtask?

    /// The task's files. (Called entries in the code; "files" in the plan.)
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
    /// What its program asks the user and has no answer to yet, in the order it asked.
    public var prompts: [TaskPrompt]?
    /// The order the user gave the list of files (`TaskFiles`); the engine does not know it.
    public var fileOrder: [String]?
    /// Files the user took out of the task, by their paths: an engine that goes on may still report them.
    public var leftOut: [String]?
    /// Files the user wants before the others (`WantedFile`, rank 3).
    public var filesFirst: [UUID]?
    /// Files the user wants once more, by their paths, until they are here (`EngineStart.again`).
    public var filesAgain: [String]?

    /// The parts its work has, and how far the present one is (TaskStages.swift). Nil: one part, by its bytes.
    public var stages: [TaskStage]?
    public var stageProgress: StageProgress?
    /// What its engine says of its fields (`taskOptions`), and the last values of `taskInfo`.
    public var fieldStates: [String: FieldState]?
    public var info: [String: JSONValue]?
    /// Its work goes on elsewhere while the app is not in front (`state("elsewhere")`).
    public var goesOnElsewhere: Bool?

    /// Its engine has not listed its files yet: that comes first (`TaskCoordinator.list`).
    public var openOffer: OpenOffer?
    /// The user wants to choose from the files, and nobody could show them when the task was made: its engine asks
    /// (`start.choose`).
    public var choose: Bool?
    /// What they chose then, by the files' paths: an engine that asks again hears it at once.
    public var chosenFiles: [String]?
    /// Its engine has no program for it: the app gets each file with a subtask.
    public var bySubtasks: Bool?
    /// Whether its engine has it: the files are known, and the engine has a program for them.
    public var runsOnEngine: Bool { openOffer == nil && bySubtasks != true }
    /// It is made of a file the user picked, which the app keeps for it (`PickedFile`).
    public var madeOfFile: Bool?
    /// What it was made with that nobody can write down (`TaskHandle`), as far as somebody can: after a launch its engine gets this in the
    /// place of the thing itself (`LostHandle`).
    public var given: GivenHandle?
    /// The user signed in again for it: when the site still refuses, that is an error.
    public var signedInAgain: Bool?

    public init(id: UUID = UUID(), title: String, kind: TaskKind, engine: EngineRef,
                source: TaskSource = TaskSource(), folderName: String? = nil,
                entries: [TaskEntry], descriptor: TaskDescriptor? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.engine = engine
        self.source = source
        self.createdAt = Date()
        self.folderName = folderName
        self.entries = entries
        self.descriptor = descriptor
    }

    /// The rules made for this task (`firewall`): its engine asks them besides the plugin's.
    public var policy: NetworkPolicy { NetworkPolicy(layers: descriptor?.firewall ?? []) }

    /// Whether its file's name and folder can still change: a one-file task whose file was not placed
    /// yet (a folder task's engine writes straight into its folder).
    public var canMove: Bool {
        (kind == .unknown || kind == .file && entries.count == 1) && entries.allSatisfy { $0.savedPath == nil }
    }

    /// Its engine works in a folder apart (`Staging/tasks/<id>`), and the app takes out what is to stay.
    public var worksApart: Bool { kind != .folder || folderName == nil }

    /// The user's title, or the request's: the file's name does not change it.
    public var hasOwnTitle: Bool { titleChosen == true || titleGiven == true }

    /// What its one file is called in the end: the user's name, else the engine's, else the file's own.
    public var finalName: String { chosenName ?? engineName ?? entries.first?.name ?? "" }

    /// What a file of the task is called when it is placed. A name without an ending takes the file's.
    func placedName(of entry: TaskEntry) -> String {
        guard kind != .folder, entries.count == 1, let name = chosenName ?? engineName else { return entry.name }
        let ending = (entry.name as NSString).pathExtension
        return FileNames.stem(name) == name && !ending.isEmpty ? name + "." + ending : name
    }

    /// Waiting in the coordinator's queue (shown as "Queued"), not started yet.
    public var isWaitingInQueue: Bool { queuedAt != nil }

    /// Somebody works on it, or did when the app left or ended. (After a launch these wait in the queue, as no engine begins anything by
    /// itself: there would be more at once than the user wants.)
    public var isAtWork: Bool { !isWaitingInQueue && [.queued, .downloading, .needsForeground].contains(state) }

    /// The user goes on with it, also with the files that have failed or asked them something. (When the app goes on with a task by itself, because
    /// it is back, those stay as they are: `TaskState.isToDo`.)
    public mutating func goOn() {
        for i in entries.indices where [.paused, .failed, .needsForeground, .needsUser].contains(entries[i].state) { (entries[i].state, entries[i].error) = (.queued, nil) }
    }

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

    /// How far it is, or the stage it is at: 0...1, or nil when the total size is unknown.
    public var fractionCompleted: Double? {
        if state == .completed || state == .seeding { return 1 }
        if let stageProgress { return stageProgress.done }
        guard stages == nil, let total = expectedBytes, total > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(total))
    }

    /// What the bar counts: the stage's bytes, else the files'. The first is nil for a stage that does not go by bytes.
    public var shownBytes: (received: Int64?, expected: Int64?) {
        guard state != .completed, state != .seeding, stages != nil || stageProgress != nil else { return (receivedBytes, expectedBytes) }
        return (stageProgress?.receivedBytes, stageProgress?.expectedBytes)
    }

    /// Aggregate state of all entries.
    public var state: TaskState { .combined(entries.map(\.state)) }

    public var isActive: Bool { state.isActive }

    /// What went wrong, in one line: the one file's trouble, or how many files have some.
    public var trouble: String? {
        let bad = entries.filter { $0.state == .failed }
        guard entries.count > 1, !bad.isEmpty, Set(entries.map(\.error)).count > 1 else { return entries.lazy.compactMap(\.error).first }
        return L("\(bad.count) of \(entries.count) files couldn't be downloaded")
    }
}

extension DownloadTask {
    /// What is done of its size: of a task with stages as much of it as of its work.
    fileprivate var workDone: Int64 {
        guard stages != nil || stageProgress != nil, let size = expectedBytes, let part = overallFraction else { return receivedBytes }
        return Int64(part * Double(size))
    }
}

/// Totals over several tasks, for what is shown of all of them together.
public struct TaskTotals: Hashable, Sendable {
    public var state: TaskState
    public var receivedBytes: Int64
    /// Nil while any task's size is unknown.
    public var expectedBytes: Int64?
    /// All of the work, 0...1: by the tasks' sizes, or each as much as the others where one has none. Nil when nobody knows.
    public var fractionCompleted: Double?
    /// The bytes of what they are at (`DownloadTask.shownBytes`): nil when none goes by bytes, and the second when one has no size.
    public var shownReceived: Int64?, shownExpected: Int64?

    public init(_ tasks: [DownloadTask]) {
        state = .combined(tasks.map(\.state))
        receivedBytes = tasks.reduce(0) { $0 + $1.workDone }
        var total: Int64? = 0
        for task in tasks {
            guard let size = task.expectedBytes, let sum = total else { total = nil; break }
            total = sum + size
        }
        expectedBytes = total
        let shown = tasks.map(\.shownBytes), received = shown.compactMap(\.received), expected = shown.compactMap(\.expected)
        if !received.isEmpty { shownReceived = received.reduce(0, +) }
        if !received.isEmpty, expected.count == tasks.count { shownExpected = expected.reduce(0, +) }
        if state == .completed || state == .seeding { fractionCompleted = 1 } else if let total, total > 0 {
            fractionCompleted = min(1, Double(receivedBytes) / Double(total))
        } else if tasks.contains(where: { $0.stageProgress != nil }) {
            let parts = tasks.compactMap(\.overallFraction)
            fractionCompleted = parts.count == tasks.count ? parts.reduce(0, +) / Double(parts.count) : nil
        }
    }

    public var isActive: Bool { state.isActive }

    /// The same work for the system's own progress bar, which has no "unknown" and whose task is ended
    /// sooner when it shows no progress: bytes so far, and those with what is left. A size nobody knows
    /// is always another gigabyte, so the bar goes on and never fills.
    public static func systemProgress(_ tasks: [DownloadTask]) -> (completed: Int64, total: Int64) {
        var done: Int64 = 0, left: Int64 = 0, unknown = false
        for task in tasks {
            if let size = task.expectedBytes, size > 0 { (done, left) = (done + task.workDone, left + max(0, size - task.workDone)) }
            // Stages without a size: as if it had a gigabyte.
            else if task.stageProgress != nil, let part = task.overallFraction { (done, left) = (done + Int64(part * 0x1p30), left + Int64((1 - part) * 0x1p30)) }
            else { (done, unknown) = (done + task.receivedBytes, true) }
        }
        return (done, max(1, done + left + (unknown ? 1 << 30 : 0)))
    }
}

/// What the user set in the new-task window's two fixed fields (plan section 7, new tasks always go through the user):
/// the task's name, and where it goes under the downloads root. Nil or blank fields keep the defaults.
/// Only what the user changed counts as theirs: a name that was filled in and left alone is the
/// request's, and the engine may know a better one (`setFileName`).
public struct TaskPlacement: Hashable, Sendable {
    /// What the list calls the task; nil: its file (or folder) name.
    public var title: String?
    /// The file's name (a one-file task) or the folder's (a folder task).
    public var name: String?
    /// A folder under the downloads root (`Movies/2026`); nil: the root.
    public var directory: String?
    /// The place `directory` is in, when that is not the downloads root (`DownloadTask.outside`).
    public var outside: UUID?
    /// What the request called them.
    public var defaults: TaskNames
    /// The task's own firewall; nil or empty: it is held to the app's and its plugin's only.
    public var firewall: FirewallRules?

    public init(title: String? = nil, name: String? = nil, directory: String? = nil, outside: UUID? = nil, defaults: TaskNames = TaskNames(),
                firewall: FirewallRules? = nil) {
        self.firewall = firewall
        self.outside = outside
        self.title = title
        self.name = name
        self.directory = directory
        self.defaults = defaults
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
    /// Everything the new-task window said.
    public mutating func place(_ placement: TaskPlacement) {
        directory = placement.cleanDirectory
        outside = placement.outside
        hold(to: placement.firewall)
        if let name = placement.defaults.file.map({ FileNames.sanitize($0, fallback: "") }), !name.isEmpty, kind != .folder, entries.count == 1 {
            entries[0].name = name
            descriptor?.name = name
            title = name
        }
        place(name: placement.cleanName, title: placement.cleanTitle)
        if titleChosen != true, let name = TaskPlacement(title: placement.defaults.title).cleanTitle {
            title = name
            titleGiven = true
        }
    }

    /// Rules of its own, kept with what the engine is given.
    public mutating func hold(to rules: FirewallRules?) {
        guard let rules, !rules.isEmpty else { return }
        var descriptor = effectiveDescriptor
        descriptor.firewall = [rules]
        self.descriptor = descriptor
    }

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
}
