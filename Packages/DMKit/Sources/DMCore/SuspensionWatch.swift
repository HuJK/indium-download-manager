import Foundation

/// Whether the app was really suspended while it was in the background (docs/architecture-next.md, "reclaimed
/// sockets"): iOS may take a suspended app's sockets back, and only then are they replaced. A timer ticks every second
/// while the app is in the background; a suspended app runs no timer, so a pause of more than `gap` between ticks, or
/// between the last tick and the return to the foreground, is a suspension. Leaving the app for a moment, or running on
/// in the background with a permit, is not.
///
/// The time is on a clock that goes on while the device sleeps.
public final class SuspensionWatch: @unchecked Sendable {
    public typealias Instant = ContinuousClock.Instant

    private let gap: Duration
    private let interval: Duration
    private let now: @Sendable () -> Instant
    private let lock = NSLock()
    private var last: Instant?
    private var suspended = false
    private var timer: DispatchSourceTimer?

    /// `interval` 0 makes no timer: the caller ticks (tests).
    public init(gap: Duration = .seconds(3), interval: Duration = .seconds(1), now: @escaping @Sendable () -> Instant = { ContinuousClock.now }) {
        self.gap = gap
        self.interval = interval
        self.now = now
    }

    deinit { timer?.cancel() }

    /// Again while in the background, it only ticks.
    public func enteredBackground() {
        lock.withLock {
            guard last == nil else { return note() }
            last = now()
            suspended = false
            guard timer == nil, interval > .zero else { return }
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            let nanoseconds = Int(interval.components.seconds) * 1_000_000_000 + Int(interval.components.attoseconds / 1_000_000_000)
            timer.schedule(deadline: .now() + .nanoseconds(nanoseconds), repeating: .nanoseconds(nanoseconds), leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    public func tick() {
        lock.withLock { note() }
    }

    /// Whether the app was suspended since it entered the background.
    public func enteredForeground() -> Bool {
        lock.withLock {
            note()
            timer?.cancel()
            timer = nil
            last = nil
            defer { suspended = false }
            return suspended
        }
    }

    /// Whether the app was suspended and runs again, still in the background, since this was last asked: the caller
    /// replaces the sockets now rather than on the return to the foreground.
    public func resumedInBackground() -> Bool {
        lock.withLock {
            note()
            defer { suspended = false }
            return suspended
        }
    }

    /// Under `lock`.
    private func note() {
        guard let last else { return }
        let time = now()
        if time - last > gap { suspended = true }
        self.last = time
    }
}
