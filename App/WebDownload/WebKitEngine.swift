import Foundation
import WebKit
import DMCore

/// Foreground-only engine for downloads URLSession cannot replay (blob:/data: URLs, POST forms).
/// It wraps WKDownload, which stops when the app is suspended.
@MainActor
final class WebKitEngine: NSObject, DownloadEngine {
    nonisolated let ref = EngineRef.webKit
    private let store: TaskStore
    private let layout: StorageLayout
    private var active: [ObjectIdentifier: Running] = [:]
    private var pendingSource: [ObjectIdentifier: TaskSource] = [:]
    /// What the user set in the new-task window, until WebKit names the file.
    private var pendingPlacement: [ObjectIdentifier: TaskPlacement] = [:]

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
        super.init()
        // WKDownloads do not survive a relaunch.
        for task in store.tasks where task.engine.id == ref.id && task.isActive {
            for entry in task.entries where entry.state == .downloading || entry.state == .queued {
                store.updateEntry(task: task.id, entry: entry.id) {
                    $0.state = .failed
                    $0.error = "WebKit 下載已中斷，請回到網頁重新下載"
                }
            }
        }
    }

    /// Takes over a WKDownload created by a web view. The task appears once WebKit knows the file name.
    func adopt(_ download: WKDownload, source: TaskSource, placement: TaskPlacement = TaskPlacement()) {
        pendingSource[ObjectIdentifier(download)] = source
        pendingPlacement[ObjectIdentifier(download)] = placement
        download.delegate = self
    }

    func start(_ taskID: UUID) {
        // There is no request to replay: the page has to start it again.
        store.update(taskID) { task in
            for i in task.entries.indices where task.entries[i].state != .completed {
                task.entries[i].state = .failed
                task.entries[i].error = "WebKit 下載無法續傳，請回到網頁重新下載"
            }
        }
    }

    func pause(_ taskID: UUID) {
        for (key, running) in active where running.taskID == taskID {
            running.download.cancel { _ in }
            active[key] = nil
            store.updateEntry(task: taskID, entry: running.entryID) {
                $0.state = .failed
                $0.error = "已取消"
            }
        }
    }

    func cancel(_ taskID: UUID, deleteFiles: Bool) {
        for (key, running) in active where running.taskID == taskID {
            running.download.cancel { _ in }
            try? FileManager.default.removeItem(at: running.staged)
            active[key] = nil
        }
        if deleteFiles, let task = store.task(taskID) {
            for case let saved? in task.entries.map(\.savedPath) {
                try? FileManager.default.removeItem(at: layout.downloadsRoot.appendingPathComponent(saved))
            }
        }
        store.remove(taskID)
    }
}

extension WebKitEngine {
    /// A file a page made itself (a script's `GM_download` of a Blob): saved at once as a finished task
    /// of this engine, like a `blob:` download. Returns the task.
    func save(_ data: Data, name: String, source: TaskSource, placement: TaskPlacement = TaskPlacement()) throws -> UUID {
        let name = FileNames.sanitize(name, fallback: "download")
        var entry = TaskEntry(name: name, request: TaskRequest(url: URL(string: "about:blank")!), expectedBytes: Int64(data.count))
        entry.state = .downloading
        var task = DownloadTask(title: name, kind: .file, engine: ref, source: source, entries: [entry])
        task.directory = placement.cleanDirectory
        task.place(name: placement.cleanName, title: placement.cleanTitle)
        entry = task.entries[0]
        try FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
        let staged = layout.stagingDir.appendingPathComponent("\(entry.id.uuidString)-webkit")
        try data.write(to: staged, options: .atomic)
        store.add(task)
        store.updateEntry(task: task.id, entry: entry.id) { $0.receivedBytes = Int64(data.count) }
        store.placeFinishedFile(taskID: task.id, entryID: entry.id, staged: staged, suggestedName: name, layout: layout)
        return task.id
    }
}

extension WebKitEngine: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let key = ObjectIdentifier(download)
        let source = pendingSource.removeValue(forKey: key) ?? TaskSource()
        let placement = pendingPlacement.removeValue(forKey: key) ?? TaskPlacement()
        let name = FileNames.sanitize(suggestedFilename, fallback: "download")
        let request = TaskRequest(url: response.url ?? URL(string: "about:blank")!)
        var entry = TaskEntry(name: name, request: request,
                              expectedBytes: response.expectedContentLength > 0 ? response.expectedContentLength : nil)
        entry.state = .downloading
        var task = DownloadTask(title: name, kind: .file, engine: ref, source: source, entries: [entry])
        // The name and place the user set in the new-task window.
        task.directory = placement.cleanDirectory
        task.place(name: placement.cleanName, title: placement.cleanTitle)
        entry = task.entries[0]
        store.add(task)

        try? FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
        let staged = layout.stagingDir.appendingPathComponent("\(entry.id.uuidString)-webkit")
        try? FileManager.default.removeItem(at: staged)
        let observation = download.progress.observe(\.completedUnitCount) { [weak self] progress, _ in
            let done = progress.completedUnitCount, total = progress.totalUnitCount
            Task { @MainActor in
                self?.store.updateEntry(task: task.id, entry: entry.id) {
                    $0.receivedBytes = done
                    if total > 0 { $0.expectedBytes = total }
                }
            }
        }
        active[key] = Running(taskID: task.id, entryID: entry.id, download: download, staged: staged,
                              suggestedName: name, observation: observation)
        AppModel.shared.showBanner("已加入下載：\(name)（WebKit，請保持前景）")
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
            $0.error = "WebKit 下載中斷（\(error.localizedDescription)），請保持前景"
        }
    }
}
