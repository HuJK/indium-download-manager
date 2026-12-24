import SwiftUI
import UserNotifications
import DMCore

@main
struct IndiumApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { model.handleOpenURL($0) }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // .inactive is brief (app switcher, alerts); only a real background stops foreground engines.
            if phase == .active { model.scenePhaseChanged(active: true) }
            if phase == .background { model.scenePhaseChanged(active: false) }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Background task handlers must be registered before launching finishes.
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated {
            AppModel.shared.permits.register()
            UNUserNotificationCenter.current().delegate = AppModel.shared.promptPresenter
        }
        return true
    }

    /// iOS relaunched us because the background URLSession has events. Creating the engine
    /// (via AppModel.shared) reconnects to the session; it calls the handler when events are drained.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated {
            let model = AppModel.shared
            if identifier == model.backgroundSessionIdentifier {
                model.urlEngine.backgroundCompletionHandler = completionHandler
            } else if identifier == model.transferSessionIdentifier {
                model.transfers.backgroundCompletionHandler = completionHandler
            } else {
                completionHandler()
            }
        }
    }
}
