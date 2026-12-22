import SwiftUI
import DMCore

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            DownloadsView()
                .tabItem { Label("下載", systemImage: "arrow.down.circle") }
                .tag(AppTab.downloads)
            PluginsView()
                .tabItem { Label("插件", systemImage: "puzzlepiece.extension") }
                .tag(AppTab.plugins)
            SettingsView()
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .banner(offset: 64)
        // While a plugin's screen is up, it shows the window itself (a sheet can't go under it).
        .newTaskSheet(active: model.runningPlugin == nil)
        .fullScreenCover(item: $model.runningPlugin) { plugin in
            PluginRunnerView(plugin: plugin)
                .environment(model)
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
        })) { request in
            NewTaskView(text: request.text, prepared: request.prepared, source: request.source, held: request.held,
                        proposal: request.proposal, title: request.title, single: request.single, onClose: request.onClose)
                .environment(model)
        }
    }
}
