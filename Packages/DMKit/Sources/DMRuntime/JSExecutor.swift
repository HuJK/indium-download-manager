import CQuickJS
import DMCore
import Foundation

/// A dedicated thread with a FIFO task queue and a timer list: the event loop of one JS runtime.
/// A dedicated thread (rather than a dispatch queue) lets us pick a stack size for QuickJS.
/// Every method is thread-safe. Timers fire in (deadline, scheduling order) order.
final class JSExecutor: @unchecked Sendable {
    private struct Timer {
        let id: Int
        let deadline: UInt64
        let block: () -> Void
    }

    private let condition = NSCondition()
    private var tasks: [() -> Void] = []
    private var taskHead = 0
    private var timers: [Timer] = []
    private var nextTimerID = 1
    private var stopping = false
    private var thread: Thread?

    init(name: String, stackSize: Int, label: RunLabel? = nil) {
        // The thread keeps the executor alive until stop() lets run() return.
        let thread = Thread { [self] in
            if let label { CrashRecorder.mark(label) }
            run()
        }
        thread.name = name
        thread.stackSize = stackSize
        thread.qualityOfService = .userInitiated
        self.thread = thread
        thread.start()
    }

    var isCurrent: Bool {
        condition.lock()
        defer { condition.unlock() }
        return Thread.current === thread
    }

    /// Queues a task. Returns false (and drops it) after stop().
    @discardableResult
    func async(_ block: @escaping () -> Void) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !stopping else { return false }
        tasks.append(block)
        condition.signal()
        return true
    }

    /// Runs `block` once qjs_now_ns() reaches `deadline`. Returns an id for cancel(timer:).
    @discardableResult
    func schedule(at deadline: UInt64, _ block: @escaping () -> Void) -> Int {
        condition.lock()
        defer { condition.unlock() }
        let id = nextTimerID
        nextTimerID += 1
        guard !stopping else { return id }
        // Insert after every timer with deadline <= ours, so equal deadlines keep scheduling order.
        var lo = 0, hi = timers.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if timers[mid].deadline <= deadline { lo = mid + 1 } else { hi = mid }
        }
        timers.insert(Timer(id: id, deadline: deadline, block: block), at: lo)
        condition.signal()
        return id
    }

    func schedule(after seconds: TimeInterval, _ block: @escaping () -> Void) -> Int {
        schedule(at: Self.deadline(after: seconds), block)
    }

    func cancel(timer id: Int) {
        condition.lock()
        defer { condition.unlock() }
        timers.removeAll { $0.id == id }
    }

    /// Already-queued tasks still run; pending timers are dropped and new work is refused.
    func stop() {
        condition.lock()
        defer { condition.unlock() }
        stopping = true
        timers.removeAll()
        condition.signal()
    }

    static func deadline(after seconds: TimeInterval) -> UInt64 {
        let ns = max(0, seconds) * 1e9
        return qjs_now_ns() &+ (ns >= Double(UInt64.max / 2) ? UInt64.max / 2 : UInt64(ns))
    }

    private func run() {
        while let work = next() {
            #if canImport(ObjectiveC)
            autoreleasepool { work() }
            #else
            work()
            #endif
        }
        condition.lock()
        thread = nil
        condition.unlock()
    }

    private func next() -> (() -> Void)? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if taskHead < tasks.count {
                let task = tasks[taskHead]
                taskHead += 1
                if taskHead == tasks.count {
                    tasks.removeAll(keepingCapacity: true)
                    taskHead = 0
                }
                return task
            }
            if stopping { return nil }
            if let first = timers.first {
                let now = qjs_now_ns()
                if first.deadline <= now {
                    timers.removeFirst()
                    return first.block
                }
                _ = condition.wait(until: Date(timeIntervalSinceNow: Double(first.deadline - now) / 1e9))
            } else {
                condition.wait()
            }
        }
    }
}
