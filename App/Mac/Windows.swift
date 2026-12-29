import AppKit
import DMCore
import DMWeb
import SwiftUI

/// The windows that are open: the main one, the settings, and one for each plug-in that runs, each recorded page and each
/// sign-in.
@MainActor
final class Windows: DesktopWindows {
    private let model: AppModel
    /// Set right after both are made.
    weak var shell: DesktopShell?
    private var plugins: [String: AppWindow] = [:]
    private var enginePages: [ObjectIdentifier: AppWindow] = [:]
    private var settings: AppWindow?
    /// The main window is SwiftUI's: set once it knows how to open it (`AppCommands`).
    var openMain: () -> Void = {}

    init(_ model: AppModel) { self.model = model }

    // MARK: Plug-ins

    func show(_ window: PluginWindow) {
        if let open = plugins[window.pluginID] { return open.show() }
        guard let shell, let plugin = model.plugins.plugin(window.pluginID) else { return }
        let content = PluginWindowView(window: window).surrounded(model, shell, window.overlay, self)
        let screen = AppWindow(plugin.manifest.name, size: CGSize(width: 1100, height: 760), name: "plugin " + plugin.id, content: content) { [weak self] in
            self?.plugins[window.pluginID] = nil
            self?.shell?.closed(window)
        }
        plugins[window.pluginID] = screen
        screen.show()
    }

    func close(_ window: PluginWindow) { plugins[window.pluginID]?.close() }

    var front: String? { plugins.first { $0.value.window.isKeyWindow }?.key }

    // MARK: The main window and the settings

    private var main: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(IndiumApp.mainWindow) == true } }

    func showMain() {
        openMain()
        if let main, main.isMiniaturized { main.deminiaturize(nil) }
        NSApp.activate()
    }

    func showSettings() {
        guard let shell else { return }
        let window = settings ?? AppWindow(L("Settings"), size: CGSize(width: 860, height: 580), name: "settings", content: SettingsWindow().surrounded(model, shell, shell.overlay, self)) { [weak self] in
            self?.settings = nil
        }
        settings = window
        window.show()
    }

    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: (any BrowserPage)?) async -> Bool {
        await Screens.ask(message, title: title, buttons: buttons, over: page?.view)
    }

    // MARK: Others

    func signIn(_ request: LoginRequest) {
        guard let shell else { return }
        AppWindow(request.account.title ?? request.plugin.manifest.name, size: CGSize(width: 560, height: 720),
                  content: LoginView(request: request).surrounded(model, shell, shell.overlay, self)).show()
    }

    /// The page an engine works with; closed, the download goes on.
    func show(_ page: EnginePage) {
        let key = ObjectIdentifier(page.page)
        if let open = enginePages[key] { return open.show() }
        let window = AppWindow(page.title, size: CGSize(width: 1000, height: 700), content: EnginePageView(shown: page)) { [weak self] in
            self?.enginePages[key] = nil
        }
        enginePages[key] = window
        window.show()
    }
}

extension View {
    /// What every window's views ask for.
    func surrounded(_ model: AppModel, _ shell: DesktopShell, _ overlay: Overlay, _ windows: Windows) -> some View {
        environment(model).environment(shell).environment(overlay).environment(shell.pages).environment(\.windows, windows)
    }
}

extension EnvironmentValues {
    @Entry var windows: Windows?
}

extension AppModel {
    /// The Finder, with the file or the folder picked.
    func showInFiles(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

/// What can be done with a file or a folder that is there: in menus, and beside it.
struct FileActions: View {
    @Environment(AppModel.self) private var model
    let url: URL

    var body: some View {
        ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }.tint(.blue)
        Button { model.showInFiles(url) } label: { Label("Show in Finder", systemImage: "folder") }.tint(.indigo)
    }
}

extension View {
    /// Pages that an engine shows (`AppModel.enginePage`) get windows of their own.
    func showsEnginePages() -> some View { modifier(EnginePages()) }
}

private struct EnginePages: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.windows) private var windows
    func body(content: Content) -> some View {
        content.onChange(of: model.enginePage?.id) {
            guard let page = model.enginePage else { return }
            model.enginePage = nil
            windows?.show(page)
        }
    }
}
