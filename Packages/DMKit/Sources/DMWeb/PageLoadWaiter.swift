import DMRuntime
import Foundation

/// One wait for a page to load; a later one takes its place.
@MainActor
public final class PageLoadWaiter {
    private var current: (id: UUID, until: PluginWebPageWaitUntil, continuation: CheckedContinuation<Void, Error>)?

    public init() {}

    /// What is waited for; nil: nobody waits.
    public var until: PluginWebPageWaitUntil? { current?.until }

    /// - Parameter load: starts the navigation.
    public func wait(for url: URL, timeout: TimeInterval, until: PluginWebPageWaitUntil, _ load: () -> Void) async throws {
        finish(.failure(JSHostError("AbortError", "navigation was replaced by another one")))
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                current = (id, until, continuation)
                load()
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0.1) * 1_000_000_000))
                    self?.finish(.failure(JSHostError("TimeoutError", "loading \(url.absoluteString) timed out")), id)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError()), id) }
        }
    }

    public func finish(_ result: Result<Void, Error>) { finish(result, nil) }

    private func finish(_ result: Result<Void, Error>, _ id: UUID?) {
        guard let waiting = current, id == nil || waiting.id == id else { return }
        current = nil
        waiting.continuation.resume(with: result)
    }
}
