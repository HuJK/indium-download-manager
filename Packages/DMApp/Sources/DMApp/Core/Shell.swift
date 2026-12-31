import DMCore
import DMWeb
import Foundation

/// Who has the windows. The core says that something is to be asked, said or shown; where that is, and when the app has to
/// stop, is the shell's: a phone has one window (`MobileShell`), a computer has many (`DesktopShell`).
@MainActor
protocol Shell: AnyObject {
    /// Where something that concerns a plug-in is said; nil: something of the app's own.
    func overlay(for pluginID: String?) -> Overlay
    /// The same for what the user has to answer now: it is brought to where they see it.
    func overlayInFront(for pluginID: String?) -> Overlay

    /// The user sees the app. New tasks are made only then, and work that needs the user waits.
    var isInForeground: Bool { get }

    /// Opens a plug-in's screen.
    func show(_ plugin: InstalledPlugin)
    func isShowing(_ pluginID: String) -> Bool
    /// Its manifest is another now (the user changed how it signs in).
    func updated(_ plugin: InstalledPlugin)
    /// It is not installed any more.
    func removed(_ pluginID: String)
    /// The downloads, instead of whatever covers them.
    func showDownloads()
    /// The task of a notification the user tapped.
    func showTask(_ id: UUID)
    /// Manage Plug-ins, on what a market page's install link asked for.
    func showPlugins(_ focus: MarketFocus)
    #if !STORE_BUILD
    /// The Add Source window.
    func showSources(adding: AddSourceRequest)
    #endif

    /// A page's question to the user, in words of the app's around it. False: nobody could be asked.
    /// - Parameter buttons: their names, and what each answers.
    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: any BrowserPage) async -> Bool

    /// The player opens: other small windows make room for it.
    func playerOpens()
    /// It began or stopped to play. On a phone the app goes on in the background only while something does.
    func playerChanged()
    /// Every second while it plays.
    func playerRuns()
}
