import DMCore
import Foundation

/// The calls a program answers in its own time, by their numbers (`WasmProgram`, `LinuxProgram`; a script's come back from
/// its runtime).
@MainActor
package final class ProgramAnswers {
    package typealias Done = @MainActor (Result<JSHostValue, Error>) -> Void
    private struct Waiting {
        var done: Done
        var limit: Task<Void, Never>?
    }
    private var waiting: [UInt64: Waiting] = [:]
    private var next: UInt64 = 1
    /// Those somebody waits for. The others are news: a program may take its time with them, the user's too, and one in the
    /// Linux environment may not answer at all.
    private static let asked = ["engine.add", "daemon.request"]
    private static let most = 4096

    package init() {}

    /// - Returns: the number to call it with.
    package func expect(_ method: String, patience: TimeInterval?, _ done: @escaping Done) -> UInt64 {
        let id = next
        next += 1
        var limit: Task<Void, Never>?
        if let patience, Self.asked.contains(method) {
            limit = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(patience, 0) * 1_000_000_000))
                if !Task.isCancelled { self?.settle(id, .failure(UserFacingError(L("The plug-in didn't answer \(method) in time")))) }
            }
        }
        waiting[id] = Waiting(done: done, limit: limit)
        if waiting.count > Self.most, let oldest = waiting.filter({ $0.value.limit == nil }).keys.min() { settle(oldest, .success(.null)) }
        return id
    }

    /// The first one counts.
    package func settle(_ id: UInt64, _ result: Result<JSHostValue, Error>) {
        guard let call = waiting.removeValue(forKey: id) else { return }
        call.limit?.cancel()
        call.done(result)
    }

    package func fail(_ error: Error) {
        for id in waiting.keys.sorted() { settle(id, .failure(error)) }
    }
}
