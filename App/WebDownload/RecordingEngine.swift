import DMCore
import SwiftUI
import UIKit
import WebKit

/// One recording: the page that moved into the task, still the same web view, whose player gets media
/// sources of ours (`MediaSourceScript.js`) and so loads the video without showing it.
@MainActor
@Observable
final class RecordingSession {
    let taskID: UUID
    let recorder: MediaSourceRecorder
    let tab: BrowserTab
    /// How far the page has loaded the video, and how long it is (0: unknown), in seconds.
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var isPlaying = false
    @ObservationIgnored private weak var engine: RecordingEngine?
    @ObservationIgnored private var lastReport = Date.distantPast
    @ObservationIgnored private var ending: Task<Void, Never>?

    init(taskID: UUID, recorder: MediaSourceRecorder, tab: BrowserTab, engine: RecordingEngine) {
        self.taskID = taskID
        self.recorder = recorder
        self.tab = tab
        self.engine = engine
    }

    func player(at position: Double, of duration: Double, playing: Bool, event: String) {
        self.position = position
        self.duration = duration
        if playing != isPlaying {
            isPlaying = playing
            engine?.playingChanged(self)
        }
        if playing { ending?.cancel(); ending = nil }
        if event == "ended" { ended() }
    }

    /// Played to the end: the recording is done, unless the page goes on (an ad before the video).
    private func ended() {
        ending?.cancel()
        ending = Task { [weak self] in
            var waited = 0.0
            repeat {
                try? await Task.sleep(for: .seconds(4))
                waited += 4
                guard let self, !Task.isCancelled else { return }
                // Something else is loaded but not playing yet: it gets a minute.
                if !recorder.hasMore || waited >= 60 { break }
            } while true
            guard let self, !Task.isCancelled else { return }
            engine?.finish(taskID)
        }
    }

    func progressed() {
        guard Date().timeIntervalSince(lastReport) > 0.5 else { return }
        lastReport = Date()
        engine?.progressed(self)
    }

    func locked() { failed("這個影片有 DRM 保護，錄下來的內容無法播放") }
    func failed(_ reason: String) { engine?.failed(taskID, reason) }

    /// The page's web view, kept in the window behind everything while nobody looks at it: out of the
    /// window WebKit slows its page down.
    func park() {
        guard let webView = tab.webView, let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        webView.frame = window.bounds
        window.insertSubview(webView, at: 0)
    }

    fileprivate func end() {
        ending?.cancel()
        recorder.pause()
        tab.tearDown()
    }
}

/// `builtin/recorder`: MSE 錄製. A task holds the page itself; what its player loads is kept as it comes
/// and put together into MP4 files at the end (`RecordedMovie`). The page cannot be opened again where it
/// was, so after the app was ended only what is there can still be saved.
///
/// Nothing plays, so WebKit has nothing to pause behind other apps; the app itself needs iOS 26's permit to go
/// on there (`BackgroundPermitProvider`). Without one the task waits until the app is in front again.
@MainActor
final class RecordingEngine: ForegroundOnlyEngine {
    nonisolated let ref = EngineRef.recorder
    private let store: TaskStore
    private let layout: StorageLayout
    private weak var coordinator: TaskCoordinator?
    private var sessions: [UUID: RecordingSession] = [:]
    private var saving: [UUID: Task<Void, Never>] = [:]

    init(store: TaskStore, layout: StorageLayout, coordinator: TaskCoordinator) {
        self.store = store
        self.layout = layout
        self.coordinator = coordinator
        let own = Set(store.tasks.filter { $0.engine.id == ref.id }.compactMap { Self.folderName($0) })
        for left in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !own.contains(left) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(left))
        }
        for task in store.tasks where task.engine.id == ref.id && task.state != .completed && task.state != .failed {
            pageGone(task.id)
        }
    }

    /// Recordings lie together, outside the tasks' own folders: they begin before there is a task.
    var root: URL { layout.stagingDir.appendingPathComponent("recordings", isDirectory: true) }

    func session(_ taskID: UUID) -> RecordingSession? { sessions[taskID] }
    func isSaving(_ taskID: UUID) -> Bool { saving[taskID] != nil }
    /// The page is gone, what it brought is still here.
    func hasLeft(_ taskID: UUID) -> Bool {
        guard let task = store.task(taskID), task.state != .completed, sessions[taskID] == nil, let folder = folder(task) else { return false }
        return FileManager.default.fileExists(atPath: folder.path)
    }

    // MARK: The page becomes a task

    func begin(_ recorder: MediaSourceRecorder, tab: BrowserTab, from browser: RichBrowser, name: String, source: TaskSource,
               placement: TaskPlacement) {
        var entry = TaskEntry(name: name, request: TaskRequest(url: source.originURL ?? URL(string: "about:blank")!), expectedBytes: nil)
        entry.state = .downloading
        var task = DownloadTask(title: name, kind: ref.taskKind, engine: ref, source: source, entries: [entry])
        task.directory = placement.cleanDirectory
        task.place(name: placement.cleanName, title: placement.cleanTitle)
        task.engineState = .object(["folder": .string(recorder.folder.lastPathComponent)])
        store.add(task)
        let session = RecordingSession(taskID: task.id, recorder: recorder, tab: tab, engine: self)
        sessions[task.id] = session
        recorder.task = session
        browser.handOver(tab)
        session.park()
        tab.webView?.configuration.preferences.inactiveSchedulingPolicy = .none // not slowed down out of sight
        coordinator?.backgroundPermits?.requestPermit()
        browser.capturedCount += 1
        browser.model?.showBanner("開始錄製：\(task.title)")
    }

    func progressed(_ session: RecordingSession) {
        let bytes = session.recorder.bytes, part = session.duration > 0 ? session.position / session.duration : 0
        let expected = part > 0.02 ? max(bytes, Int64(Double(bytes) / min(1, part))) : nil
        // A live stream has no size, also when an ad before it had one.
        if expected == nil, let entry = store.task(session.taskID)?.entries.first, entry.expectedBytes != nil {
            store.updateEntry(task: session.taskID, entry: entry.id) { $0.expectedBytes = nil }
        }
        coordinator?.engine(session.taskID, progress: EngineProgress(receivedBytes: bytes, expectedBytes: expected))
    }

    func playingChanged(_ session: RecordingSession) {
        guard let task = store.task(session.taskID), let entry = task.entries.first, entry.state != .completed, entry.state != .failed else { return }
        if session.isPlaying, entry.state != .downloading {
            store.updateEntry(task: task.id, entry: entry.id) { $0.state = .downloading; $0.error = nil }
        }
    }

    // MARK: Messages

    func start(_ taskID: UUID) {
        guard saving[taskID] == nil else { return }
        guard let session = sessions[taskID] else { return finish(taskID) } // the page is gone: what is there is saved
        set(taskID, .downloading)
        session.recorder.play()
    }

    func pause(_ taskID: UUID) {
        guard let session = sessions[taskID] else { return }
        session.recorder.pause()
        set(taskID, .paused)
    }

    func cancel(_ taskID: UUID, deleteFiles: Bool) {
        saving.removeValue(forKey: taskID)?.cancel()
        let session = sessions.removeValue(forKey: taskID)
        session?.end()
        let folder = store.task(taskID).flatMap(folder)
        Task {
            await session?.recorder.close()
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
        if deleteFiles, let task = store.task(taskID) {
            for case let saved? in task.entries.map(\.savedPath) {
                try? FileManager.default.removeItem(at: layout.downloadsRoot.appendingPathComponent(saved))
            }
            if !task.worksApart, let coordinator { try? FileManager.default.removeItem(at: coordinator.folder(for: task)) }
        }
        store.remove(taskID)
    }

    // MARK: The end

    /// Closes the page and makes the files. The recording itself stays until they are in place, so a
    /// failure can be tried again.
    func finish(_ taskID: UUID) {
        guard saving[taskID] == nil, let task = store.task(taskID), let folder = folder(task), task.state != .completed else { return }
        let session = sessions.removeValue(forKey: taskID)
        session?.end()
        set(taskID, .downloading)
        let output = layout.stagingDir.appendingPathComponent("recorded-\(taskID.uuidString)", isDirectory: true)
        saving[taskID] = Task { [weak self] in
            await session?.recorder.close()
            let result = await Task.detached { Result { try Self.assemble(folder, into: output) } }.value
            guard let self, !Task.isCancelled else { return }
            saving[taskID] = nil
            defer { try? FileManager.default.removeItem(at: output) }
            switch result {
            case .success(let files):
                place(files, of: taskID)
                try? FileManager.default.removeItem(at: folder)
            case .failure(let error):
                set(taskID, .failed, error.localizedDescription)
            }
        }
    }

    /// One file per media source the page had; the short ones besides the video (a stub) are left out.
    private nonisolated static func assemble(_ folder: URL, into output: URL) throws -> [URL] {
        let parts = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap { Int($0) }.sorted()
        var movies: [RecordedMovie] = [], problem: (any Error)?
        for part in parts {
            do { movies += try RecordedMovie.read(folder.appendingPathComponent(String(part))) } catch { problem = error }
        }
        if let longest = movies.map(\.duration).max(), longest > 1 { movies.removeAll { $0.duration < 1 } }
        guard !movies.isEmpty else { throw problem ?? RecordedMovie.Failure.nothing }
        // The longest is the video and gets the task's name; an ad before it does not.
        movies.sort { $0.duration > $1.duration }
        return try movies.enumerated().map { i, movie in
            let file = output.appendingPathComponent("\(i)." + (movie.hasVideo ? "mp4" : "m4a"))
            try movie.write(to: file)
            return file
        }
    }

    private func place(_ files: [URL], of taskID: UUID) {
        guard let task = store.task(taskID), let first = task.entries.first, let coordinator else { return }
        let base = FileNames.stem(task.finalName)
        store.update(taskID) { task in
            for (i, file) in files.enumerated() {
                let name = (i == 0 ? base : "\(base) (\(i + 1))") + "." + file.pathExtension
                if i < task.entries.count { task.entries[i].name = name } else {
                    task.entries.append(TaskEntry(name: name, path: first.path, request: first.request, expectedBytes: nil))
                }
            }
            task.engineState = nil
        }
        // An ad came along: the files go in a folder of the video's name.
        coordinator.decideKind(taskID, made: Set((store.task(taskID)?.entries ?? []).prefix(files.count).map(\.id)))
        // The name in the window ended in ".mp4" before anyone knew what it would be.
        if files.count == 1, task.chosenName != nil { store.update(taskID) { $0.chosenName = base + "." + files[0].pathExtension } }
        for (entry, file) in zip(store.task(taskID)?.entries ?? [], files) {
            store.placeFinishedFile(taskID: taskID, entryID: entry.id, staged: file, suggestedName: entry.name, layout: layout)
        }
    }

    func failed(_ taskID: UUID, _ reason: String) {
        sessions.removeValue(forKey: taskID)?.end()
        set(taskID, .failed, reason)
    }

    /// The page is no more (the app was ended, WebKit's process died): what is there can be saved.
    func pageGone(_ taskID: UUID) {
        sessions.removeValue(forKey: taskID)?.end()
        set(taskID, .needsUser, "網頁已經關閉，不能再接著抓")
    }

    /// The tab's web process died.
    func pageGone(tab: BrowserTab) {
        if let session = sessions.values.first(where: { $0.tab === tab }) { pageGone(session.taskID) }
    }

    // MARK: Behind other apps

    func enterBackground() {
        for id in sessions.keys where store.task(id)?.state == .downloading {
            set(id, .needsForeground)
        }
    }

    func enterForeground() {
        for id in sessions.keys where store.task(id)?.state == .needsForeground { set(id, .downloading) }
    }

    func needsForeground(_ taskID: UUID) -> Bool { sessions[taskID] != nil || saving[taskID] != nil }

    // MARK: Small things

    private func set(_ taskID: UUID, _ state: TaskState, _ error: String? = nil) {
        store.update(taskID) { task in
            for i in task.entries.indices where task.entries[i].state != .completed {
                task.entries[i].state = state
                task.entries[i].error = error
            }
        }
    }

    private static func folderName(_ task: DownloadTask) -> String? {
        guard case .object(let state)? = task.engineState, case .string(let name)? = state["folder"], UUID(uuidString: name) != nil else { return nil }
        return name
    }

    private func folder(_ task: DownloadTask) -> URL? { Self.folderName(task).map { root.appendingPathComponent($0, isDirectory: true) } }
}
