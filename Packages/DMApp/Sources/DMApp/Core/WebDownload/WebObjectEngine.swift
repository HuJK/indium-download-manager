import Foundation
import DMCore
import DMWeb

/// Foreground-only engine for files that are made here rather than fetched: what a web page makes or posts for
/// (blob:/data: URLs, forms: `PageDownload`, which stops when the app is suspended), and what a plugin's program
/// makes (`ContentDownloads`).
@MainActor
final class WebObjectEngine: ForegroundOnlyEngine {
    nonisolated let ref = EngineRef.webObject
    private let store: TaskStore
    private let layout: StorageLayout
    private var active: [ObjectIdentifier: Running] = [:]
    /// Tasks whose page was told to go on and has not made its download yet.
    private var waiting: Set<UUID> = []
    private let contents: ContentDownloads

    private struct Running {
        var taskID: UUID
        var entryID: UUID
        var download: any PageDownload
        var staged: URL
        var suggestedName: String
    }

    init(store: TaskStore, layout: StorageLayout) {
        self.store = store
        self.layout = layout
        contents = ContentDownloads(store: store, layout: layout)
        // They do not survive a relaunch.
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

    /// Takes over the download a page made for a task.
    func adopt(_ download: any PageDownload, task: UUID) {
        waiting.remove(task)
        guard let entry = store.task(task)?.entries.first else { return download.cancel() }
        let key = ObjectIdentifier(download), staged = layout.stagingDir.appendingPathComponent("\(entry.id.uuidString)-webkit")
        download.save(to: { [weak self] response in
            guard let self, store.task(task) != nil else { return nil }
            let name = FileNames.sanitize(response.name ?? "", fallback: "download")
            // The name was a stand-in until now; the user's stays (and gets this one's ending).
            store.update(task) { task in
                task.entries[0].name = name
                task.entries[0].expectedBytes = response.size
                if let url = response.url { task.entries[0].request = TaskRequest(url: url) }
                task.engineName = name
                if !task.hasOwnTitle, task.chosenName == nil { task.title = name }
            }
            try? FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: staged)
            active[key] = Running(taskID: task, entryID: entry.id, download: download, staged: staged, suggestedName: name)
            return staged
        }, progress: { [weak self] done, total in
            self?.store.updateEntry(task: task, entry: entry.id) {
                $0.receivedBytes = done
                if let total { $0.expectedBytes = total }
            }
        }, done: { [weak self] error in
            guard let self, let running = active.removeValue(forKey: key) else { return }
            guard let error else {
                return store.placeFinishedFile(taskID: task, entryID: entry.id, staged: staged, suggestedName: running.suggestedName, layout: layout)
            }
            try? FileManager.default.removeItem(at: staged)
            fail(task, L("The WebKit download was interrupted (\(error.localizedDescription)). Keep the app open"))
        })
    }

    private func update(_ taskID: UUID, _ change: (inout TaskEntry) -> Void) {
        guard let entry = store.task(taskID)?.entries.first else { return }
        store.updateEntry(task: taskID, entry: entry.id, change)
    }
    private func fail(_ taskID: UUID, _ reason: String) {
        update(taskID) { $0.state = .failed; $0.error = reason }
    }

    // MARK: Foreground

    /// A program's work stops with the app and starts over; a page's downloads are left to the web engine.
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
            running.download.cancel()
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
            running.download.cancel()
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
