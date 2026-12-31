import DMCore
import DMWeb
import Foundation
import Observation

/// The window one plug-in runs in: its own page, its browser, or both.
@MainActor
@Observable
final class PluginWindow: Identifiable {
    let pluginID: String
    let overlay = Overlay()
    /// It has a page of its own and a browser: which of them is in front.
    var showsBrowser = false

    init(_ pluginID: String) { self.pluginID = pluginID }
}

/// What the main window shows.
enum MainPage: Hashable {
    case downloads(TaskFilter), plugins
}

/// How a computer's windows are opened. What is in them is the shell's.
@MainActor
protocol DesktopWindows: AnyObject {
    /// Opens them, or brings them to the front.
    func showMain()
    func showSettings()
    func show(_ window: PluginWindow)
    func close(_ window: PluginWindow)
    /// The plug-in whose window the user works in.
    var front: String? { get }
    /// Over the window the page is in; without a page, over the one in front. False: nobody could be asked.
    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: (any BrowserPage)?) async -> Bool
}

/// The shell of a computer: many windows. Every plug-in runs in one of its own, several at a time; something is asked and said in
/// the window where it happened. The app goes on without any window, until the user quits it.
@MainActor
@Observable
final class DesktopShell: Shell {
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private let windows: any DesktopWindows
    /// Of the main window.
    let overlay = Overlay()
    let pages = PageState()

    init(_ model: AppModel, _ windows: any DesktopWindows) { (self.model, self.windows) = (model, windows) }

    /// Once the core knows its shell: from now on until the user quits the app is there.
    func begin() {
        model.measureRates(true)
        model.cameBack()
    }

    // MARK: The main window

    var page: MainPage = .downloads(.all) { didSet { if page != oldValue { picked = [] } } }
    /// The tasks picked in the list.
    var picked: Set<UUID> = []
    /// What there is to know of the picked task, beside the list.
    var showsDetails = true
    /// The file that is looked at without opening it.
    var quickLook: URL?
    /// What the user is about to remove.
    var deletion: Deletion?
    /// The page the settings have open.
    var settingsPage: SettingsPage? = .general

    func showDownloads() {
        if page == .plugins { page = .downloads(.all) }
        windows.showMain()
    }

    func showTask(_ id: UUID) {
        page = .downloads(.all)
        (picked, showsDetails) = ([id], true)
        windows.showMain()
    }

    func showPlugins(_ focus: MarketFocus) {
        page = .plugins
        pages.marketFocus = focus
        windows.showMain()
    }

    #if !STORE_BUILD
    func showSources(adding: AddSourceRequest) {
        settingsPage = .sources
        pages.addingSource = adding
        windows.showSettings()
    }
    #endif

    // MARK: Plug-ins

    /// In the order they were opened.
    private(set) var running: [PluginWindow] = []

    private func window(of pluginID: String?) -> PluginWindow? { running.first { $0.pluginID == pluginID } }

    func show(_ plugin: InstalledPlugin) {
        let window = window(of: plugin.id) ?? PluginWindow(plugin.id)
        if !running.contains(where: { $0 === window }) { running.append(window) }
        windows.show(window)
    }

    func isShowing(_ pluginID: String) -> Bool { window(of: pluginID) != nil }
    /// Its window looks the plug-in up itself.
    func updated(_ plugin: InstalledPlugin) {}

    /// Its window goes. The settings don't stay on its page, nor does what was typed there.
    func removed(_ pluginID: String) {
        close(pluginID)
        if settingsPage == .plugin(pluginID) { settingsPage = .general }
        pages.settingsDrafts[pluginID] = nil
    }

    func close(_ pluginID: String) { if let window = window(of: pluginID) { windows.close(window) } }

    /// The user, or the plug-in's end, closed it. Its tasks go on.
    func closed(_ window: PluginWindow) {
        running.removeAll { $0 === window }
        window.overlay.end()
    }

    // MARK: Where something is said

    func overlay(for pluginID: String?) -> Overlay { window(of: pluginID)?.overlay ?? overlay }

    /// Asked from a plug-in's window: over that one. Else over the main one.
    func overlayInFront(for pluginID: String?) -> Overlay {
        if let window = window(of: pluginID) {
            windows.show(window)
            return window.overlay
        }
        windows.showMain()
        return overlay
    }

    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: any BrowserPage) async -> Bool {
        await windows.ask(message, title: title, buttons: buttons, over: page)
    }

    // MARK: Running

    /// An app behind others runs like the one in front.
    let isInForeground = true

    /// Nothing is in the player's way, and nothing depends on it.
    func playerOpens() {}
    func playerChanged() {}
    func playerRuns() {}

    /// The computer slept.
    func wokeUp() { model.wokeUp() }

    /// Downloads that the user would stop by quitting.
    var stopsByQuitting: Int { RunningDownloads(model.store).tasks.count }

    /// The user quits: what runs is written down, and goes on when the app starts again.
    func quits() { model.left() }
}
