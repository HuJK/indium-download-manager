import DMCore
import DMLinux
import DMWasm
import SwiftUI
import UserNotifications

@main
struct IndiumApp: App {
    static let mainWindow = "main"
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        #if FULL_BUILD
        // Its signature lets it (project.yml). Indium SE interprets them, like the iPhone's.
        WasmEngine.translate()
        LinuxBackend.translates = true
        #endif
    }

    var body: some Scene {
        let (model, shell, windows) = (AppModel.shared, AppDelegate.shell, AppDelegate.windows)
        Window(BuildFlavor.appName, id: Self.mainWindow) {
            MainWindow()
                .surrounded(model, shell, shell.overlay, windows)
                .onOpenURL { model.handleOpenURL($0) }
        }
        .defaultSize(width: 1100, height: 680)
        .commands { AppCommands(model: model, shell: shell, windows: windows) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static let windows = Windows(AppModel.shared)
    /// Who has the windows, and what is around them.
    @MainActor static let shell: DesktopShell = {
        let model = AppModel.shared, shell = DesktopShell(model, windows)
        windows.shell = shell
        model.shell = shell
        // What asks the user, and the pages of plug-ins' programs, come in windows of their own.
        prompts.model = model
        model.pluginService.desk.prompter = prompts
        model.webPages.presenter = pages
        return shell
    }()
    @MainActor private static let prompts = PromptPresenter()
    @MainActor private static let pages = WebPagePresenter()
    @MainActor private static let surroundings = Surroundings()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shell.begin()
        Self.surroundings.begin(AppModel.shared, Self.shell)
        UNUserNotificationCenter.current().delegate = Self.prompts
    }

    /// Downloads go on without a window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidBecomeActive(_ notification: Notification) { AppModel.shared.apple.appCameBack() }

    /// Quitting stops the downloads: the user is asked, and what is there of them is kept.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.shell.stopsByQuitting > 0 {
            let alert = NSAlert()
            alert.messageText = L("Downloads are running. Quit anyway?")
            alert.informativeText = L("They go on when you open \(BuildFlavor.appName) again.")
            alert.addButton(withTitle: L("Quit"))
            alert.addButton(withTitle: L("Cancel")).keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        Task {
            Self.shell.quits()
            // The system does not wait for long either.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await AppModel.shared.apple.quit() }
                group.addTask { try? await Task.sleep(for: .seconds(4)) }
                await group.next()
                group.cancelAll()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(), item = NSMenuItem(title: L("New Download"), action: #selector(newDownload), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @MainActor @objc private func newDownload() { Self.shell.overlayInFront(for: nil).present(NewTaskRequest()) }
}
