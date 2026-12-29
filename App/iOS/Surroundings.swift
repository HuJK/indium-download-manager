import DMCore
import SwiftUI

/// What shows the downloads outside of the app's own screens and keeps them going: the Live Activity, the Picture in
/// Picture window, iOS 26's background permit. The Mac has another (App/Mac/Surroundings.swift).
@MainActor @Observable
final class Surroundings: MobileSurroundings {
    /// iOS 26's continued processing task for engines that stop with the app (plan section 12).
    @ObservationIgnored let permits: BackgroundPermitService
    /// The downloads Live Activity.
    @ObservationIgnored private let liveActivity: LiveActivityService
    var liveActivityEnabled = true { didSet { liveActivity.isEnabled = liveActivityEnabled } }
    /// The downloads over other apps (Picture in Picture).
    let downloadsWindow = DownloadsWindow()

    init(store: TaskStore, coordinator: TaskCoordinator) {
        permits = BackgroundPermitService(coordinator: coordinator)
        coordinator.backgroundPermits = permits
        liveActivity = LiveActivityService(store: store, coordinator: coordinator)
    }

    func begin(_ model: AppModel) {
        liveActivity.systemShows = { [permits] in permits.isGranted }
        liveActivityEnabled = liveActivity.isEnabled
        permits.runsAnyway = { [downloadsWindow, player = model.player] in downloadsWindow.isOpen || player.keepsRunning }
        downloadsWindow.begin(model)
    }

    /// Something besides the system's permit keeps the app running in the background.
    var keepsRunning: Bool { permits.runsAnyway() }
    /// The user sees how fast the downloads are, also outside of the app.
    var showsDownloads: Bool { downloadsWindow.isOpen }

    func appLeft() {
        // Before iOS suspends the app: what stays on the Lock Screen has to be true.
        liveActivity.refresh()
    }

    func appCameBack() {
        downloadsWindow.appEnteredForeground()
        AppModel.shared.apple.appCameBack()
    }

    func ask(_ message: String, title: String?, buttons: [(String, Bool)]) async -> Bool { await Screens.ask(message, title: title, buttons: buttons) }

    /// The player opens: there is one small window.
    func makeRoomForPlayer() { downloadsWindow.close() }
}

extension MobileShell {
    /// The iPhone's own, which its screens know.
    var phone: Surroundings { surroundings as! Surroundings }
}

extension AppModel {
    /// The Files app, at this folder, or at the folder a file is in.
    func showInFiles(_ url: URL) {
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let folder = isFolder ? url : url.deletingLastPathComponent()
        guard let address = URL(string: "shareddocuments://" + folder.standardizedFileURL.path(percentEncoded: true)) else { return }
        System.open(address)
    }
}

/// What can be done with a file or a folder that is there: in menus, and swiping from the leading edge.
struct FileActions: View {
    @Environment(AppModel.self) private var model
    let url: URL

    var body: some View {
        ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }.tint(.blue)
        Button { model.showInFiles(url) } label: { Label("Show in Files", systemImage: "folder") }.tint(.indigo)
    }
}

/// Settings: where the progress is shown.
struct ProgressSettings: View {
    @Environment(MobileShell.self) private var shell

    var body: some View {
        @Bindable var surroundings = shell.phone
        @Bindable var window = surroundings.downloadsWindow
        Section("Show Download Progress") {
            Toggle("Live Activities", isOn: $surroundings.liveActivityEnabled)
            Toggle("PiP Progress", isOn: $window.opensByItself).disabled(!DownloadsWindow.isSupported)
        }
    }
}

/// Opens and closes the Picture in Picture window; only while there is something to show in it.
struct ProgressButton: View {
    @Environment(AppModel.self) private var model
    @Environment(MobileShell.self) private var shell

    var body: some View {
        let window = shell.phone.downloadsWindow
        if window.isOpen || !RunningDownloads(model.store).isEmpty {
            Button { window.isOpen ? window.close() : window.open() } label: { Image(systemName: window.isOpen ? "pip.exit" : "pip.enter") }
                .accessibilityLabel("Picture in Picture")
                .disabled(!DownloadsWindow.isSupported)
        }
    }
}

extension View {
    /// Pages that an engine shows (`AppModel.enginePage`) come up over this.
    func showsEnginePages() -> some View { modifier(EnginePages()) }
}

private struct EnginePages: ViewModifier {
    @Environment(AppModel.self) private var model
    func body(content: Content) -> some View {
        @Bindable var model = model
        content.sheet(item: $model.enginePage) { EnginePageView(shown: $0) }
    }
}
