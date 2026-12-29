import DMCore
import Foundation

/// What is kept of a taken-over file between launches (next to the resume data).
struct AdoptedPartial: Codable {
    /// A GET the server can continue with `Range`.
    var resumable: Bool
    /// `If-Range`: the response's ETag or Last-Modified.
    var validator: String?
}

extension URLSessionEngine {
    /// Takes a response the proxy holds into an entry of a task already in the store (the engine of
    /// the task is `builtin/http`). The entry downloads from here on like any other.
    @MainActor
    public func adopt(taskID: UUID, entryID: UUID, resumable: Bool, validator: String?) throws -> AdoptedTransfer {
        try FileManager.default.createDirectory(at: layout.stagingDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: layout.resumeDataDir, withIntermediateDirectories: true)
        let transfer = try AdoptedTransfer(taskID: taskID, entryID: entryID, file: partialFile(of: entryID))
        transfer.arrived = { [weak self] in self?.adoptedProgress($0, $1) }
        transfer.ended = { [weak self] in self?.adoptedEnded($0, received: $1, error: $2) }
        try JSONEncoder().encode(AdoptedPartial(resumable: resumable, validator: validator)).write(to: partialInfoFile(of: entryID))
        adopted[entryID] = transfer
        store.updateEntry(task: taskID, entry: entryID) {
            $0.state = .downloading
            $0.error = nil
        }
        return transfer
    }

    /// Whether an entry's bytes come from the proxy right now.
    @MainActor
    public func isAdopted(_ entryID: UUID) -> Bool { adopted[entryID] != nil }

    // MARK: Files

    func partialFile(of entryID: UUID) -> URL {
        layout.stagingDir.appendingPathComponent("\(entryID.uuidString).partial")
    }

    func partialInfoFile(of entryID: UUID) -> URL {
        layout.resumeDataDir.appendingPathComponent("\(entryID.uuidString).adopted.json")
    }

    func partialInfo(of entryID: UUID) -> AdoptedPartial? {
        (try? Data(contentsOf: partialInfoFile(of: entryID))).flatMap { try? JSONDecoder().decode(AdoptedPartial.self, from: $0) }
    }

    func removePartial(of entryID: UUID) {
        try? FileManager.default.removeItem(at: partialFile(of: entryID))
        try? FileManager.default.removeItem(at: partialInfoFile(of: entryID))
    }

    static func offset(_ task: URLSessionTask) -> Int64 {
        guard let parts = task.taskDescription?.split(separator: "|"), parts.count == 3 else { return 0 }
        return Int64(parts[2]) ?? 0
    }

    // MARK: Reports from the proxy

    func adoptedProgress(_ transfer: AdoptedTransfer, _ received: Int64) {
        onMain { [weak self] in
            guard let self, self.adopted[transfer.entryID] === transfer else { return }
            let ids = self.current((transfer.taskID, transfer.entryID))
            self.store.updateEntry(task: ids.task, entry: ids.entry) { $0.receivedBytes = received }
        }
    }

    func adoptedEnded(_ transfer: AdoptedTransfer, received: Int64, error: (any Error)?) {
        onMain { [weak self] in
            guard let self else { return }
            let entryID = transfer.entryID
            guard self.adopted[entryID] === transfer else { return }
            self.adopted[entryID] = nil
            let paused = self.pausingAdopted.remove(entryID) != nil
            let ids = self.current((transfer.taskID, entryID))
            defer { if paused { self.ended(ids.task, entryID) } }
            guard self.owns(ids.task), let task = self.store.task(ids.task),
                  let entry = task.entries.first(where: { $0.id == entryID }) else {
                self.removePartial(of: entryID) // dropped meanwhile
                return
            }
            self.store.updateEntry(task: ids.task, entry: entryID) { $0.receivedBytes = received }
            if error == nil {
                try? FileManager.default.removeItem(at: self.partialInfoFile(of: entryID))
                self.store.placeFinishedFile(taskID: ids.task, entryID: entryID, staged: self.partialFile(of: entryID),
                                             suggestedName: nil, layout: self.layout)
                self.settled(ids.task)
            } else if paused {
                // Its state says so already.
            } else if let failure = transfer.writeFailure {
                self.store.updateEntry(task: ids.task, entry: entryID) { ($0.state, $0.error) = (.failed, failure.localizedDescription) }
                self.settled(ids.task)
            } else {
                // Broke off: the rest from the server when it can resume, else back to the page.
                self.startEntry(task: task, entry: entry)
            }
        }
    }

    // MARK: The rest of a partial

    @MainActor
    func continuePartial(task: DownloadTask, entry: TaskEntry, _ partial: AdoptedPartial) {
        let offset = (try? FileManager.default.attributesOfItem(atPath: partialFile(of: entry.id).path)[.size] as? Int64) ?? 0
        guard partial.resumable, offset > 0 || entry.request.method == "GET" else {
            removePartial(of: entry.id)
            store.updateEntry(task: task.id, entry: entry.id) {
                $0.state = .failed
                $0.error = L("The download was interrupted and this file can't be resumed. Go back to the page and download again")
            }
            return
        }
        var request = entry.request
        if offset > 0 {
            request.headers["Range"] = "bytes=\(offset)-"
            if let validator = partial.validator { request.headers["If-Range"] = validator }
        }
        if let cookie = takeCookieHeader(for: entry.id) { request.headers["Cookie"] = cookie }
        let download = session.downloadTask(with: Self.urlRequest(request))
        download.taskDescription = "\(task.id.uuidString)|\(entry.id.uuidString)|\(offset)"
        store.updateEntry(task: task.id, entry: entry.id) {
            $0.state = .downloading
            $0.error = nil
            $0.receivedBytes = offset
        }
        download.resume()
    }

    /// The finished rest of a partial (called on the session's queue, before `rest` goes away):
    /// the file to place.
    func finishPartial(_ entryID: UUID, rest: URL, continued: Bool) throws -> URL {
        let partial = partialFile(of: entryID)
        try? FileManager.default.removeItem(at: partialInfoFile(of: entryID))
        guard continued, FileManager.default.fileExists(atPath: partial.path) else {
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.moveItem(at: rest, to: partial)
            return partial
        }
        let out = try FileHandle(forWritingTo: partial)
        defer { try? out.close() }
        try out.seekToEnd()
        let input = try FileHandle(forReadingFrom: rest)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
        return partial
    }
}
