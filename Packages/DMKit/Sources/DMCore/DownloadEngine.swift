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

    @MainActor func start(_ message: EngineStart)
    @MainActor func update(_ taskID: UUID, _ message: EngineUpdate)
    @MainActor func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date)
    @MainActor func transferEvent(_ taskID: UUID, _ event: TransferEvent)
}
