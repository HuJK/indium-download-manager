import DMCore
import Foundation
import Observation

/// What one window shows over its pages: a short message, the new-task window, the question about a script. A phone has one
/// for everything. On a computer every window has its own, so that something is asked and said where it happened.
@MainActor
@Observable
final class Overlay {
    // MARK: A short message

    private(set) var banner: String?
    /// Whether tapping it does something (a script's `GM_notification` with `onclick`).
    private(set) var bannerTappable = false
    @ObservationIgnored private var bannerID = UUID()
    @ObservationIgnored private var bannerTap: (@MainActor () -> Void)?
    @ObservationIgnored private var bannerDone: (@MainActor (_ clicked: Bool) -> Void)?

    /// - Parameter onDone: it went: tapped, or not. A newer message replaces it.
    func say(_ text: String, seconds: Double = 2.5, onTap: (@MainActor () -> Void)? = nil, onDone: (@MainActor (_ clicked: Bool) -> Void)? = nil) {
        let previous = bannerDone
        bannerDone = nil
        previous?(false)
        let id = UUID()
        bannerID = id
        banner = text
        bannerTap = onTap
        bannerTappable = onTap != nil
        bannerDone = onDone
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(max(seconds, 1), 60)))
            if self?.bannerID == id { self?.dismissBanner(clicked: false) }
        }
    }

    /// `onTap` first, then `onDone(true)`: a script hears `onclick` before `ondone` (as in Tampermonkey).
    /// The message goes first, so what `onTap` shows (another one) stays.
    func tapBanner() {
        let tap = bannerTap, done = bannerDone
        bannerDone = nil
        dismissBanner(clicked: true)
        tap?()
        done?(true)
    }

    private func dismissBanner(clicked: Bool) {
        let done = bannerDone
        (bannerDone, bannerTap, bannerTappable, banner) = (nil, nil, false, nil)
        done?(clicked)
    }

    // MARK: The new-task window

    /// The new-task window, when open, with what it opened with.
    private(set) var newTask: NewTaskRequest?
    /// Windows asked for while one was open, shown one after another.
    @ObservationIgnored private var queuedNewTasks: [NewTaskRequest] = []
    /// Those that can be seen: one that is closed takes a moment to go (Apple's sheets tell, App/UI/Overlays.swift).
    @ObservationIgnored private var visibleNewTasks: Set<UUID> = []

    /// Opens the new-task window, or queues the request while one is open: a page's download must not replace the window the
    /// user is filling in.
    func present(_ request: NewTaskRequest) {
        withdrawGone()
        if newTask == nil, visibleNewTasks.isEmpty { newTask = request } else { queuedNewTasks.append(request) }
    }

    /// Opens the window with this instead of whatever it had, as soon as that one is gone.
    func replaceNewTask(with request: NewTaskRequest) {
        guard !visibleNewTasks.isEmpty else { return newTask = request }
        queuedNewTasks.insert(request, at: 0)
        newTaskClosed()
    }

    func newTask(_ id: UUID, isVisible: Bool) {
        if isVisible { visibleNewTasks.insert(id) } else { visibleNewTasks.remove(id) }
    }

    /// Not wanted any more, whether it is shown already or not.
    func withdraw(_ id: UUID) {
        queuedNewTasks.removeAll { $0.id == id }
        if newTask?.id == id { newTaskClosed() }
    }

    /// Queued windows about something that is no more (a page that loads itself again and again asks each time) are not shown:
    /// as if the user had cancelled them.
    private func withdrawGone() {
        let gone = queuedNewTasks.filter(\.isGone)
        queuedNewTasks.removeAll(where: \.isGone)
        gone.forEach { $0.cancel() }
    }

    /// The window is closing.
    func newTaskClosed() { newTask = nil }

    /// The window is gone from the screen: the next queued one opens. Not before: a sheet that is still closing would take the
    /// next request over, and end it with its own.
    func openQueuedNewTask() {
        // (Its view may say so only afterwards.)
        visibleNewTasks = []
        withdrawGone()
        guard newTask == nil, !queuedNewTasks.isEmpty else { return }
        newTask = queuedNewTasks.removeFirst()
    }

    /// The window it was in is gone: nobody answers any more.
    func end() {
        newTask?.cancel()
        queuedNewTasks.forEach { $0.cancel() }
        (newTask, queuedNewTasks) = (nil, [])
        dismissBanner(clicked: false)
    }

    #if !STORE_BUILD
    /// A side-loaded userscript waiting for the user's yes (plan section 14).
    var userscriptInstall: UserscriptInstallRequest?
    #endif
}
