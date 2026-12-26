import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An answer the app has begun to receive before there was a task (`TaskHandleKind.response`).
@MainActor
public protocol ArrivingResponse: TaskHandle {
    /// The rest of it goes into this entry's file (`adopt`, `attach`).
    func arrive(in engine: any WebFileEngine, taskID: UUID, entryID: UUID) throws
}

/// The engine of ordinary files (`builtin/http`). It also takes what already runs when the user makes a task of it.
public protocol WebFileEngine: DownloadEngine {
    /// Starts a request before any task holds it. The request carries its own cookies; the engine keeps none.
    @MainActor func provisional(_ request: URLRequest) -> ProvisionalDownload
    /// The user said yes: the download is now the entry's (no second request). The entry should be in the store already.
    @MainActor func attach(_ download: ProvisionalDownload, taskID: UUID, entryID: UUID)
    /// Takes a response the proxy holds into an entry of a task already in the store.
    /// - Parameter validator: `If-Range` for its rest.
    @MainActor func adopt(taskID: UUID, entryID: UUID, resumable: Bool, validator: String?) throws -> AdoptedTransfer
}
