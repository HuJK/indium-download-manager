import Foundation
import WebKit
import DMCore

/// Foreground-only engine for files that are made here rather than fetched: what a web page makes or posts for
/// (blob:/data: URLs, forms: WKDownload, which stops when the app is suspended), and what a plugin's program
/// makes (`ContentDownloads`).
@MainActor
final class WebObjectEngine: NSObject, ForegroundOnlyEngine {
    nonisolated let ref = EngineRef.webObject
    private let store: TaskStore
    private let layout: StorageLayout
    private var active: [ObjectIdentifier: Running] = [:]
    /// The task of a download WebKit has not named yet.
    private var pending: [ObjectIdentifier: UUID] = [:]
    /// Tasks whose page was told to go on and has not made its download yet.
    private var waiting: Set<UUID> = []
    private let contents: ContentDownloads

    private struct Running {
        var taskID: UUID
        var entryID: UUID
        var download: WKDownload
        var staged: URL
        var suggestedName: String
        var observation: NSKeyValueObservation?
    }

    init(store: TaskStore, layout: StorageLayout) {
        self.store = store
        self.layout = layout
        contents = ContentDownloads(store: store, layout: layout)
        super.init()
        // WKDownloads do not survive a relaunch.
        for task in store.allTasks where task.engine.id == ref.id && task.isActive {
            for entry in task.entries where entry.state == .downloading || entry.state == .queued {
                store.updateEntry(task: task.id, entry: entry.id) {
                    $0.state = .failed
                    $0.error = L("The WebKit download was interrupted. Go back to the page and download again")
                }
            }
        }
    }

    /// The page's own file (`HeldResponse`): it may make it now, or it is here already.
    func start(_ message: EngineStart) {
        if let content = message.handle as? any ContentHandle { return contents.start(message.taskID, content) }
        guard let held = message.handle as? HeldResponse else { return start(message.taskID) }
        held.take(message.taskID)
        update(message.taskID) { $0.state = .downloading; $0.error = nil }
        if case .bytes(let data) = held.content { return save(data, message.taskID, name: held.name) }
        waiting.insert(message.taskID)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, waiting.remove(message.taskID) != nil else { return }
            fail(message.taskID, L("The page didn't hand over the file. Go back to the page and download again"))
        }
    }

    /// Takes over the WKDownload a web view made for a task.
    func adopt(_ download: WKDownload, task: UUID) {
        waiting.remove(task)
        guard store.task(task) != nil else { return download.cancel { _ in } }
        pending[ObjectIdentifier(download)] = task
        download.delegate = self
    }

    private func update(_ taskID: UUID, _ change: (inout TaskEntry) -> Void) {
        guard let entry = store.task(taskID)?.entries.first else { return }
        store.updateEntry(task: taskID, entry: entry.id, change)
    }
    private func fail(_ taskID: UUID, _ reason: String) {
        update(taskID) { $0.state = .failed; $0.error = reason }
    }

    // MARK: Foreground

    /// A program's work stops with the app and starts over; WebKit's downloads are left to WebKit.
    func enterBackground() { contents.running.forEach { contents.pause($0, as: .needsForeground) } }

    func enterForeground() {
        for task in store.allTasks where task.engine.id == ref.id && task.state == .needsForeground { start(task.id) }
    }

    func start(_ taskID: UUID) {
        if contents.resume(taskID) { return }
        // There is no request to replay: the page has to start it again.
        store.update(taskID) { task in
            for i in task.entries.indices where task.entries[i].state != .completed {
                task.entries[i].state = .failed
                task.entries[i].error = L("The WebKit download can't be resumed. Go back to the page and download again")
            }
        }
    }

    func pause(_ taskID: UUID) {
        contents.pause(taskID)
        if waiting.remove(taskID) != nil { fail(taskID, L("Canceled")) }
        for (key, running) in active where running.taskID == taskID {
            running.download.cancel { _ in }
            active[key] = nil
            store.updateEntry(task: taskID, entry: running.entryID) {
                $0.state = .failed
                $0.error = L("Canceled")
            }
        }
    }

    func cancel(_ taskID: UUID, deleteFiles: Bool) {
        waiting.remove(taskID)
        contents.cancel(taskID)
        for (key, running) in active where running.taskID == taskID {
            running.download.cancel { _ in }
            try? FileManager.default.removeItem(at: running.staged)
            active[key] = nil
        }
        if deleteFiles, let task = store.task(taskID) {
            for case let saved? in task.entries.map(\.savedPath) {
                try? FileManager.default.removeItem(at: layout.root(for: task).appendingPathComponent(saved))
            }
        }
        store.remove(taskID)
    }
}

extension WebObjectEngine {
    /// A file a page made itself (a script's `GM_download` of a Blob): saved at once.
    private func save(_ data: Data, _ taskID: UUID, name: String) {
        guard let entry = store.task(taskID)?.entries.first else { return }
        let staged = layout.stagingDir.appendingPathComponent("\(entry.id.uuidString)-webkit")
        do {
            try FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
            try data.write(to: staged, options: .atomic)
        } catch { return fail(taskID, error.localizedDescription) }
        update(taskID) { $0.receivedBytes = Int64(data.count) }
        store.placeFinishedFile(taskID: taskID, entryID: entry.id, staged: staged, suggestedName: name, layout: layout)
    }
}

extension WebObjectEngine: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let key = ObjectIdentifier(download)
        guard let taskID = pending.removeValue(forKey: key), let entry = store.task(taskID)?.entries.first else { return nil }
        let name = FileNames.sanitize(suggestedFilename, fallback: "download")
        // The name was a stand-in until now; the user's stays (and gets this one's ending).
        store.update(taskID) { task in
            task.entries[0].name = name
            task.entries[0].expectedBytes = response.expectedContentLength > 0 ? response.expectedContentLength : nil
            if let url = response.url { task.entries[0].request = TaskRequest(url: url) }
            task.engineName = name
            if !task.hasOwnTitle, task.chosenName == nil { task.title = name }
        }

        try? FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
        let staged = layout.stagingDir.appendingPathComponent("\(entry.id.uuidString)-webkit")
        try? FileManager.default.removeItem(at: staged)
        let observation = download.progress.observe(\.completedUnitCount) { [weak self] progress, _ in
            let done = progress.completedUnitCount, total = progress.totalUnitCount
            Task { @MainActor in
                self?.store.updateEntry(task: taskID, entry: entry.id) {
                    $0.receivedBytes = done
                    if total > 0 { $0.expectedBytes = total }
                }
            }
        }
        active[key] = Running(taskID: taskID, entryID: entry.id, download: download, staged: staged,
                              suggestedName: name, observation: observation)
        return staged
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let running = active.removeValue(forKey: ObjectIdentifier(download)) else { return }
        store.placeFinishedFile(taskID: running.taskID, entryID: running.entryID, staged: running.staged,
                                suggestedName: running.suggestedName, layout: layout)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let running = active.removeValue(forKey: ObjectIdentifier(download)) else { return }
        try? FileManager.default.removeItem(at: running.staged)
        store.updateEntry(task: running.taskID, entry: running.entryID) {
            $0.state = .failed
            $0.error = L("The WebKit download was interrupted (\(error.localizedDescription)). Keep the app open")
        }
    }
}
