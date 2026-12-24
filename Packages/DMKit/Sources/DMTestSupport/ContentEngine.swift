import DMCore
import Foundation

/// `builtin/webobj` without a web view: only the files a plugin's program makes.
@MainActor
public final class ContentEngine: DownloadEngine {
    public nonisolated let ref = EngineRef.webObject
    public let downloads: ContentDownloads
    private let store: TaskStore

    public init(store: TaskStore, layout: StorageLayout) {
        self.store = store
        downloads = ContentDownloads(store: store, layout: layout)
    }

    public func start(_ message: EngineStart) {
        guard let content = message.handle as? any ContentHandle else { return start(message.taskID) }
        downloads.start(message.taskID, content)
    }
    public func start(_ taskID: UUID) { _ = downloads.resume(taskID) }
    public func pause(_ taskID: UUID) { downloads.pause(taskID) }
    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        downloads.cancel(taskID)
        store.remove(taskID)
    }
}
