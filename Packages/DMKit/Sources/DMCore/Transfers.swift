import Foundation

// Delegated transfers (plan section 5): an engine asks the app to fetch one request into one file of
// its task folder. On Apple platforms the app does it with a background URLSession, which is why a
// plugin's engine can download in the background too: the runtime can be stopped while it only
// waits, and started again when a transfer reports.

/// One delegated transfer, as the app keeps it.
public struct TransferJob: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var taskID: UUID
    public var request: TaskRequest
    /// Path inside the task folder, "/"-separated.
    public var file: String
    /// Where the file goes (task folder + `file`).
    public var destination: URL
    /// Headers added only while this process sends the request (the login cookie of a `cookies: "jar"`
    /// request); never written to the ledger.
    public var runtimeHeaders: [String: String] = [:]
    /// As the order says (`TransferOrder`); not written to the ledger either.
    public var isUrgent = false

    public init(id: UUID = UUID(), taskID: UUID, request: TaskRequest, file: String, destination: URL) {
        self.id = id
        self.taskID = taskID
        self.request = request
        self.file = file
        self.destination = destination
    }

    /// The request as sent: `request` plus `runtimeHeaders`.
    public var sentRequest: TaskRequest {
        var r = request
        for (name, value) in runtimeHeaders { r.headers[name] = value }
        return r
    }

    private enum CodingKeys: String, CodingKey { case id, taskID, request, file, destination }
}

/// How far a transfer got; handed to the engine in `start` (plan section 5).
public struct TransferStatus: Codable, Hashable, Sendable, Identifiable {
    public enum Phase: String, Codable, Sendable {
        case running, finished, failed, cancelled
    }

    public var id: UUID
    public var file: String
    public var phase: Phase
    public var receivedBytes: Int64
    public var expectedBytes: Int64?
    public var error: String?

    public init(id: UUID, file: String, phase: Phase = .running, receivedBytes: Int64 = 0,
                expectedBytes: Int64? = nil, error: String? = nil) {
        self.id = id
        self.file = file
        self.phase = phase
        self.receivedBytes = receivedBytes
        self.expectedBytes = expectedBytes
        self.error = error
    }
}

/// What a transfer reports.
public enum TransferEvent: Hashable, Sendable {
    case progress(id: UUID, received: Int64, expected: Int64?)
    case finished(id: UUID, file: String)
    case failed(id: UUID, file: String, message: String)
}

/// Fetches delegated transfers. One per platform: a background URLSession on iPhones and iPads
/// (DMApple), `HTTPTransferService` (any `HTTPTransport`, foreground) elsewhere and in tests.
@MainActor
public protocol TransferService: AnyObject {
    /// Called for every event, with the task the transfer belongs to.
    var onEvent: ((UUID, TransferEvent) -> Void)? { get set }
    /// Where a finished transfer goes now. The app's container can move between launches, so the
    /// path saved with the job may be stale; the coordinator answers from the task and `file`.
    var resolveDestination: ((TransferJob) -> URL?)? { get set }
    /// The rules of the task a transfer is for.
    var resolvePolicy: ((TransferJob) -> NetworkPolicy?)? { get set }
    func start(_ job: TransferJob)
    func cancel(_ id: UUID)
    /// Cancels every transfer of a task (it was removed).
    func cancelAll(taskID: UUID)
    /// The task starts: its transfers that were under way when the app ended go on. Until then nothing of it does.
    func resume(taskID: UUID)
    /// The task's transfers, including finished and failed ones, until the task is removed.
    func statuses(taskID: UUID) -> [TransferStatus]
    /// Forgets the task's finished, failed and cancelled transfers.
    func forget(taskID: UUID)
    /// Whether transfers of the task stop when the app is suspended.
    func needsForeground(taskID: UUID) -> Bool
    func enterBackground()
    func enterForeground()
    /// The computer slept: what was connected before is not any more.
    func reconnect()
}

extension TransferService {
    public func needsForeground(taskID: UUID) -> Bool { false }
    public func enterBackground() {}
    public func enterForeground() {}
    public func reconnect() {}
}

/// The transfer records, kept in one JSON file so an engine learns how its transfers went even when
/// the app was ended in between. Shared by the transfer services.
@MainActor
public final class TransferLedger {
    public struct Record: Codable, Hashable, Sendable {
        public var job: TransferJob
        public var status: TransferStatus
    }

    private let fileURL: URL?
    public private(set) var records: [UUID: Record] = [:]

    /// Without a file the records live in memory only (tests).
    public init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([Record].self, from: data) {
            records = Dictionary(list.map { ($0.job.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    public func add(_ job: TransferJob) {
        records[job.id] = Record(job: job, status: TransferStatus(id: job.id, file: job.file))
        save()
    }

    public func update(_ id: UUID, save persist: Bool = true, _ change: (inout TransferStatus) -> Void) {
        guard var record = records[id] else { return }
        change(&record.status)
        records[id] = record
        if persist { save() }
    }

    public func remove(_ id: UUID) {
        records[id] = nil
        save()
    }

    public func jobs(taskID: UUID) -> [TransferJob] {
        records.values.filter { $0.job.taskID == taskID }.map(\.job).sorted { $0.file < $1.file }
    }

    public func statuses(taskID: UUID) -> [TransferStatus] {
        records.values.filter { $0.job.taskID == taskID }.map(\.status).sorted { $0.file < $1.file }
    }

    public func forget(taskID: UUID) {
        records = records.filter { $0.value.job.taskID != taskID || $0.value.status.phase == .running }
        save()
    }

    public func save() {
        guard let fileURL else { return }
        Records.shared.keep(Array(records.values), in: fileURL)
    }
}

/// Delegated transfers over any `HTTPTransport`, resumable with the same partial-file and `If-Range`
/// logic as `HTTPDownloadEngine`. Foreground only: it runs in the app's process.
@MainActor
public final class HTTPTransferService: TransferService {
    public var onEvent: ((UUID, TransferEvent) -> Void)?
    public var resolveDestination: ((TransferJob) -> URL?)?
    public var resolvePolicy: ((TransferJob) -> NetworkPolicy?)?
    public let ledger: TransferLedger
    private let transport: any HTTPTransport
    /// Where a transfer's file is until it is whole.
    private let staging: (TransferJob) -> URL
    private let timeout: TimeInterval
    private var running: [UUID: (token: UUID, parts: FileParts, work: Task<Void, Never>)] = [:]
    /// Told to stop, and maybe still writing: the next one for the same file waits.
    private var stopping: [UUID: Task<Void, Never>] = [:]

    public convenience init(ledger: TransferLedger, transport: any HTTPTransport, stagingDir: URL, timeout: TimeInterval = 60) {
        self.init(ledger: ledger, transport: transport, timeout: timeout) { _ in stagingDir }
    }

    public init(ledger: TransferLedger, transport: any HTTPTransport, timeout: TimeInterval = 60, staging: @escaping (TransferJob) -> URL) {
        self.ledger = ledger
        self.transport = transport
        self.staging = staging
        self.timeout = timeout
    }

    public func resume(taskID: UUID) {
        for record in ledger.records.values where record.job.taskID == taskID && record.status.phase == .running && running[record.job.id] == nil {
            launch(record.job)
        }
    }

    /// Those that were stopped with the app, or by the network.
    private func goOn(_ ids: Set<UUID>) {
        for id in ids where running[id] == nil {
            if let record = ledger.records[id], record.status.phase == .running { launch(record.job) }
        }
    }
    private var left: Set<UUID> = []

    public func start(_ job: TransferJob) {
        ledger.add(job)
        launch(job)
    }

    private func file(_ job: TransferJob, _ ending: String) -> URL { staging(job).appendingPathComponent("transfer-\(job.id.uuidString).\(ending)") }

    private func launch(_ job: TransferJob) {
        let partial = file(job, "part"), resume = file(job, "resume")
        let parts = FileParts(partial, record: resume)
        let work = Job(request: job.sentRequest, parts: parts, transport: transport, timeout: timeout, policy: resolvePolicy?(job))
        let id = job.id, token = UUID(), previous = stopping.removeValue(forKey: id)
        parts.begins()
        running[id] = (token, parts, Task { [weak self] in
            await previous?.value
            let outcome = await work.run { [weak self] received, expected in
                Task { @MainActor [weak self] in self?.progress(id, token, received, expected) }
            }
            self?.finish(job, token, outcome, partial: partial, resume: resume)
        })
    }

    private func stop(_ id: UUID) {
        guard let work = running.removeValue(forKey: id)?.work else { return }
        work.cancel()
        stopping[id] = work
        Task { [weak self] in
            await work.value
            if self?.stopping[id] == work { self?.stopping[id] = nil }
        }
    }

    private func progress(_ id: UUID, _ token: UUID, _ received: Int64, _ expected: Int64?) {
        guard running[id]?.token == token, let record = ledger.records[id] else { return }
        ledger.update(id, save: false) {
            $0.receivedBytes = received
            if let expected { $0.expectedBytes = expected }
        }
        onEvent?(record.job.taskID, .progress(id: id, received: received, expected: expected))
    }

    private func finish(_ job: TransferJob, _ token: UUID, _ outcome: Job.Outcome, partial: URL, resume: URL) {
        guard running[job.id]?.token == token else { return } // stopped meanwhile
        running[job.id] = nil
        switch outcome {
        case .finished(let staged, _):
            do {
                try TransferFiles.place(staged, for: job, at: resolveDestination?(job) ?? job.destination, ledger: ledger)
                try? FileManager.default.removeItem(at: resume)
                onEvent?(job.taskID, .finished(id: job.id, file: job.file))
            } catch {
                fail(job, error.told)
            }
        case .failed(let message):
            fail(job, message)
        case .httpStatus(let status):
            fail(job, "HTTP \(status)") // the engine that asked for the transfer decides what it means
        case .cancelled:
            ledger.update(job.id) { $0.phase = .cancelled }
        }
    }

    private func fail(_ job: TransferJob, _ message: String) {
        ledger.update(job.id) {
            $0.phase = .failed
            $0.error = message
        }
        onEvent?(job.taskID, .failed(id: job.id, file: job.file, message: message))
    }

    public func cancel(_ id: UUID) {
        stop(id)
        ledger.update(id) { if $0.phase == .running { $0.phase = .cancelled } }
        guard let job = ledger.records[id]?.job else { return }
        let files = ["part", "resume"].map { file(job, $0) }, closing = stopping[id]
        Task {
            await closing?.value
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    public func cancelAll(taskID: UUID) {
        for job in ledger.jobs(taskID: taskID) { cancel(job.id) }
        for job in ledger.jobs(taskID: taskID) { ledger.remove(job.id) }
    }

    public func statuses(taskID: UUID) -> [TransferStatus] { ledger.statuses(taskID: taskID) }

    public func forget(taskID: UUID) { ledger.forget(taskID: taskID) }

    public func needsForeground(taskID: UUID) -> Bool { ledger.records.values.contains { $0.job.taskID == taskID && $0.status.phase == .running } }

    /// What is here stays, and goes on from there.
    public func enterBackground() {
        left.formUnion(running.keys)
        Array(running.keys).forEach(stop)
    }

    public func enterForeground() {
        goOn(left)
        left = []
    }

    public func reconnect() {
        let quiet = Set(running.filter { $0.value.parts.isQuiet }.keys)
        quiet.forEach(stop)
        goOn(quiet)
    }
}

/// Two services as one: `outside` has the transfers of tasks that save outside the app's own space, `own` the others.
@MainActor
public final class TransfersByPlace: TransferService {
    public var onEvent: ((UUID, TransferEvent) -> Void)? { didSet { both.forEach { $0.onEvent = onEvent } } }
    public var resolveDestination: ((TransferJob) -> URL?)? { didSet { both.forEach { $0.resolveDestination = resolveDestination } } }
    public var resolvePolicy: ((TransferJob) -> NetworkPolicy?)? { didSet { both.forEach { $0.resolvePolicy = resolvePolicy } } }
    private let own: any TransferService, outside: any TransferService
    private let isOutside: (UUID) -> Bool
    private var both: [any TransferService] { [own, outside] }

    /// - Parameter isOutside: of a task.
    public init(own: any TransferService, outside: any TransferService, isOutside: @escaping (UUID) -> Bool) {
        (self.own, self.outside, self.isOutside) = (own, outside, isOutside)
    }

    public func start(_ job: TransferJob) { (isOutside(job.taskID) ? outside : own).start(job) }
    public func cancel(_ id: UUID) { both.forEach { $0.cancel(id) } }
    public func cancelAll(taskID: UUID) { both.forEach { $0.cancelAll(taskID: taskID) } }
    public func resume(taskID: UUID) { both.forEach { $0.resume(taskID: taskID) } }
    public func statuses(taskID: UUID) -> [TransferStatus] { both.flatMap { $0.statuses(taskID: taskID) } }
    public func forget(taskID: UUID) { both.forEach { $0.forget(taskID: taskID) } }
    public func needsForeground(taskID: UUID) -> Bool { both.contains { $0.needsForeground(taskID: taskID) } }
    public func enterBackground() { both.forEach { $0.enterBackground() } }
    public func reconnect() { both.forEach { $0.reconnect() } }
    public func enterForeground() { both.forEach { $0.enterForeground() } }
}

/// Shared by the transfer services.
public enum TransferFiles {
    /// Moves a finished transfer's file to its destination and records it as finished.
    @MainActor
    public static func place(_ staged: URL, for job: TransferJob, at destination: URL, ledger: TransferLedger) throws {
        let fm = FileManager.default
        // Check before touching the destination, so a missing file never costs the one already there.
        guard fm.fileExists(atPath: staged.path) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: staged.path]) }
        // `job.file` is the engine's: no link in its folder may lead somewhere else.
        var folder = destination
        for _ in try EngineFolder.parts(job.file) { folder.deleteLastPathComponent() }
        _ = try EngineFolder.url(job.file, in: folder, making: true)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try staged.move(to: destination)
        let size = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? nil
        ledger.update(job.id) {
            $0.phase = .finished
            $0.error = nil
            if let size { $0.receivedBytes = size; $0.expectedBytes = size }
        }
    }
}
