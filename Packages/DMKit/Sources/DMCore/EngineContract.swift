import Foundation

// The engine contract (plan section 5): the messages the app sends an engine and the reports an
// engine sends back. Every engine, built-in or a plugin's, speaks it. A runtime may be ended at any
// moment and started again with the same descriptor, so `stop` then `start` is the normal path,
// not an exception.

/// Why an engine is told to stop a task (`stop`).
public enum EngineStopReason: Hashable, Sendable {
    /// The user paused the task. Resuming is another `start`.
    case pause
    /// The app is leaving the foreground and the engine cannot keep running there.
    case background
    /// The task is being removed.
    case cancel(deleteFiles: Bool)
}

/// `start`: everything an engine gets when it starts (or restarts) a task.
public struct EngineStart: Sendable {
    public var taskID: UUID
    public var descriptor: TaskDescriptor
    /// What the engine last saved with `save`.
    public var savedState: JSONValue?
    /// The background downloads a built-in engine asked for (`EngineHost`), and how far each got.
    public var transfers: [TransferStatus]
    /// The task's subtasks, and how far each got: what one finished is in the folder already.
    public var subtasks: [SubtaskStatus] = []
    /// The task's folder: the only place the engine may write.
    public var folder: URL
    /// `Cookie` headers for the files whose request says `cookies: "jar"` (by entry id), read from
    /// the plugin's login data just now. Never stored with the task.
    public var cookieHeaders: [UUID: String] = [:]
    /// Files somebody plays (`priority`).
    public var wanted: [WantedFile] = []
    /// What the request could not write down, on the first start only. The engine takes it before
    /// `start` returns, or it is released.
    public var handle: (any TaskHandle)?
    /// The same for its files' requests, by entry.
    public var handles: [UUID: any TaskHandle] = [:]
    /// The file the task is made of.
    public var file: PickedFile?
    /// The user wants to choose from the files, and has not seen the list: the engine asks once it has it.
    public var choose = false
    /// The task does not run (`DownloadTask.isIdle`), and this does not make it: the user used one of its fields that are always there
    /// (`always`), and the `update` that says so comes next. Its state stays what it is until the engine reports another.
    public var idle = false
    /// Files that are to be fetched once more, by their paths: they are gone, whatever `savedState` says.
    public var again: [String] = []

    public init(taskID: UUID, descriptor: TaskDescriptor, savedState: JSONValue? = nil, transfers: [TransferStatus] = [],
                folder: URL) {
        self.taskID = taskID
        self.descriptor = descriptor
        self.savedState = savedState
        self.transfers = transfers
        self.folder = folder
    }
}

/// `update`: something about a running task changed.
public enum EngineUpdate: Hashable, Sendable {
    /// Task options (the `taskOptions` fields) the user changed.
    case options([String: JSONValue])
    /// A new descriptor, e.g. made after the user signed in again.
    case descriptor(TaskDescriptor)
    /// A button among the `taskOptions`.
    case action(String)
    /// What the user did to files that are not finished, by their paths in the task's folder: only what the engine says
    /// it can (`EngineAbility`).
    case leftOut([String])
    case renamed(from: String, to: String)
    /// To be fetched once more: what there was is gone (`EngineStart.again` for a task that does not run).
    case again([String])
}

/// What an engine can do for the user besides fetching (`handles` in a plug-in's `engine` or `runtime`).
public enum EngineAbility: String, Codable, Hashable, Sendable, CaseIterable {
    /// It hears that a task was removed also when that did not run: something is left elsewhere.
    case remove
    /// Files that are not finished: one may be taken out, or get another name.
    case leaveOut, rename
    /// A file can be fetched once more.
    case again
}

/// The third of a plugin's worlds: values its interface and its engine both read. A side that is running
/// and asked to hear about it is told when the user saved them; the others read them when they start.
public struct SettingsChange: Hashable, Sendable {
    public var settings: [String: JSONValue]
    /// Names of the fields whose value is another one now.
    public var changed: [String]

    public init(settings: [String: JSONValue], changed: [String]) {
        self.settings = settings
        self.changed = changed
    }
}

/// `progress`: of the task, or of the stage it is at.
public struct EngineProgress: Hashable, Sendable {
    /// One of the task's `stages`; nil: the one it is at.
    public var stage: String?
    /// 0...1, where bytes do not tell.
    public var fraction: Double?
    public var receivedBytes: Int64?
    public var expectedBytes: Int64?
    /// `expectedBytes` is a guess (pieces times their average): whoever plays the file does not go by it.
    public var isEstimate: Bool
    /// Bytes per second.
    public var downloadRate: Int64?
    public var uploadRate: Int64?
    /// What the engine is doing ("Downloading", "Merging"), in its own words.
    public var phase: String?
    /// Values for the plugin's `taskInfo` fields.
    public var info: [String: JSONValue]

    public init(stage: String? = nil, fraction: Double? = nil, receivedBytes: Int64?, expectedBytes: Int64? = nil, isEstimate: Bool = false,
                downloadRate: Int64? = nil, uploadRate: Int64? = nil, phase: String? = nil, info: [String: JSONValue] = [:]) {
        self.stage = stage
        self.fraction = fraction
        self.receivedBytes = receivedBytes
        self.expectedBytes = expectedBytes
        self.isEstimate = isEstimate
        self.downloadRate = downloadRate
        self.uploadRate = uploadRate
        self.phase = phase
        self.info = info
    }
}

/// One file in a `files` report: a path inside the task folder.
public struct EngineFileInfo: Hashable, Sendable, Codable {
    /// As programs write and read it (`indium.files`, a subtask's `files`).
    private enum CodingKeys: String, CodingKey { case path, size, receivedBytes = "received" }

    public var path: String
    public var size: Int64?
    public var receivedBytes: Int64
    /// What of it can be read in the task's folder already: it plays while it downloads. Nil: when it is finished.
    public var ready: [Range<Int64>]?
    /// What it is in seconds, where the engine knows: a film that is played before it is whole.
    public var film: FilmTimes?
    /// Where the bytes that are not there yet can be read meanwhile.
    public var origin: TaskRequest?

    public init(path: String, size: Int64? = nil, receivedBytes: Int64 = 0, ready: [Range<Int64>]? = nil, film: FilmTimes? = nil, origin: TaskRequest? = nil) {
        self.origin = origin
        self.path = path
        self.size = size
        self.receivedBytes = receivedBytes
        self.ready = ready
        self.film = film
    }

    /// As programs write it: so many bytes from the start, or `[[from, to], ...]`.
    public static func ready(_ value: JSONValue?) -> [Range<Int64>]? {
        func bytes(_ value: JSONValue?) -> Int64? { value?.numberValue.flatMap { Int64(exactly: $0.rounded(.down)) }.flatMap { $0 >= 0 ? $0 : nil } }
        if let count = bytes(value) { return [0..<count] }
        return value?.arrayValue?.compactMap { part in
            guard let ends = part.arrayValue, ends.count == 2, let from = bytes(ends[0]), let to = bytes(ends[1]), from < to else { return nil }
            return from..<to
        }
    }
}

/// `state`.
public enum EngineReportedState: Hashable, Sendable {
    case running
    /// It runs, and goes on without the app: on a server, for one.
    case elsewhere
    case seeding
    /// The user has to do something first (sign in again, answer a prompt); the text says what.
    case needsUser(String)
    /// The sign-in expired: the task waits for the login window of this account (the plugin's
    /// `accounts` id; nil for its first one) and goes on by itself once the user signed in.
    case needsLogin(account: String?, message: String)
    case completed
    case failed(String)
}

/// Where engine reports go. The coordinator implements it; the task store doubles as the cache the
/// list, Live Activities and background work read (plan section 5, rule 3).
@MainActor
public protocol EngineHost: AnyObject {
    func engine(_ taskID: UUID, stages: [TaskStage])
    func engine(_ taskID: UUID, progress: EngineProgress)
    func engine(_ taskID: UUID, fields: [String: FieldChange])
    func engine(_ taskID: UUID, files: [EngineFileInfo])
    /// `setFileName`: what the file, or the task's folder, is to be called. The user's own name stays;
    /// a folder is named once. Returns where the task's folder is now, when this moved it.
    func engine(_ taskID: UUID, fileName: String) -> URL?
    func engine(_ taskID: UUID, state: EngineReportedState)
    /// `save`: kept with the task and handed back on the next `start`.
    func engine(_ taskID: UUID, save: JSONValue)
    /// `create`: a subtask. `handle`: what the order cannot write down. Returns its id.
    @discardableResult
    func engine(_ taskID: UUID, create: SubtaskOrder, handle: (any TaskHandle)?) throws -> UUID
    func engine(_ taskID: UUID, subtask: UUID, _ action: SubtaskAction) throws
    /// The task a subtask is of.
    func parent(ofSubtask id: UUID) -> UUID?
    /// Whether the task's work goes on without its engine and without the app in front.
    func subtasksGoOn(_ taskID: UUID) -> Bool
    func waitsForSubtasks(_ taskID: UUID) -> Bool
    /// For built-in engines: a request fetched into a file of the task folder, in the background and in its
    /// hundreds (the segments of a stream). Not a task, unlike what a plugin asks for (`create`). Returns its id.
    func engine(_ taskID: UUID, transfer: TransferOrder) throws -> UUID
    func engine(_ taskID: UUID, cancelTransfer id: UUID)
}

/// A background download a built-in engine asks for: fetch this request into this file of its task folder.
public struct TransferOrder: Hashable, Sendable {
    public var request: DescriptorRequest
    /// Path inside the task folder, "/"-separated.
    public var file: String
    /// Somebody waits for it: it goes before the others, as far as the system does.
    public var isUrgent: Bool

    public init(request: DescriptorRequest, file: String, isUrgent: Bool = false) {
        self.request = request
        self.file = file
        self.isUrgent = isUrgent
    }
}

/// What can go wrong with a report or an order.
public enum EngineContractError: Error, Equatable, LocalizedError {
    case unknownTask
    case pathOutsideTaskFolder(String)
    case requestReferenceUnavailable(String)
    case noTransferService

    public var errorDescription: String? {
        switch self {
        case .unknownTask: return L("There is no such task")
        case .pathOutsideTaskFolder(let p): return L("The file path isn't inside the task's folder: \(p)")
        case .requestReferenceUnavailable(let r): return L("This request id is no longer valid: \(r)")
        case .noTransferService: return L("This platform has no delegated transfers")
        }
    }
}

extension DownloadEngine {
    /// Takes every offer as it is.
    @MainActor public func add(_ offer: EngineOffer) async throws -> EngineAnswer? { EngineAnswer() }

    @MainActor public func limit(files: Int) {}

    // Built-in engines that predate the contract take its messages through these defaults; an
    // engine overrides the ones it handles itself.

    @MainActor public func start(_ message: EngineStart) { start(message.taskID) }

    @MainActor public func update(_ taskID: UUID, _ message: EngineUpdate) {}

    @MainActor public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        switch reason {
        case .pause: pause(taskID)
        case .cancel(let deleteFiles): cancel(taskID, deleteFiles: deleteFiles)
        case .background: break // foreground-only engines hear about it through ForegroundOnlyEngine
        }
    }

    @MainActor public func endSeeding(_ taskID: UUID) { stop(taskID, reason: .pause, deadline: Date().addingTimeInterval(5)) }

    @MainActor public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {}

    @MainActor public func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent) {}

    @MainActor public func settingsChanged(_ change: SettingsChange) {}

    @MainActor public func priority(_ taskID: UUID, _ files: [WantedFile]) {}

    @MainActor public var playsUnfinished: Bool { false }

    @MainActor public func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart? { nil }

    @MainActor public func origin(_ taskID: UUID, _ entryID: UUID) -> FileOrigin? { nil }

    @MainActor public func film(_ taskID: UUID, _ entryID: UUID) -> FilmTimes? { nil }

    @MainActor public var handles: Set<EngineAbility> { [] }

    @MainActor public func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange { .refused }

    @MainActor public func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange { .refused }
}
