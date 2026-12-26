import SwiftUI
import DMCore

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var height

    /// Room for pages beside each other: an iPad, unless its window is narrow. No iPhone on its side.
    private var isWide: Bool { width == .regular && height == .regular }

    var body: some View {
        @Bindable var model = model
        // What is open over the pages stays when the window gets narrow or wide.
        ZStack { if isWide { WideView() } else { tabs } }
        .banner(offset: isWide ? 24 : 64)
        .crashNotice()
        // While a plugin's screen is up, it shows the window itself (a sheet can't go under it).
        .newTaskSheet(active: model.runningPlugin == nil)
        .fullScreenCover(item: $model.runningPlugin) { plugin in
            PluginRunnerView(plugin: plugin)
                .environment(model)
        }
    }

    private var tabs: some View {
        @Bindable var model = model
        return TabView(selection: $model.selectedTab) {
            DownloadsView()
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                .tag(AppTab.downloads)
            PluginsView()
                .tabItem { Label("Plug-ins", systemImage: "puzzlepiece.extension") }
                .tag(AppTab.plugins)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
    }
}

extension View {
    /// The app's short messages at the bottom.
    func banner(offset: CGFloat) -> some View { modifier(BannerOverlay(offset: offset)) }

    /// The new-task window, when `AppModel.newTask` asks for it and this view is the one on top; in
    /// the full build, a side-loaded userscript's install window too (`AppModel.userscriptInstall`).
    func newTaskSheet(active: Bool) -> some View {
        #if STORE_BUILD
        modifier(NewTaskSheet(active: active))
        #else
        modifier(NewTaskSheet(active: active)).modifier(UserscriptInstallSheet(active: active))
        #endif
    }
}

private struct BannerOverlay: ViewModifier {
    @Environment(AppModel.self) private var model
    let offset: CGFloat

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let banner = model.banner {
                    Text(banner)
                        .font(.callout)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .contentShape(Capsule())
                        .onTapGesture { if model.bannerTappable { model.tapBanner() } }
                        .accessibilityAddTraits(model.bannerTappable ? .isButton : [])
                        .padding(.bottom, offset)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: model.banner)
    }
}

#if !STORE_BUILD
private struct UserscriptInstallSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    let active: Bool

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { active ? model.userscriptInstall : nil }, set: { model.userscriptInstall = $0 })) { request in
            UserscriptInstallView(request: request)
                .environment(model)
        }
    }
}
#endif

private struct NewTaskSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    let active: Bool

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { active ? model.newTask : nil }, set: { value in
            if let value { model.newTask = value } else { model.newTaskClosed() }
        }), onDismiss: { model.openQueuedNewTask() }) { request in
            NewTaskView(request, model: model)
                .id(request.id)
                .environment(model)
        }
    }
}
