import AppKit
import DMCore
import SwiftUI
import UserNotifications

/// What shows the downloads outside of the app's own windows and keeps them going: the Dock's icon, a notification when one
/// is through, and a Mac that does not fall asleep meanwhile. The iPhone has another (App/iOS/Surroundings.swift).
@MainActor @Observable
final class Surroundings {
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var activity: NSObjectProtocol?
    /// The states the tasks had a moment ago.
    @ObservationIgnored private var states: [UUID: TaskState] = [:]
    @ObservationIgnored private lazy var icon = DockIcon()
    @ObservationIgnored private var hasAsked = false

    func begin(_ model: AppModel, _ shell: DesktopShell) {
        self.model = model
        states = Dictionary(uniqueKeysWithValues: model.store.tasks.map { ($0.id, $0.state) })
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // What was connected before the Mac slept is not any more.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak shell] _ in
            MainActor.assumeIsolated { shell?.wokeUp() }
        }
    }

    private func tick() {
        guard let model else { return }
        let tasks = model.store.tasks, running = RunningDownloads(model.store)
        icon.show(!running.isEmpty, TaskTotals(running.tasks).fractionCompleted, waiting: tasks.count { $0.state == .needsUser })
        stayAwake(!running.isEmpty)
        if !running.isEmpty { askOnce() }
        for task in tasks {
            let before = states.updateValue(task.state, forKey: task.id)
            guard let before, before != task.state else { continue }
            switch task.state {
            case .completed where before != .seeding, .seeding where before == .downloading: isThrough(task, model)
            case .failed: say(task.title, task.trouble ?? L("Failed"), task.id)
            default: break
            }
        }
        let known = Set(tasks.map(\.id))
        for id in states.keys where !known.contains(id) { states[id] = nil }
    }

    /// While something downloads the Mac does not fall asleep by itself, and the system does not slow the app down.
    private func stayAwake(_ on: Bool) {
        if on, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Downloading")
        } else if !on, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    // MARK: Notifications

    /// Quiet ones need no question; the user can make them louder, or turn them off.
    private func askOnce() {
        guard !hasAsked else { return }
        hasAsked = true
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .provisional]) }
    }

    private func isThrough(_ task: DownloadTask, _ model: AppModel) {
        if let url = task.openURL(in: model.layout) {
            // The Downloads folder in the Dock jumps, as with Safari.
            DistributedNotificationCenter.default().post(name: Notification.Name("com.apple.DownloadFileFinished"), object: url.resolvingSymlinksInPath().path)
        }
        say(task.title, L("Done"), task.id)
    }

    /// The user has the app in front, and a window of it. (With all of them put away in the Dock, it stays in front.)
    static var isLookedAt: Bool { NSApp.isActive && NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled) } }

    /// Only when the user looks at something else.
    private func say(_ title: String, _ text: String, _ task: UUID) {
        guard !Self.isLookedAt else { return }
        let content = UNMutableNotificationContent()
        (content.title, content.body) = (title, text)
        content.userInfo = ["task": task.uuidString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "task-\(task.uuidString)", content: content, trigger: nil))
    }
}

/// The app's icon in the Dock, with a bar while something downloads.
@MainActor
private final class DockIcon {
    private var shown: (percent: Int, waiting: Int)?
    private let view = NSImageView()
    private let bar = Bar()

    /// - Parameter fraction: nil: nobody knows how much is still to come; the bar is empty.
    func show(_ isRunning: Bool, _ fraction: Double?, waiting: Int) {
        let now = (percent: isRunning ? Int((fraction ?? 0) * 100) : -1, waiting: waiting)
        if let shown, shown == now { return }
        shown = now
        let tile = NSApp.dockTile
        tile.badgeLabel = waiting > 0 ? "\(waiting)" : nil
        if !isRunning { tile.contentView = nil } else {
            if tile.contentView == nil {
                view.image = NSApp.applicationIconImage
                view.frame = CGRect(origin: .zero, size: tile.size)
                bar.frame = CGRect(x: 0, y: 0, width: tile.size.width, height: tile.size.height)
                view.addSubview(bar)
                tile.contentView = view
            }
            bar.fraction = Double(now.percent) / 100
        }
        tile.display()
    }

    private final class Bar: NSView {
        var fraction = 0.0 { didSet { needsDisplay = true } }

        override func draw(_ dirtyRect: NSRect) {
            let whole = CGRect(x: bounds.width * 0.1, y: bounds.height * 0.12, width: bounds.width * 0.8, height: bounds.height * 0.1)
            func pill(_ rect: CGRect, _ color: NSColor) {
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            }
            pill(whole, NSColor.black.withAlphaComponent(0.55))
            let inner = whole.insetBy(dx: 1.5, dy: 1.5)
            pill(CGRect(x: inner.minX, y: inner.minY, width: max(inner.height, inner.width * fraction), height: inner.height), .controlAccentColor)
        }
    }
}

/// Settings: where the progress is shown. The Dock has it without being asked.
struct ProgressSettings: View {
    var body: some View { EmptyView() }
}
