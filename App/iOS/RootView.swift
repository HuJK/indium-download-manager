import SwiftUI
import DMCore

struct RootView: View {
    @Environment(MobileShell.self) private var shell
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var height

    /// Room for pages beside each other: an iPad, unless its window is narrow. No iPhone on its side.
    private var isWide: Bool { width == .regular && height == .regular }

    var body: some View {
        @Bindable var shell = shell
        // What is open over the pages stays when the window gets narrow or wide.
        ZStack { if isWide { WideView() } else { tabs } }
        .banner(offset: isWide ? 24 : 64)
        .crashNotice()
        // While a plugin's screen is up, it shows the window itself (a sheet can't go under it).
        .newTaskSheet(active: shell.runningPlugin == nil)
        .fullScreenCover(item: $shell.runningPlugin) { plugin in
            PluginRunnerView(plugin: plugin)
        }
    }

    private var tabs: some View {
        @Bindable var shell = shell
        return TabView(selection: $shell.selectedTab) {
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
