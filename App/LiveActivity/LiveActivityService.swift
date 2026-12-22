import ActivityKit
import DMCore
import Foundation

/// Starts, updates and ends the downloads Live Activity from the task store. A Live Activity can only
/// be started while the app is in the foreground; updates also go out while the app runs in the
/// background (a background permit, or URLSession waking it).
@MainActor
final class LiveActivityService {
    static let enabledKey = "liveActivityEnabled"

    private let store: TaskStore
    private let coordinator: TaskCoordinator
    private var timer: Timer?
    private var activity: Activity<DownloadsActivityAttributes>?
    private var lastState: DownloadsActivityAttributes.ContentState?

    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            refresh()
        }
    }

    init(store: TaskStore, coordinator: TaskCoordinator) {
        self.store = store
        self.coordinator = coordinator
        // An activity left from the last run (the app was ended) is taken over, not duplicated.
        activity = Activity<DownloadsActivityAttributes>.activities.first
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// What the activity shows now, or nil when nothing is running.
    func currentState() -> DownloadsActivityAttributes.ContentState? {
        let running = store.tasks.filter { !$0.isWaitingInQueue && [.queued, .downloading].contains($0.state) }
        // Counted as the list shows them: a folder task whose files are separate counts once.
        func rows(_ tasks: [DownloadTask]) -> Int { Set(tasks.map { $0.groupID ?? $0.id }).count }
        let runningRows = Set(running.map { $0.groupID ?? $0.id })
        let waiting = rows(store.tasks.filter { $0.isWaitingInQueue && !runningRows.contains($0.groupID ?? $0.id) })
        guard !running.isEmpty || waiting > 0 else { return nil }
        let totals = TaskTotals(running)
        let title: String
        if let newest = running.first {
            title = newest.groupID.flatMap { store.group($0)?.title } ?? newest.title
        } else {
            title = "排隊中"
        }
        return .init(activeCount: runningRows.count, waitingCount: waiting, receivedBytes: totals.receivedBytes,
                     expectedBytes: totals.expectedBytes, title: title,
                     needsForegroundCount: coordinator.foregroundOnlyWork.count, finished: false)
    }

    func refresh() {
        guard isEnabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            end()
            return
        }
        guard let state = currentState() else {
            end()
            return
        }
        guard state != lastState else { return }
        lastState = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(120))
        if let activity, activity.activityState == .active {
            Task { await activity.update(content) }
        } else {
            do {
                activity = try Activity.request(attributes: DownloadsActivityAttributes(), content: content)
            } catch {
                // Not allowed right now (the app is in the background); try again on the next tick.
                lastState = nil
            }
        }
    }

    private func end() {
        guard let activity else { return }
        self.activity = nil
        var final = lastState ?? .init(activeCount: 0, waitingCount: 0, receivedBytes: 0, expectedBytes: nil,
                                       title: "", needsForegroundCount: 0, finished: true)
        final.finished = true
        final.activeCount = 0
        final.waitingCount = 0
        lastState = nil
        Task {
            await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(4)))
        }
    }
}
