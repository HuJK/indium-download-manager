import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a page of the web area began: a response the local proxy holds, or a request that is made before anybody knows
/// whether it is a download. Its bytes go into the entry's partial file, as those of a download do: what broke off, or was
/// paused, goes on as one.
extension HTTPDownloadEngine: WebFileEngine {
    // MARK: A response the proxy holds

    public func adopt(taskID: UUID, entryID: UUID, resumable: Bool, validator: String?) throws -> AdoptedTransfer {
        let parts = parts(entryID)
        parts.reset()
        try FileManager.default.createDirectory(at: parts.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let transfer = try AdoptedTransfer(taskID: taskID, entryID: entryID, file: parts.file)
        take(transfer, taskID, entryID, isOnce: !resumable, validator)
        return transfer
    }

    private func take(_ transfer: AdoptedTransfer, _ taskID: UUID, _ entryID: UUID, isOnce: Bool, _ validator: String?) {
        if let request = store.task(taskID)?.entries.first(where: { $0.id == entryID })?.request {
            parts(entryID).keep(FileParts.Record(url: request.url, method: request.method, validator: validator ?? "", once: isOnce ? true : nil))
        }
        adopted[entryID] = transfer
        transfer.arrived = { [weak self] transfer, received in Task { @MainActor in self?.adoptedArrived(transfer, received) } }
        transfer.ended = { [weak self] transfer, received, error in Task { @MainActor in self?.adoptedEnded(transfer, received, error) } }
        store.updateEntry(task: taskID, entry: entryID) { ($0.state, $0.error) = (.downloading, nil) }
    }

    /// Ends it. What waits for the end may have the file then.
    func leave(_ transfer: AdoptedTransfer, of entryID: UUID) -> Task<Void, Never> {
        let (stream, end) = AsyncStream<Void>.makeStream()
        leaving[ObjectIdentifier(transfer)] = (entryID, end)
        if let task = store.taskID(holding: entryID) { arrived(task, entryID, transfer.received) }
        transfer.cancel()
        return Task { for await _ in stream {} }
    }

    private func entry(of transfer: AdoptedTransfer) -> (task: UUID, entry: UUID)? {
        guard let id = adopted.first(where: { $0.value === transfer })?.key, let task = store.taskID(holding: id) else { return nil }
        return (task, id)
    }

    private func adoptedArrived(_ transfer: AdoptedTransfer, _ received: Int64) {
        if let ids = entry(of: transfer) { arrived(ids.task, ids.entry, received) }
    }

    private func arrived(_ taskID: UUID, _ entryID: UUID, _ received: Int64) {
        parts(entryID).grew(to: received)
        store.updateEntry(task: taskID, entry: entryID) { $0.receivedBytes = received }
    }

    private func adoptedEnded(_ transfer: AdoptedTransfer, _ received: Int64, _ error: (any Error)?) {
        if let left = leaving.removeValue(forKey: ObjectIdentifier(transfer)) {
            // Paused, or gone altogether.
            if let task = store.taskID(holding: left.entry) { arrived(task, left.entry, received) }
            return left.end.finish()
        }
        guard let ids = entry(of: transfer) else { return }
        adopted[ids.entry] = nil
        guard let task = store.task(ids.task), task.engine.id == ref.id, let entry = task.entries.first(where: { $0.id == ids.entry }) else { return dropPartial(ids.entry) }
        arrived(ids.task, ids.entry, received)
        if let failure = transfer.writeFailure {
            return store.updateEntry(task: ids.task, entry: ids.entry) { ($0.state, $0.error) = (.failed, failure.localizedDescription) }
        }
        // The rest from the server, or the user has to go back to the page (`begin`).
        guard error == nil else { return begin(task, entry) }
        parts(ids.entry).keep(nil)
        forget(ids.entry)
        store.placeFinishedFile(taskID: ids.task, entryID: ids.entry, staged: transfer.file, suggestedName: nil, layout: layout)
    }

    // MARK: A request before there is a task

    struct Provisional {
        let download: ProvisionalDownload
        let transfer: AdoptedTransfer
        var work: Task<Void, Never>?
        /// Of the response, for the rest of it.
        var validator: String?
    }

    public func provisional(_ request: URLRequest) -> ProvisionalDownload {
        let download = ProvisionalDownload(id: UUID(), request: request) { [weak self] in self?.drop($0) }
        let id = download.id, file = layout.stagingDir.appendingPathComponent("provisional-\(id.uuidString)")
        guard let url = request.url else {
            download.finish(URLError(.badURL))
            return download
        }
        let transfer: AdoptedTransfer
        do {
            try FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
            transfer = try AdoptedTransfer(taskID: id, entryID: id, file: file)
        } catch {
            download.finish(error)
            return download
        }
        provisionals[id] = Provisional(download: download, transfer: transfer)
        let http = HTTPRequest(url: url, method: request.httpMethod ?? "GET", headers: (request.allHTTPHeaderFields ?? [:]).sorted { $0.key < $1.key }.map { HTTPHeader($0.key, $0.value) },
                               body: request.httpBody, timeout: timeout)
        transfer.arrived = { [weak self] _, received in Task { @MainActor in self?.provisionals[id].map { $0.download.progress(nil, received: received, expected: 0) } } }
        transfer.ended = { [weak self] _, received, error in Task { @MainActor in self?.provisionalEnded(id, received, error) } }
        let work = Task.detached { [transport, weak self] in
            do {
                let (response, _) = try await transport.send(http, followingRedirects: HTTPDownloadEngine.maxRedirects) { _ in }
                try await withTaskCancellationHandler {
                    await self?.provisionalAnswered(id, response)
                    for try await data in response.body { transfer.receive(data) }
                } onCancel: { response.body.cancel() }
                try Task.checkCancellation()
                transfer.finish(nil)
            } catch { transfer.finish(error) }
        }
        transfer.begin(cancel: { work.cancel() })
        provisionals[id]?.work = work
        return download
    }

    private func provisionalAnswered(_ id: UUID, _ response: HTTPResponse) {
        guard provisionals[id] != nil else { return }
        let isCompressed = Job.isCompressed(response)
        // What was unpacked cannot be gone on with.
        provisionals[id]?.validator = isCompressed ? nil : Job.validator(of: response)
        let fields = Dictionary(response.headers.map { ($0.name, $0.value) }) { $0 + ", " + $1 }
        guard let head = HTTPURLResponse(url: response.url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: fields) else { return }
        provisionals[id]?.download.progress(head, received: 0, expected: isCompressed ? 0 : response.expectedLength ?? 0)
    }

    private func provisionalEnded(_ id: UUID, _ received: Int64, _ error: (any Error)?) {
        guard let held = provisionals.removeValue(forKey: id) else { return }
        held.download.progress(nil, received: received, expected: 0)
        if error == nil { held.download.staged(held.transfer.file) } else { try? FileManager.default.removeItem(at: held.transfer.file) }
        held.download.finish(error)
    }

    /// Nobody wants it.
    private func drop(_ download: ProvisionalDownload) {
        guard let held = provisionals.removeValue(forKey: download.id) else { return }
        held.work?.cancel()
        held.transfer.cancel()
        download.finish(URLError(.cancelled))
        Task {
            await held.work?.value
            try? FileManager.default.removeItem(at: held.transfer.file)
        }
    }

    public func attach(_ download: ProvisionalDownload, taskID: UUID, entryID: UUID) {
        download.attach(task: taskID, entry: entryID)
        let response = download.response, status = response?.statusCode ?? 0
        guard let held = provisionals.removeValue(forKey: download.id) else {
            // It has ended.
            let file = download.pullFile()
            if let file, (200..<400).contains(status) {
                store.placeFinishedFile(taskID: taskID, entryID: entryID, staged: file, suggestedName: response?.suggestedFilename, layout: layout)
                return
            }
            if let file { try? FileManager.default.removeItem(at: file) }
            if status >= 400 { return store.recordHTTPFailure(task: taskID, entry: entryID, status: status) }
            store.updateEntry(task: taskID, entry: entryID) { ($0.state, $0.error) = (.failed, download.failure?.localizedDescription ?? L("Download Failed")) }
            return
        }
        guard status < 400 else {
            held.work?.cancel()
            try? FileManager.default.removeItem(at: held.transfer.file)
            return store.recordHTTPFailure(task: taskID, entry: entryID, status: status)
        }
        let parts = parts(entryID)
        parts.reset()
        do {
            try FileManager.default.createDirectory(at: parts.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try held.transfer.move(to: parts.file)
        } catch {
            held.work?.cancel()
            store.updateEntry(task: taskID, entry: entryID) { ($0.state, $0.error) = (.failed, error.localizedDescription) }
            return
        }
        take(held.transfer, taskID, entryID, isOnce: (download.request.httpMethod ?? "GET").uppercased() != "GET", held.validator)
        parts.grew(to: download.received)
        let name = response?.suggestedFilename
        store.updateEntry(task: taskID, entry: entryID) { entry in
            entry.receivedBytes = download.received
            if let expected = download.expected { entry.expectedBytes = expected }
            if entry.name.isEmpty, let name { entry.name = name }
        }
    }
}
