import ActivityKit
import DMCore
import Foundation

/// Starts, updates and ends the downloads Live Activity from the task store. A Live Activity can only
/// be started while the app is in the foreground; updates also go out while the app runs in the
/// background (a background permit, or URLSession waking it). There is never one beside the system's own, which iOS shows
/// for a background permit.
@MainActor
final class LiveActivityService {
    static let enabledKey = "liveActivityEnabled"

    private let store: TaskStore
    private let coordinator: TaskCoordinator
    private var timer: Timer?
    private var activity: Activity<DownloadsActivityAttributes>?
    private var lastState: DownloadsActivityAttributes.ContentState?
    /// The tasks the activity has been about: what became of them is what it says at the end.
    private var covered: Set<UUID> = []
    /// Ended while the user was away, and still on the Lock Screen: gone once they are back.
    private var left: Activity<DownloadsActivityAttributes>?
    /// Whether the system shows the downloads itself (`BackgroundPermitService.isGranted`).
    var systemShows: () -> Bool = { false }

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
        let running = RunningDownloads(store)
        guard !running.isEmpty else { return nil }
        covered.formUnion(running.covered)
        let totals = TaskTotals(running.tasks)
        let needsUser = covered.compactMap(store.task).filter { $0.state == .needsUser }
        return .init(activeCount: running.tasks.count, waitingCount: running.waiting, receivedBytes: totals.shownReceived,
                     expectedBytes: totals.shownExpected, title: running.tasks.first?.title ?? L("Queued"),
                     needsForegroundCount: coordinator.foregroundOnlyWork.count,
                     needsUserCount: needsUser.count, outcome: nil, fraction: totals.fractionCompleted,
                     stage: running.tasks.count == 1 ? running.tasks[0].stage?.title : nil)
    }

    func refresh() {
        if let left, coordinator.isInForeground {
            self.left = nil
            Task { await left.end(nil, dismissalPolicy: .immediate) }
        }
        guard !systemShows() else {
            // What became of the downloads is for the system's to say, too.
            covered = []
            end()
            return
        }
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
        lastState = nil
        let tasks = covered.compactMap(store.task)
        covered = []
        // Turned off, the system's took over, or its tasks were removed (or are from before the app was ended): nothing to say.
        guard isEnabled, !tasks.isEmpty else {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
            return
        }
        let totals = TaskTotals(tasks)
        let outcome: DownloadsActivityAttributes.Outcome = switch totals.state {
        case .completed, .seeding: .completed
        case .failed: .failed
        case .needsUser: .needsUser
        case .needsForeground: .needsForeground
        case .paused, .queued, .downloading: .paused
        }
        let about = tasks.first { $0.state == totals.state }
        let final = DownloadsActivityAttributes.ContentState(
            activeCount: 0, waitingCount: 0, receivedBytes: totals.receivedBytes, expectedBytes: totals.expectedBytes,
            title: about?.title ?? "",
            needsForegroundCount: 0, needsUserCount: 0, outcome: outcome, fraction: totals.fractionCompleted)
        // Something for the user to come back for stays on the Lock Screen until they do.
        let stays = outcome != .completed && !coordinator.isInForeground
        if stays { left = activity }
        Task {
            await activity.end(ActivityContent(state: final, staleDate: nil),
                               dismissalPolicy: stays ? .default : .after(Date().addingTimeInterval(4)))
        }
    }
}
