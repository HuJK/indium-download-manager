import DMCore
import DMWeb
import Foundation
import Observation

enum AppTab: Hashable {
    case downloads, plugins, settings
}

/// What a phone has around the app: what goes on while the app is not on screen, and what shows the downloads then.
@MainActor
protocol MobileSurroundings: AnyObject {
    /// Something keeps the app running in the background (besides a permit of the system's).
    var keepsRunning: Bool { get }
    /// The user sees how fast the downloads are, also outside of the app.
    var showsDownloads: Bool { get }
    func appLeft()
    func appCameBack()
    /// Over whatever is on screen. False: nobody could be asked.
    func ask(_ message: String, title: String?, buttons: [(String, Bool)]) async -> Bool
    /// There is one small window for video: the player gets it.
    func makeRoomForPlayer()
}

/// The shell of a phone or tablet: one window. A plug-in's screen covers all of it, one thing is asked at a time, and the
/// app stops when it leaves the screen, unless the system lets it go on.
@MainActor
@Observable
final class MobileShell: Shell {
    @ObservationIgnored private unowned let model: AppModel
    let surroundings: any MobileSurroundings
    let overlay = Overlay()
    let pages = PageState()

    init(_ model: AppModel, _ surroundings: any MobileSurroundings) {
        self.model = model
        self.surroundings = surroundings
    }

    func overlay(for pluginID: String?) -> Overlay { overlay }
    func overlayInFront(for pluginID: String?) -> Overlay { overlay }

    // MARK: Where the user is

    /// The page that is open. Downloads opened from elsewhere are all of them, so that the new one is seen (WideView).
    var selectedTab: AppTab = .downloads { didSet { if selectedTab == .downloads { taskFilter = .all } } }
    /// Which tasks the list has on a wide screen.
    var taskFilter: TaskFilter = .all
    /// The pages open in the Downloads tab. On a wide screen the first is the task beside the list.
    var downloadsPath: [DownloadRoute] = []
    /// The task beside the list.
    var pickedTask: UUID? {
        guard case .task(let id)? = downloadsPath.first, model.store.task(id) != nil else { return nil }
        return id
    }
    /// The plugin whose UI is open full screen (one at a time).
    var runningPlugin: InstalledPlugin?

    func show(_ plugin: InstalledPlugin) { runningPlugin = plugin }
    func isShowing(_ pluginID: String) -> Bool { runningPlugin?.id == pluginID }
    func updated(_ plugin: InstalledPlugin) { if runningPlugin?.id == plugin.id { runningPlugin = plugin } }
    func removed(_ pluginID: String) { if isShowing(pluginID) { runningPlugin = nil } }

    /// Closes the running plugin. Its tasks keep going: they belong to the downloader.
    func exitPlugin(showDownloads: Bool) {
        runningPlugin = nil
        if showDownloads { selectedTab = .downloads }
    }

    func showDownloads() {
        selectedTab = .downloads
        runningPlugin = nil
    }

    /// What it asks comes over whatever is open.
    func showTask(_ id: UUID) { selectedTab = .downloads }

    func showPlugins(_ focus: MarketFocus) {
        selectedTab = .plugins
        runningPlugin = nil
        overlay.newTaskClosed()
        pages.marketFocus = focus
    }

    #if !STORE_BUILD
    func showSources(adding: AddSourceRequest) {
        selectedTab = .settings
        runningPlugin = nil
        overlay.newTaskClosed()
        pages.addingSource = adding
    }
    #endif

    // MARK: Leaving and coming back

    private(set) var isInForeground = true
    /// Whether the app was really suspended while in the background.
    @ObservationIgnored private let suspension = SuspensionWatch()

    /// Engines that only run in the foreground stop when the app leaves it and pick up when it returns.
    func appIsOnScreen(_ active: Bool) {
        isInForeground = active
        let suspended = active && suspension.enteredForeground()
        if !active { suspension.enteredBackground() }
        model.measureRates(active || surroundings.showsDownloads)
        if active { model.cameBack(afterSuspension: suspended) } else { model.left() }
        if active { surroundings.appCameBack() } else { surroundings.appLeft() }
    }

    /// Something that keeps the app running in the background began or ended.
    func backgroundRunningChanged() {
        model.measureRates(isInForeground || surroundings.showsDownloads)
        if surroundings.keepsRunning { model.coordinator.backgroundPermitBegan() } else { model.coordinator.backgroundPermitEnded() }
    }

    /// Every second while it does. iOS may still suspend the app in between, when it hides the window (a locked screen): what
    /// that breaks is put right as soon as the app runs again.
    func runsOnInBackground() {
        guard !isInForeground, suspension.resumedInBackground() else { return }
        model.wokeUp()
    }

    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: any BrowserPage) async -> Bool {
        await surroundings.ask(message, title: title, buttons: buttons)
    }

    func playerOpens() { surroundings.makeRoomForPlayer() }
    func playerChanged() { backgroundRunningChanged() }
    func playerRuns() { runsOnInBackground() }
}
