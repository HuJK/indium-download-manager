import BackgroundTasks
import DMCore
import Foundation

/// The plan's background permit (section 12): on iOS 26 and later, when the user starts a task whose engine
/// stops with the app (BitTorrent, a plugin's own runtime), the app asks for a continued processing
/// task. The system then keeps the app running in the background and shows the progress, which the
/// user can cancel from there. On iOS 17 and 18 there is none, and those tasks pause in the background
/// as before.
@MainActor
final class BackgroundPermitService: BackgroundPermitProvider {
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "org.hujk.indium") + ".continued" }

    /// The system's own permit. While it is held the system shows the progress, in a Live Activity of its own.
    private(set) var isGranted = false
    /// Whether something else keeps the app running (the Picture in Picture window, the player).
    var runsAnyway: () -> Bool = { false }
    var isActive: Bool { isGranted || runsAnyway() }
    private var submitted = false
    private var task: AnyObject?
    private var timer: Timer?
    private weak var coordinator: TaskCoordinator?

    init(coordinator: TaskCoordinator) {
        self.coordinator = coordinator
    }

    /// Must run while the app is launching, before any request.
    func register() {
        guard #available(iOS 26, *) else { return }
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.began(task)
            }
        }
        if !ok { NSLog("[permit] cannot register \(Self.identifier)") }
    }

    func requestPermit() {
        guard #available(iOS 26, *), !isGranted, !submitted else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: Self.identifier, title: L("Indium Is Downloading"),
                                                       subtitle: L("Running in the background"))
        // Run now or not at all: the tasks fall back to pausing in the background.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            submitted = true
        } catch {
            NSLog("[permit] request refused: \(error)")
        }
    }

    @available(iOS 26, *)
    private func began(_ task: BGContinuedProcessingTask) {
        submitted = false
        isGranted = true
        self.task = task
        task.expirationHandler = { [weak self] in
            // The system took it back, or the user cancelled it from the progress UI.
            Task { @MainActor [weak self] in self?.end(success: false) }
        }
        report()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.report() }
        }
    }

    /// Progress over everything that downloads; done when nothing does any more.
    private func report() {
        guard #available(iOS 26, *), let task = task as? BGContinuedProcessingTask, let coordinator else { return }
        let work = coordinator.permitWork
        if work.isEmpty {
            end(success: true)
            return
        }
        // In bytes, set on the task's own progress: every report moves it.
        let progress = TaskTotals.systemProgress(work)
        task.progress.totalUnitCount = progress.total
        task.progress.completedUnitCount = progress.completed
        let title = work.count == 1 ? work[0].title : L("\(count: work.count) tasks")
        task.updateTitle(L("Indium Is Downloading"), subtitle: "\(title) \u{00B7} \(Bytes.string(progress.completed))")
    }

    private func end(success: Bool) {
        timer?.invalidate()
        timer = nil
        if #available(iOS 26, *), let task = task as? BGContinuedProcessingTask {
            task.setTaskCompleted(success: success)
        }
        task = nil
        isGranted = false
        coordinator?.backgroundPermitEnded()
    }
}
