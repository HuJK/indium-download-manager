import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The engine area of a converted Gopeed extension (plan section 14), one per plugin. It speaks the
/// engine contract with the coordinator:
///
/// ```
/// start → onStart (may change the request)
///       ├ an ordinary URL → delegated transfer (background URLSession); nothing else runs meanwhile
///       └ a blob: URL → the runtime that created it produces the file into the task folder
/// transfer failed → onError; if it calls continue(), transfer again with the request it left
///                   (a blob: URL starts over from onStart: the old one was used up)
/// transfer done / file produced → onDone → completed
/// ```
///
/// Each event gets a fresh runtime, as in Gopeed. A runtime that created a blob URL stays open until
/// the file is produced, so the function that makes the content and the code that saves it live in
/// one runtime for the task's lifetime: no separate stream engine, no hand-over between engines.
///
/// Only the JS work needs the app running. While a task waits for its transfer the engine holds no
/// runtime, and the transfer goes on in the background; going to the background stops JS work (the
/// entries wait in 「需要前景」), unless a background permit keeps the app running.
@MainActor
public final class GopeedEngine: ForegroundOnlyEngine {
    public nonisolated let ref: EngineRef
    public weak var coordinator: TaskCoordinator?
    /// How many times in a row onError may restart one task.
    public static let maxRetries = 5

    private let store: TaskStore
    private let makeHost: @MainActor () -> GopeedExtensionHost?
    private let blobs: GopeedBlobRegistry?
    private let log: @MainActor (String) -> Void
    private var isForeground = true

    private struct Run {
        let token = UUID()
        var work: Task<Void, Never>?
        var transfer: UUID?
        var rate = RateMeter()
    }
    private var runs: [UUID: Run] = [:]
    private var retries: [UUID: Int] = [:]

    /// - Parameters:
    ///   - makeHost: the extension with its current settings, made for every event.
    ///   - blobs: where `gopeed.runtime.blob` URLs live; nil leaves blob results failing.
    public init(ref: EngineRef, store: TaskStore, blobs: GopeedBlobRegistry?,
                log: @escaping @MainActor (String) -> Void = { NSLog("%@", $0) },
                makeHost: @escaping @MainActor () -> GopeedExtensionHost?) {
        self.ref = ref
        self.store = store
        self.blobs = blobs
        self.log = log
        self.makeHost = makeHost
    }

    private var host: EngineHost? { coordinator }

    // MARK: Contract

    public func start(_ message: EngineStart) {
        let id = message.taskID
        guard let task = store.task(id) else { return }
        if runs[id] != nil { return }
        // After a relaunch: a transfer that was under way is waited for, not started again.
        if let saved = message.savedState?["transfer"]?.stringValue.flatMap(UUID.init(uuidString:)),
           let status = message.transfers.first(where: { $0.id == saved }) {
            switch status.phase {
            case .running:
                runs[id] = Run(transfer: saved)
                host?.engine(id, state: .running)
                return
            case .finished:
                runs[id] = Run(transfer: saved)
                return transferEvent(id, .finished(id: saved, file: status.file))
            case .failed:
                runs[id] = Run(transfer: saved)
                return transferEvent(id, .failed(id: saved, file: status.file, message: status.error ?? "下載失敗"))
            case .cancelled:
                break
            }
        }
        begin(task, folder: message.folder)
    }

    public func start(_ taskID: UUID) {
        guard let task = store.task(taskID), let coordinator else { return }
        start(coordinator.startMessage(for: task))
    }

    public func pause(_ taskID: UUID) { stop(taskID, reason: .pause, deadline: Date()) }

    public func cancel(_ taskID: UUID, deleteFiles: Bool) {
        stop(taskID, reason: .cancel(deleteFiles: deleteFiles), deadline: Date())
    }

    public func stop(_ taskID: UUID, reason: EngineStopReason, deadline: Date) {
        halt(taskID)
        retries[taskID] = nil
        switch reason {
        case .pause:
            setEntries(taskID, .paused)
        case .background:
            setEntries(taskID, .needsForeground)
        case .cancel(let deleteFiles):
            if deleteFiles, let task = store.task(taskID), let coordinator {
                if task.kind == .folder {
                    try? FileManager.default.removeItem(at: coordinator.folder(for: task))
                } else if let root = coordinator.layout?.downloadsRoot {
                    for case let saved? in task.entries.map(\.savedPath) {
                        try? FileManager.default.removeItem(at: root.appendingPathComponent(saved))
                    }
                }
            }
            if let task = store.task(taskID), task.kind == .file, let coordinator {
                try? FileManager.default.removeItem(at: coordinator.folder(for: task))
            }
            store.remove(taskID)
        }
    }

    public func transferEvent(_ taskID: UUID, _ event: TransferEvent) {
        switch event {
        case .progress(let id, let received, let expected):
            guard runs[taskID]?.transfer == id else { return }
            let rate = runs[taskID]?.rate.add(received)
            host?.engine(taskID, progress: EngineProgress(receivedBytes: received, expectedBytes: expected, downloadRate: rate))
        case .finished(let id, let file):
            guard runs[taskID]?.transfer == id else { return }
            runs[taskID]?.transfer = nil
            let size = coordinator.flatMap { c in store.task(taskID).map { c.folder(for: $0).appendingPathComponent(file) } }
                .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?.int64Value
            host?.engine(taskID, files: [EngineFileInfo(path: file, size: size, receivedBytes: size ?? 0)])
            finish(taskID)
        case .failed(let id, _, let message):
            guard runs[taskID]?.transfer == id else { return }
            runs[taskID] = nil
            failed(taskID, message)
        }
    }

    // MARK: Foreground

    public func enterBackground() {
        isForeground = false
        // Waiting for a transfer needs nothing from the app; JS work stops until the app is back.
        for (id, run) in runs where run.transfer == nil {
            halt(id)
            setEntries(id, .needsForeground)
        }
    }

    public func enterForeground() {
        isForeground = true
        for task in store.tasks where task.engine.id == ref.id
            && task.entries.contains(where: { $0.state == .needsForeground }) && runs[task.id] == nil {
            start(task.id)
        }
    }

    /// Only JS work needs the app (and a background permit); a delegated transfer does not.
    public func needsForeground(_ taskID: UUID) -> Bool { runs[taskID]?.transfer == nil }

    // MARK: Events

    private func begin(_ task: DownloadTask, folder: URL) {
        guard let entry = task.entries.first(where: { $0.state != .completed }) else {
            host?.engine(task.id, state: .completed)
            return
        }
        guard isForeground else {
            setEntries(task.id, .needsForeground)
            return
        }
        host?.engine(task.id, state: .running)
        let taskID = task.id
        var run = Run()
        let token = run.token
        run.work = Task { [weak self] in
            await self?.prepare(taskID, entry: entry, folder: folder, token: token)
        }
        runs[taskID] = run
    }

    /// onStart, then the transfer or the blob.
    private func prepare(_ taskID: UUID, entry: TaskEntry, folder: URL, token: UUID) async {
        var request = entry.request
        do {
            guard let extensionHost = makeHost() else { throw UserFacingError("插件已移除或停用") }
            if extensionHost.handles(event: "onStart", request: request),
               let task = store.task(taskID) {
                let snapshot = Self.snapshot(task, entry, request: request, status: "running")
                if let result = try await extensionHost.runTaskEvent("onStart", task: snapshot) {
                    request = result.request
                }
            }
            try Task.checkCancellation()
            guard runs[taskID]?.token == token else { return }
            if request != entry.request {
                store.updateEntry(task: taskID, entry: entry.id) { $0.request = request }
            }
            let name = Self.fileName(entry, request: request)
            if request.isBlob {
                do {
                    try await produce(taskID, request: request, name: name, folder: folder, token: token)
                } catch {
                    // Producing the file is the download: its failures go through onError.
                    guard runs[taskID]?.token == token, !(error is CancellationError), !Task.isCancelled else { return }
                    runs[taskID] = nil
                    failed(taskID, error.localizedDescription)
                }
            } else {
                guard let host else { throw UserFacingError("沒有委託傳輸") }
                let order = TransferOrder(request: .request(request), file: name)
                let transfer = try host.engine(taskID, transfer: order)
                guard runs[taskID]?.token == token else {
                    host.engine(taskID, cancelTransfer: transfer)
                    return
                }
                runs[taskID]?.work = nil
                runs[taskID]?.transfer = transfer
                host.engine(taskID, save: .object(["transfer": .string(transfer.uuidString)]))
                if entry.name.isEmpty { host.engine(taskID, files: [EngineFileInfo(path: name)]) }
            }
        } catch {
            guard runs[taskID]?.token == token, !(error is CancellationError), !Task.isCancelled else { return }
            runs[taskID] = nil
            // onStart failed (a MessageError, a closed runtime): the task fails with its message.
            failed(taskID, error.localizedDescription, runErrorEvent: false)
        }
    }

    /// Opens a blob the extension made and puts the file in the task folder.
    private func produce(_ taskID: UUID, request: TaskRequest, name: String, folder: URL, token: UUID) async throws {
        guard let blobs else { throw UserFacingError("這個插件產生的檔案無法在這裡開啟") }
        let opened = try await blobs.open(request.url, openID: taskID) { [weak self] progress in
            Task { @MainActor in
                guard let self, self.runs[taskID]?.token == token else { return }
                let rate = self.runs[taskID]?.rate.add(progress.received)
                self.host?.engine(taskID, progress: EngineProgress(receivedBytes: progress.received,
                                                                    expectedBytes: progress.expected, downloadRate: rate))
            }
        }
        guard runs[taskID]?.token == token, !Task.isCancelled else {
            try? FileManager.default.removeItem(at: opened.file)
            return
        }
        var fileName = name
        if (fileName as NSString).pathExtension.isEmpty {
            fileName += Self.fileExtension(for: opened.contentType)
        }
        let target = folder.appendingPathComponent(fileName)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: opened.file, to: target)
        let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value
        host?.engine(taskID, files: [EngineFileInfo(path: fileName, size: size, receivedBytes: size ?? 0)])
        finish(taskID)
    }

    /// onDone, then completed.
    private func finish(_ taskID: UUID) {
        retries[taskID] = nil
        var run = runs[taskID] ?? Run()
        let token = run.token
        run.work = Task { [weak self] in
            guard let self else { return }
            if let task = self.store.task(taskID), let entry = task.entries.first(where: { $0.state != .completed }),
               let extensionHost = self.makeHost(), extensionHost.handles(event: "onDone", request: entry.request) {
                let snapshot = Self.snapshot(task, entry, request: entry.request, status: "done")
                do {
                    _ = try await extensionHost.runTaskEvent("onDone", task: snapshot)
                } catch {
                    self.log("onDone failed: \(error.localizedDescription)")
                }
            }
            guard self.runs[taskID]?.token == token else { return }
            self.runs[taskID] = nil
            self.host?.engine(taskID, state: .completed)
        }
        runs[taskID] = run
    }

    /// onError; continue() starts the task again, otherwise it fails with the message.
    private func failed(_ taskID: UUID, _ message: String, runErrorEvent: Bool = true) {
        guard let task = store.task(taskID), let entry = task.entries.first(where: { $0.state != .completed }) else { return }
        let used = retries[taskID, default: 0]
        guard runErrorEvent, used < Self.maxRetries, let extensionHost = makeHost(),
              extensionHost.handles(event: "onError", request: entry.request) else {
            host?.engine(taskID, state: .failed(message))
            return
        }
        var run = Run()
        let token = run.token
        run.work = Task { [weak self] in
            guard let self else { return }
            let snapshot = Self.snapshot(task, entry, request: entry.request, status: "error")
            var decision: GopeedTaskEventResult?
            do {
                decision = try await extensionHost.runTaskEvent("onError", task: snapshot, error: message)
            } catch {
                self.log("onError failed: \(error.localizedDescription)")
            }
            guard self.runs[taskID]?.token == token else { return }
            self.runs[taskID] = nil
            if let decision, decision.request != entry.request {
                self.store.updateEntry(task: taskID, entry: entry.id) { $0.request = decision.request }
            }
            guard decision?.continued == true, let coordinator = self.coordinator, let task = self.store.task(taskID),
                  let entry = task.entries.first(where: { $0.id == entry.id }) else {
                self.host?.engine(taskID, state: .failed(message))
                return
            }
            self.retries[taskID] = used + 1
            if entry.request.isBlob {
                self.begin(task, folder: coordinator.folder(for: task))
            } else {
                self.transfer(taskID, entry: entry)
            }
        }
        runs[taskID] = run
    }

    /// Delegates the entry's request as it is (onError's continue()).
    private func transfer(_ taskID: UUID, entry: TaskEntry) {
        guard let host else { return }
        host.engine(taskID, state: .running)
        do {
            let id = try host.engine(taskID, transfer: TransferOrder(request: .request(entry.request),
                                                                     file: Self.fileName(entry, request: entry.request)))
            runs[taskID] = Run(transfer: id)
            host.engine(taskID, save: .object(["transfer": .string(id.uuidString)]))
        } catch {
            host.engine(taskID, state: .failed(error.localizedDescription))
        }
    }

    // MARK: Helpers

    private func halt(_ taskID: UUID) {
        guard let run = runs.removeValue(forKey: taskID) else { return }
        run.work?.cancel()
        if let transfer = run.transfer { host?.engine(taskID, cancelTransfer: transfer) }
    }

    private func setEntries(_ taskID: UUID, _ state: TaskState) {
        store.update(taskID) { task in
            for i in task.entries.indices where [.queued, .downloading, .needsForeground].contains(task.entries[i].state) {
                task.entries[i].state = state
            }
        }
    }

    /// The file's path in the task folder: the name the extension gave, else the URL's last part.
    static func fileName(_ entry: TaskEntry, request: TaskRequest) -> String {
        var name = entry.name
        if name.isEmpty, !request.isBlob {
            name = FileNames.sanitize(request.url.lastPathComponent, fallback: "download")
        }
        if name.isEmpty || name == "/" { name = "download" }
        return entry.path.isEmpty ? name : entry.path + "/" + name
    }

    static func snapshot(_ task: DownloadTask, _ entry: TaskEntry, request: TaskRequest, status: String) -> GopeedTaskSnapshot {
        GopeedTaskSnapshot(id: entry.id.uuidString.lowercased(), name: entry.name.isEmpty ? task.title : entry.name,
                           status: status, request: request, size: entry.expectedBytes,
                           downloaded: entry.receivedBytes, createdAt: task.createdAt)
    }

    nonisolated static func fileExtension(for contentType: String?) -> String {
        switch contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "video/mp4": return ".mp4"
        case "audio/mp4", "audio/m4a", "audio/x-m4a": return ".m4a"
        case "video/quicktime": return ".mov"
        case "audio/mpeg": return ".mp3"
        case "application/zip": return ".zip"
        case "text/plain": return ".txt"
        case "application/json": return ".json"
        default: return ""
        }
    }
}

/// Download rate over the last few seconds, from cumulative byte counts.
struct RateMeter {
    private var samples: [(time: Date, bytes: Int64)] = []

    mutating func add(_ bytes: Int64, now: Date = Date()) -> Int64? {
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.time) > 3 }
        guard let first = samples.first, now.timeIntervalSince(first.time) > 0.3 else { return nil }
        return max(0, Int64(Double(bytes - first.bytes) / now.timeIntervalSince(first.time)))
    }
}
