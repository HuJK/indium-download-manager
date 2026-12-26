import DMCore
import DMWeb
import Foundation
import Observation

/// Which windows there are; the screens open and close them as this says.
@MainActor @Observable
final class DesktopWindowList: DesktopWindows {
    var showsSettings = false
    /// The plug-in whose window the user works in.
    private(set) var front: String?
    /// How often each was asked to come to the front.
    private(set) var mainCalls = 0
    private(set) var settingsCalls = 0

    func showMain() {
        mainCalls += 1
        DesktopPlatform.bringToFront("Indium")
    }
    func showSettings() {
        (showsSettings, settingsCalls) = (true, settingsCalls + 1)
        DesktopPlatform.bringToFront(L("Settings"))
    }

    // MARK: Plug-ins

    /// Set once both are there.
    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored weak var shell: DesktopShell?
    private(set) var plugins: [PluginPages] = []

    func show(_ window: PluginWindow) {
        if let open = plugins.first(where: { $0.window === window }) {
            open.calls += 1
            if let plugin = open.plugin { DesktopPlatform.bringToFront(plugin.manifest.name) }
            return
        }
        if let model { plugins.append(PluginPages(window, model)) }
    }

    func close(_ window: PluginWindow) {
        guard let i = plugins.firstIndex(where: { $0.window === window }) else { return }
        plugins.remove(at: i).close()
        came(.plugin(window.pluginID), toFront: false)
        Bridge.shared.places.closeAll(in: .plugin(window.pluginID))
        shell?.closed(window)
    }

    /// The user works in this window, or not any more.
    func came(_ window: Places.Window, toFront isFront: Bool) {
        if isFront {
            active.insert(window)
            Bridge.shared.places.came(to: window)
        } else { active.remove(window) }
        front = active.lazy.compactMap { if case .plugin(let id) = $0 { id } else { nil } }.first
    }
    @ObservationIgnored private var active: Set<Places.Window> = []
    /// The user looks at one of them.
    var isActive: Bool { !active.isEmpty }

    // MARK: Questions

    struct Question {
        let id = UUID()
        var message: String
        var title: String?
        var buttons: [(String, Bool)]
        /// The plug-in whose window it is asked in; nil: the main one.
        var window: String?
        fileprivate var answer: CheckedContinuation<Bool, Never>
    }
    private var questions: [Question] = []
    var question: Question? { questions.first }

    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: (any BrowserPage)?) async -> Bool {
        await withCheckedContinuation { questions.append(Question(message: message, title: title, buttons: buttons, window: page.flatMap(window(of:)), answer: $0)) }
    }

    private func window(of page: any BrowserPage) -> String? {
        plugins.first { $0.page?.page === page || $0.panel?.page.page === page || $0.browser?.tab(of: page) != nil }?.window.pluginID
    }

    /// - Parameter button: nil: closed without one.
    func answered(_ id: UUID, _ button: Int?) {
        guard let i = questions.firstIndex(where: { $0.id == id }) else { return }
        let question = questions.remove(at: i)
        question.answer.resume(returning: button.flatMap { question.buttons.indices.contains($0) ? question.buttons[$0].1 : nil } ?? false)
    }
}
