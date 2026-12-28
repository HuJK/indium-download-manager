import Foundation

/// How the app ended the last time, and a record of how it ends this time.
@MainActor
public final class RunWatch {
    /// Native code ended it.
    public let crash: CrashReport?
    /// It was on the screen and is not any more, and nobody said why: the system took it away (its memory, a main thread that hung), or
    /// the user. When memory was short before that: since when.
    public let vanished: Vanished?
    /// It keeps ending right after it began: nothing is to go on by itself this time.
    public let isRepeated: Bool

    public struct Vanished: Equatable, Sendable {
        public var running: [RunLabel]
        public var shortOfMemory: Date?
    }

    /// Ended sooner than this after it began.
    static let soon: TimeInterval = 20

    private struct Run: Codable {
        var about: String
        /// When the device was started.
        var boot: Int
        var isOnScreen = false
        var shortOfMemory: Date?
        var running: [RunLabel] = []
        /// How often in a row it ended soon.
        var soonEnded = 0
    }

    private let state: URL, record: URL
    private var run: Run

    /// - Parameters:
    ///   - about: the app's version and build.
    ///   - engines: those the app has.
    ///   - boot: when the device was started (seconds).
    public init(folder: URL, about: String, engines: [EngineDeclaration] = EngineDeclaration.builtins, boot: Int = RunWatch.boot) {
        state = folder.appendingPathComponent("run.json")
        record = folder.appendingPathComponent("crash.txt")
        let last = (try? Data(contentsOf: state)).flatMap { try? JSONDecoder().decode(Run.self, from: $0) }
        var crash = (try? String(contentsOf: record, encoding: .utf8)).flatMap(CrashReport.init)
        crash?.engines = engines
        self.crash = crash
        run = Run(about: about, boot: boot)
        if let crash, crash.after < Self.soon { run.soonEnded = (last?.soonEnded ?? 0) + 1 }
        isRepeated = run.soonEnded > 1
        // Updated or restarted: that ends it, too.
        if crash == nil, let last, last.isOnScreen, last.about == about, abs(last.boot - boot) < 60 {
            vanished = Vanished(running: last.running, shortOfMemory: last.shortOfMemory)
        } else {
            vanished = nil
        }
    }

    /// From now on it is written down. Before any engine begins.
    public func begin() throws {
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        save()
        try CrashRecorder.begin(file: record, about: run.about)
        #if canImport(ObjectiveC)
        NSSetUncaughtExceptionHandler { CrashRecorder.note("\($0.name.rawValue): \($0.reason ?? "")") }
        #endif
    }

    public func onScreen(_ isOnScreen: Bool) {
        guard run.isOnScreen != isOnScreen else { return }
        run.isOnScreen = isOnScreen
        save()
    }

    /// The system asks for memory; what was going on may be why it ends.
    public func memoryIsShort() {
        run.shortOfMemory = Date()
        run.running = CrashRecorder.running
        save()
    }

    private func save() { try? JSONEncoder().encode(run).write(whole: state) }

    public nonisolated static var boot: Int { Int(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime) }
}

extension TaskStore {
    /// Tasks that would go on by themselves do not. Before any engine is there: at launch, after one ended the app. Which they are.
    @discardableResult
    public func hold(_ isMeant: (DownloadTask) -> Bool) -> Set<UUID> {
        let going: Set<TaskState> = [.queued, .downloading, .needsForeground, .seeding]
        let held = allTasks.filter { task in isMeant(task) && (task.queuedAt != nil || task.entries.contains { going.contains($0.state) }) }
        for task in held {
            update(task.id) { task in
                task.queuedAt = nil
                for i in task.entries.indices where going.contains(task.entries[i].state) {
                    task.entries[i].state = task.entries[i].state == .seeding ? .completed : .paused
                }
            }
        }
        return Set(held.map(\.id))
    }
}
