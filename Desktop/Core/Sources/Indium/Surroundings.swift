import DMCore
import Foundation

/// What keeps the downloads going, and tells of them outside of the window.
@MainActor
final class Surroundings {
    private let model: AppModel
    private let shell: DesktopShell
    private var timer: Timer?
    /// The states the tasks had a moment ago.
    private var states: [UUID: TaskState] = [:]
    private var isAwake = false
    private var shown: Progress?

    private struct Progress: Equatable {
        /// Nil: nothing runs.
        var percent: Int?
        var waiting: Int
    }

    init(_ model: AppModel, _ shell: DesktopShell) { (self.model, self.shell) = (model, shell) }

    func begin() {
        states = Dictionary(uniqueKeysWithValues: model.store.tasks.map { ($0.id, $0.state) })
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        // What was connected before the computer slept is not any more.
        DesktopPlatform.listen()
        DesktopPlatform.onWake { Task { @MainActor in Bridge.shared?.shell.wokeUp() } }
    }

    private func tick() {
        let tasks = model.store.tasks, running = RunningDownloads(model.store)
        if isAwake == running.isEmpty {
            isAwake = !running.isEmpty
            DesktopPlatform.stayAwake(isAwake)
        }
        let progress = Progress(percent: running.isEmpty ? nil : Int((TaskTotals(running.tasks).fractionCompleted ?? 0) * 100), waiting: tasks.count { $0.state == .needsUser })
        if progress != shown {
            shown = progress
            DesktopPlatform.show(progress: progress.percent, waiting: progress.waiting)
        }
        for task in tasks {
            let before = states.updateValue(task.state, forKey: task.id)
            guard let before, before != task.state else { continue }
            switch task.state {
            case .completed where before != .seeding, .seeding where before == .downloading: Self.say(task.title, L("Done"), task.id)
            case .failed: Self.say(task.title, task.trouble ?? L("Failed"), task.id)
            default: break
            }
        }
        let known = Set(tasks.map(\.id))
        for id in states.keys where !known.contains(id) { states[id] = nil }
    }

    /// A notification of the system's, only when the user looks at something else.
    static func say(_ title: String, _ text: String, _ task: UUID) {
        guard !Bridge.shared.windows.isActive else { return }
        DesktopPlatform.notify(title, text, task)
    }
}
