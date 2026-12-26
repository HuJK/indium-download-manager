import DMCore
import SwiftUI

// The settings where there is room for two columns: on an iPad, and in the Mac's settings window.

/// What can be set, with every plug-in that has settings.
struct SettingsPageList: View {
    @Environment(AppModel.self) private var model
    @Binding var page: SettingsPage?

    var body: some View {
        List(selection: $page) {
            Section {
                Label("General", systemImage: "gearshape").tag(SettingsPage.general)
                Label("Firewall", systemImage: "flame").tag(SettingsPage.firewall)
                #if !STORE_BUILD
                Label("Sources", systemImage: "shippingbox").tag(SettingsPage.sources)
                #endif
                Label("Log", systemImage: "doc.text").tag(SettingsPage.log)
                Label("About", systemImage: "info.circle").tag(SettingsPage.about)
            }
            Section("Plug-ins") {
                ForEach(model.plugins.plugins.filter(\.hasSettingsPage)) { plugin in
                    Text(plugin.manifest.name).tag(SettingsPage.plugin(plugin.id))
                }
            }
        }
    }
}

struct SettingsPageView: View {
    @Environment(AppModel.self) private var model
    @Environment(PageState.self) private var pages
    let page: SettingsPage?
    @State private var resets = 0

    var body: some View {
        if case .plugin(let id) = page, let plugin = model.plugins.plugin(id) {
            PluginSettingsView(plugin: plugin, column: .init(draft: Binding(get: { pages.settingsDrafts[id] ?? [:] }, set: { pages.settingsDrafts[id] = $0.isEmpty ? nil : $0 }),
                                                             reset: { resets += 1 }))
                .id(resets)
        } else {
            NavigationStack {
                switch page {
                case .firewall: AppFirewallView()
                #if !STORE_BUILD
                case .sources: SourcesView()
                #endif
                case .log: AppLogView().navigationBarTitleDisplayMode(.inline)
                case .about:
                    Rows {
                        AboutRows()
                        NavigationLink("Open Source Licenses") { LicensesView() }
                    }
                    .navigationTitle("About")
                    .navigationBarTitleDisplayMode(.inline)
                default:
                    Rows {
                        DownloadSettings()
                        Section("Plug-ins") { PluginListSettings() }
                    }
                    .navigationTitle("General")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
    }
}
