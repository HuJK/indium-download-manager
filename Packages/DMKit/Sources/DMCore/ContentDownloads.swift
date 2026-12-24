import Foundation

/// The part of `builtin/webobj` that needs no web page: files a plugin's program makes for a task
/// (`ContentHandle`). The program needs the app; a paused one starts over, for as long as its handle lasts.
@MainActor
public final class ContentDownloads {
    private struct Job {
        let content: any ContentHandle
        var work: Task<Void, Never>?
    }
    private let store: TaskStore
    private let layout: StorageLayout
    private var jobs: [UUID: Job] = [:]

    public init(store: TaskStore, layout: StorageLayout) {
        self.store = store
        self.layout = layout
    }

    public func holds(_ taskID: UUID) -> Bool { jobs[taskID] != nil }

    public func start(_ taskID: UUID, _ content: any ContentHandle) {
        content.take()
        jobs[taskID] = Job(content: content)
        run(taskID)
    }

    /// Goes on with a task that was paused, or failed; false: nothing is left to do it with.
    public func resume(_ taskID: UUID) -> Bool {
        guard let job = jobs[taskID], job.content.gone == nil else { return false }
        if job.work == nil { run(taskID) }
        return true
    }

    public func pause(_ taskID: UUID, as state: TaskState = .paused) {
        guard let work = jobs[taskID]?.work else { return }
        jobs[taskID]?.work = nil
        work.cancel()
        update(taskID) { $0.state = state; $0.receivedBytes = 0 }
    }

    public func cancel(_ taskID: UUID) {
        guard let job = jobs.removeValue(forKey: taskID) else { return }
        job.work?.cancel()
        job.content.end()
    }

    public var running: [UUID] { jobs.filter { $0.value.work != nil }.map(\.key) }

    private func run(_ taskID: UUID) {
        guard let content = jobs[taskID]?.content else { return }
        update(taskID) { $0.state = .downloading; $0.error = nil; $0.receivedBytes = 0 }
        jobs[taskID]?.work = Task { [weak self] in
            do {
                let made = try await content.produce { received, expected in
                    Task { @MainActor in
                        guard let self, self.jobs[taskID]?.work != nil else { return }
                        self.update(taskID) { $0.receivedBytes = received; if let expected { $0.expectedBytes = expected } }
                    }
                }
                guard let self, !Task.isCancelled, self.jobs[taskID] != nil else { return try FileManager.default.removeItem(at: made.file) }
                self.finish(taskID, made)
            } catch {
                guard let self, !Task.isCancelled, self.jobs[taskID] != nil else { return }
                self.jobs[taskID]?.work = nil
                self.update(taskID) { $0.state = .failed; $0.error = error.localizedDescription }
            }
        }
    }

    private func finish(_ taskID: UUID, _ made: ProducedContent) {
        guard let entry = store.task(taskID)?.entries.first else { return cancel(taskID) }
        // What the program called it may lack the ending its type has.
        let ending = FileNames.ending(for: made.contentType) ?? made.file.pathExtension
        func complete(_ name: String) -> String { (name as NSString).pathExtension.isEmpty && !ending.isEmpty ? name + "." + ending : name }
        if !entry.name.isEmpty { update(taskID) { $0.name = complete($0.name) } }
        store.placeFinishedFile(taskID: taskID, entryID: entry.id, staged: made.file, suggestedName: complete("download"), layout: layout)
        jobs.removeValue(forKey: taskID)?.content.end()
    }

    private func update(_ taskID: UUID, _ change: (inout TaskEntry) -> Void) {
        guard let entry = store.task(taskID)?.entries.first else { return }
        store.updateEntry(task: taskID, entry: entry.id, change)
    }
}

extension FileNames {
    /// The usual file name ending of a content type.
    public static func ending(for contentType: String?) -> String? {
        switch contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "video/mp4": "mp4"
        case "video/webm": "webm"
        case "video/x-matroska": "mkv"
        case "video/mp2t": "ts"
        case "audio/mp4", "audio/m4a", "audio/x-m4a": "m4a"
        case "audio/ogg": "ogg"
        case "video/quicktime": "mov"
        case "audio/mpeg": "mp3"
        case "application/zip": "zip"
        case "text/plain": "txt"
        case "application/json": "json"
        default: nil
        }
    }
}
