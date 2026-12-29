import Foundation

/// An engine runs the entries of a task. Calls come from the main actor. Engines live in platform
/// adapters (URLSession in DMApple), shared native components (libtorrent in TorrentKit) or plugin
/// runtimes (DMRuntime) and plug in here.
///
/// The coordinator talks to engines with the contract's messages (`start(EngineStart)`, `update`,
/// `stop(reason:)`, transfer events; see EngineContract.swift). Built-in engines written before the
/// contract implement only the three plain calls; the defaults map the messages onto them.
public protocol DownloadEngine: AnyObject {
    var ref: EngineRef { get }
    @MainActor func start(_ taskID: UUID)
    @MainActor func pause(_ taskID: UUID)
    @MainActor func cancel(_ taskID: UUID, deleteFiles: Bool)

    /// Asked before there is a task (NewTasks.swift): whether an address or a file is for this engine, and which files
    /// there are. Nil: it is not. Takes as long as it has to; the asking task is cancelled when nobody waits any more.
    @MainActor func add(_ offer: EngineOffer) async throws -> EngineAnswer?

    @MainActor func start(_ message: EngineStart)
    @MainActor func update(_ taskID: UUID, _ message: EngineUpdate)
    @MainActor func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date)
    /// The user has had enough of a task that only gives to others (`seeding`); it is done then.
    @MainActor func endSeeding(_ taskID: UUID)
    @MainActor func transferEvent(_ taskID: UUID, _ event: TransferEvent)
    /// How a subtask of the task goes.
    @MainActor func subtaskEvent(_ taskID: UUID, _ event: SubtaskEvent)
    /// The user saved the plugin's settings (architecture, the plugin's areas): all values, and which changed.
    @MainActor func settingsChanged(_ change: SettingsChange)
    /// How many files of one task may download at once; 0: any number. For engines that take several addresses.
    @MainActor func limit(files: Int)
    /// Files somebody plays, the most wanted first; empty: as before (WantedFiles.swift). May be ignored.
    @MainActor func priority(_ taskID: UUID, _ files: [WantedFile])
    /// Whether files of this engine can be read while they come (`readable`, `origin`).
    @MainActor var playsUnfinished: Bool { get }
    /// What of an unfinished file can be read, from `offset` on; nil: nothing there yet.
    @MainActor func readable(_ taskID: UUID, _ entryID: UUID, from offset: Int64) -> ReadablePart?
    /// Where the bytes that are not there yet can be read meanwhile; nil: the engine gets them itself (`priority`).
    @MainActor func origin(_ taskID: UUID, _ entryID: UUID) -> FileOrigin?
    /// What an unfinished file is in seconds, for a player that goes by time; nil: the engine does not know.
    @MainActor func film(_ taskID: UUID, _ entryID: UUID) -> FilmTimes?
    /// The user renames a file, or takes files out of the task (TaskFiles.swift). Asked about every file the engine
    /// may still have to do with, finished ones too. `path`: inside the task's folder.
    /// `handles`: also while the file downloads.
    @MainActor var handles: Set<EngineAbility> { get }
    @MainActor func rename(_ taskID: UUID, _ entryID: UUID, to path: String) -> FileChange
    @MainActor func leaveOut(_ taskID: UUID, _ entryIDs: Set<UUID>) -> FileChange
}

/// What an engine says to a change of the user's to its files.
public enum FileChange: Hashable, Sendable {
    /// The engine did it, on the disk too.
    case done
    /// The app may write it down, and do it to files that are finished.
    case app
    /// Not while the file is unfinished; a finished file is the app's.
    case refused
}
