import SwiftUI
import UserNotifications
import DMCore

@main
struct IndiumApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared
    private let shell = AppDelegate.shell
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model).environment(shell).environment(shell.overlay).environment(shell.pages)
                .onOpenURL { model.handleOpenURL($0) }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // .inactive is brief (app switcher, alerts); only a real background stops foreground engines.
            if phase == .active { shell.appIsOnScreen(true) }
            if phase == .background { shell.appIsOnScreen(false) }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    @MainActor private static let prompts = PromptPresenter()
    @MainActor private static let pages = WebPagePresenter()
    /// The one window, and what is around it.
    @MainActor static let shell: MobileShell = {
        let model = AppModel.shared, surroundings = Surroundings(store: model.store, coordinator: model.coordinator)
        let shell = MobileShell(model, surroundings)
        model.shell = shell
        surroundings.begin(model)
        // What asks the user, and the pages of plug-ins' programs, come over whatever is on screen.
        prompts.model = model
        model.pluginService.desk.prompter = prompts
        model.webPages.presenter = pages
        return shell
    }()

    /// Background task handlers must be registered before launching finishes.
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated {
            Self.shell.phone.permits.register()
            UNUserNotificationCenter.current().delegate = Self.prompts
        }
        return true
    }

    /// iOS relaunched us because the background URLSession has events. Creating the engine
    /// (via AppModel.shared) reconnects to the session; it calls the handler when events are drained.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated {
            AppModel.shared.apple.sessionHasNews(identifier, done: completionHandler)
        }
    }
}
