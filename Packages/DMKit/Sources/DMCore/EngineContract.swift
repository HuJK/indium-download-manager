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
    /// The delegated transfers this task has, and how far each got.
    public var transfers: [TransferStatus]
    /// The task's folder: the only place the engine may write.
    public var folder: URL
    /// Task options changed while the engine was not running.
    public var pendingOptions: [String: JSONValue]
    /// `Cookie` headers for the files whose request says `cookies: "jar"` (by entry id), read from
    /// the plugin's login data just now. Never stored with the task.
    public var cookieHeaders: [UUID: String] = [:]

    public init(taskID: UUID, descriptor: TaskDescriptor, savedState: JSONValue? = nil, transfers: [TransferStatus] = [],
                folder: URL, pendingOptions: [String: JSONValue] = [:]) {
        self.taskID = taskID
        self.descriptor = descriptor
        self.savedState = savedState
        self.transfers = transfers
        self.folder = folder
        self.pendingOptions = pendingOptions
    }
}

/// `update`: something about a running task changed.
public enum EngineUpdate: Hashable, Sendable {
    /// Task options (the `taskOptions` fields) the user changed.
    case options([String: JSONValue])
    /// A new descriptor, e.g. made after the user signed in again.
    case descriptor(TaskDescriptor)
}

/// `progress`.
public struct EngineProgress: Hashable, Sendable {
    public var receivedBytes: Int64
    public var expectedBytes: Int64?
    /// Bytes per second.
    public var downloadRate: Int64?
    public var uploadRate: Int64?
    /// What the engine is doing ("下載中", "合併中"), in its own words.
    public var phase: String?
    /// Values for the plugin's `taskInfo` fields.
    public var info: [String: JSONValue]

    public init(receivedBytes: Int64, expectedBytes: Int64? = nil, downloadRate: Int64? = nil, uploadRate: Int64? = nil,
                phase: String? = nil, info: [String: JSONValue] = [:]) {
        self.receivedBytes = receivedBytes
        self.expectedBytes = expectedBytes
        self.downloadRate = downloadRate
        self.uploadRate = uploadRate
        self.phase = phase
        self.info = info
    }
}

/// One file in a `files` report: a path inside the task folder.
public struct EngineFileInfo: Hashable, Sendable, Codable {
    public var path: String
    public var size: Int64?
    public var receivedBytes: Int64

    public init(path: String, size: Int64? = nil, receivedBytes: Int64 = 0) {
        self.path = path
        self.size = size
        self.receivedBytes = receivedBytes
    }
}

/// `state`.
public enum EngineReportedState: Hashable, Sendable {
    case running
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
    func engine(_ taskID: UUID, progress: EngineProgress)
    func engine(_ taskID: UUID, files: [EngineFileInfo])
    /// `setFileName`: what the file, or the task's folder, is to be called. The user's own name stays;
    /// a folder is named once. Returns where the task's folder is now, when this moved it.
    func engine(_ taskID: UUID, fileName: String) -> URL?
    func engine(_ taskID: UUID, state: EngineReportedState)
    /// `save`: kept with the task and handed back on the next `start`.
    func engine(_ taskID: UUID, save: JSONValue)
    /// `transfer`: asks the app to fetch a request into a file of the task folder. Returns its id.
    func engine(_ taskID: UUID, transfer: TransferOrder) throws -> UUID
    func engine(_ taskID: UUID, cancelTransfer id: UUID)
}

/// A delegated transfer an engine asks for: fetch this request into this file of its task folder.
public struct TransferOrder: Hashable, Sendable {
    public var request: DescriptorRequest
    /// Path inside the task folder, "/"-separated.
    public var file: String

    public init(request: DescriptorRequest, file: String) {
        self.request = request
        self.file = file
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
        case .unknownTask: return "沒有這個任務"
        case .pathOutsideTaskFolder(let p): return "檔案路徑不在任務資料夾裡：\(p)"
        case .requestReferenceUnavailable(let r): return "這個請求代號已經失效：\(r)"
        case .noTransferService: return "這個平台沒有委託傳輸"
        }
    }
}

extension DownloadEngine {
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

    @MainActor public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {}
}
