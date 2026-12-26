import DMCore
import SwiftUI

/// The settings: what can be set on the left, the page of it on the right.
struct SettingsWindow: View {
    @Environment(DesktopShell.self) private var shell

    var body: some View {
        @Bindable var shell = shell
        NavigationSplitView {
            SettingsPageList(page: $shell.settingsPage)
                .navigationSplitViewColumnWidth(220)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            SettingsPageView(page: shell.settingsPage).id(shell.settingsPage)
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 480, idealHeight: 560)
        #if !STORE_BUILD
        .addsSource()
        #endif
    }
}
