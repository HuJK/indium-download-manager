import DMCore
import Foundation

/// ffmpeg and ffprobe for one program (`media.*`, `MediaCore`). They end with it.
final class MediaRuns: @unchecked Sendable {
    private final class Run {
        var work: Task<Void, Never>?
        /// The latest there is to tell, and whoever waits for it.
        var report: MediaProgressReport?
        var end: Result<Void, Error>?
        var waiter: CheckedContinuation<JSHostValue, Error>?
    }

    private let context: PluginScriptContext
    private var label: RunLabel { RunLabel("ffmpeg", plugin: context.plugin.id) }
    private let jar: (any CookieJar)?
    private let lock = NSLock()
    private var runs: [String: Run] = [:]
    private var isOver = false

    init(context: PluginScriptContext, jar: (any CookieJar)?) {
        self.context = context
        self.jar = jar
    }

    func stopAll() {
        let left = lock.withLock { () -> [Run] in
            isOver = true
            defer { runs = [:] }
            return Array(runs.values)
        }
        for run in left {
            run.work?.cancel()
            settle(run, .failure(CancellationError()))
        }
    }

    /// A new run: `ffmpeg` and `ffprobe` to their end, `start` to be watched.
    func call(_ method: String, _ params: JSHostValue, in folder: URL, policy: NetworkPolicy) async throws -> JSHostValue {
        guard let core = context.media else { throw JSHostError("NotSupportedError", "ffmpeg is not available on this platform") }
        let probe = method == "ffprobe", run = Run()
        var job = try job(probe ? .ffprobe : .ffmpeg, params, in: folder, policy: policy) { [weak self, weak run] report in
            guard let self, let run else { return }
            let waiter = self.lock.withLock { () -> CheckedContinuation<JSHostValue, Error>? in
                run.report = report
                guard let waiter = run.waiter else { return nil }
                (run.waiter, run.report) = (nil, nil)
                return waiter
            }
            waiter?.resume(returning: Self.value(report))
        }
        guard method == "start" else {
            if probe { job.arguments = ["-of", "json"] + job.arguments }
            do {
                let output = try await RunLabel.$current.withValue(label) { [job] in try await core.run(job) }
                return probe ? try JSHostValue.parse(output) : .null
            } catch { throw Self.error(error) }
        }
        let id = UUID().uuidString, ready = job
        let refused = lock.withLock { () -> Bool in
            if !isOver { runs[id] = run }
            return isOver
        }
        guard !refused else { throw CancellationError() }
        run.work = Task { [weak self, label] in
            let result: Result<Void, Error>
            do {
                _ = try await RunLabel.$current.withValue(label) { try await core.run(ready) }
                result = .success(())
            } catch { result = .failure(Self.error(error)) }
            self?.settle(run, result)
        }
        return .string(id)
    }

    /// `next` and `stop` of a run that is watched.
    func call(_ method: String, _ id: String) async throws -> JSHostValue {
        guard let run = lock.withLock({ runs[id] }) else { throw JSHostError("InvalidStateError", "there is no such ffmpeg any more") }
        if method == "stop" {
            lock.withLock { runs[id] = nil }
            run.work?.cancel()
            settle(run, .failure(CancellationError()))
            return .null
        }
        let value: JSHostValue = try await withCheckedThrowingContinuation { continuation in
            let now = lock.withLock { () -> Result<JSHostValue, Error>? in
                if let report = run.report {
                    run.report = nil
                    return .success(Self.value(report))
                }
                if let end = run.end { return end.map { .null } }
                run.waiter = continuation
                return nil
            }
            if let now { continuation.resume(with: now) }
        }
        if value.isNull { lock.withLock { runs[id] = nil } }
        return value
    }

    private func settle(_ run: Run, _ result: Result<Void, Error>) {
        let waiter = lock.withLock { () -> CheckedContinuation<JSHostValue, Error>? in
            if run.end == nil { run.end = result }
            defer { run.waiter = nil }
            return run.waiter
        }
        waiter?.resume(with: result.map { .null })
    }

    private static func error(_ error: Error) -> Error {
        error is CancellationError ? error : JSHostError("Error", error.localizedDescription)
    }

    private static func value(_ report: MediaProgressReport) -> JSHostValue {
        ["seconds": report.seconds.map { .number($0) } ?? .null, "bytes": report.bytes.map { .number(Double($0)) } ?? .null,
         "speed": report.speed.map { .number($0) } ?? .null, "frame": report.frame.map { .number(Double($0)) } ?? .null]
    }

    private func job(_ tool: MediaJob.Tool, _ params: JSHostValue, in folder: URL, policy: NetworkPolicy,
                     progress: @escaping @Sendable (MediaProgressReport) -> Void) throws -> MediaJob {
        guard let list = params["args"]?.arrayValue else { throw JSHostError.typeError("ffmpeg expects a list of arguments") }
        let words = try list.map { value -> String in
            guard let text = value.stringValue ?? value.doubleValue.map({ $0.rounded() == $0 && abs($0) < 1e15 ? String(Int64($0)) : String($0) }) else {
                throw JSHostError.typeError("an argument of ffmpeg must be a string")
            }
            return text
        }
        var login: (any CookieJar)?
        if params["credentials"]?.stringValue == TaskRequest.jar {
            guard let jar else { throw JSHostError.typeError("credentials: 'jar' needs permissions.cookies 'managed' or 'read'") }
            login = jar
        }
        let logger = context.logger
        return MediaJob(words, tool: tool, in: folder, policy: policy, transport: context.transport, cookieJar: login,
                        log: { line, isError in logger(isError ? .warn : .debug, line) }, progress: progress)
    }
}
