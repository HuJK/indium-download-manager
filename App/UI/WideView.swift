import DMCore
import SwiftUI

/// The app where there is room for pages beside each other (docs/architecture-next.md, the interface on wide screens). They
/// are the same pages as in the tabs of `RootView`, and the model has where the user is: a window can get narrow and wide.
///
/// Not a `NavigationSplitView`: that makes one bar of the bars of all that is in a column, and here two pages are in one.
struct WideView: View {
    private enum Page: Hashable { case downloads(TaskFilter), plugins, settings }
    @Environment(AppModel.self) private var model
    @State private var width: CGFloat = 0
    @State private var hidesSidebar = false

    /// The page has two columns itself, and there is no room for a third (an iPad held upright): the sidebar goes, and comes
    /// over the page when it is called.
    private var isTight: Bool { width < 1000 && (model.selectedTab == .settings || model.selectedTab == .downloads && model.pickedTask != nil) }

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                if !hidesSidebar, !isTight {
                    sidebar
                    Divider().ignoresSafeArea()
                }
                Group {
                    switch model.selectedTab {
                    case .downloads: WideDownloads()
                    case .plugins: PluginsView()
                    case .settings: WideSettings()
                    }
                }
                .environment(\.showSidebar, hidesSidebar ? { set(hidden: false) } : nil)
            }
            if !hidesSidebar, isTight {
                Color.black.opacity(0.2).ignoresSafeArea()
                    .onTapGesture { set(hidden: true) }
                    .accessibilityHidden(true)
                sidebar.transition(.move(edge: .leading))
            }
        }
        .background { GeometryReader { size in Color.clear.onChange(of: size.size.width, initial: true) { width = $1 } } }
        .onChange(of: isTight, initial: true) { set(hidden: isTight) }
    }

    private func set(hidden: Bool) { withAnimation(.snappy(duration: 0.25)) { hidesSidebar = hidden } }

    private var sidebar: some View {
        NavigationStack {
            List(selection: Binding(get: { page }, set: { if let page = $0 { open(page) } })) {
                Section("Downloads") {
                    ForEach(TaskFilter.allCases, id: \.self) { filter in
                        row(filter.title, filter.icon, .downloads(filter), count: model.store.tasks.count { filter.has($0) })
                    }
                }
                Section {
                    row("Plug-ins", "puzzlepiece.extension", .plugins)
                    row("Settings", "gearshape", .settings)
                }
            }
            .listStyle(.sidebar)
            .toolbar {
                ToolbarItem(placement: .primaryAction) { Button("Sidebar", systemImage: "sidebar.leading") { set(hidden: true) } }
            }
        }
        .frame(width: 240)
    }

    /// Without the cards that a list has outside of the system's own sidebar.
    private func row(_ title: LocalizedStringKey, _ icon: String, _ page: Page, count: Int = 0) -> some View {
        Label(title, systemImage: icon)
            .badge(count) // before the background: it would undo it
            .tag(page)
            .listRowSeparator(.hidden)
            .listRowBackground(RoundedRectangle(cornerRadius: 14).fill(page == self.page ? Color(.systemFill) : .clear))
    }

    private var page: Page? {
        switch model.selectedTab {
        case .downloads: .downloads(model.taskFilter)
        case .plugins: .plugins
        case .settings: .settings
        }
    }

    private func open(_ page: Page) {
        switch page {
        case .downloads(let filter):
            model.selectedTab = .downloads
            model.taskFilter = filter
        case .plugins: model.selectedTab = .plugins
        case .settings: model.selectedTab = .settings
        }
        if isTight { set(hidden: true) }
    }
}

extension EnvironmentValues {
    /// Brings the sidebar of `WideView` back; nil while it is there, and where there is none.
    @Entry var showSidebar: (() -> Void)?
}

extension View {
    /// The button for the sidebar, in the bar of the page that is beside it.
    func sidebarButton() -> some View { modifier(SidebarButton()) }
}

private struct SidebarButton: ViewModifier {
    @Environment(\.showSidebar) private var show

    func body(content: Content) -> some View {
        content.toolbar {
            if let show { ToolbarItem(placement: .topBarLeading) { Button("Sidebar", systemImage: "sidebar.leading", action: show) } }
        }
    }
}

/// Which tasks the list has. Every task is in one of the last three.
enum TaskFilter: CaseIterable {
    case all, unfinished, waiting, done

    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .unfinished: "Downloading"
        case .waiting: "Needs You"
        case .done: "Done"
        }
    }

    var icon: String {
        switch self {
        case .all: "tray.full"
        case .unfinished: "arrow.down.circle"
        case .waiting: "exclamationmark.circle"
        case .done: "checkmark.circle"
        }
    }

    func has(_ task: DownloadTask) -> Bool {
        switch task.state {
        case .queued, .downloading, .paused, .needsForeground: self == .all || self == .unfinished
        case .needsUser, .failed: self == .all || self == .waiting
        case .seeding, .completed: self == .all || self == .done
        }
    }
}

extension AppModel {
    /// The task beside the list.
    var pickedTask: UUID? {
        guard case .task(let id)? = downloadsPath.first, store.task(id) != nil else { return nil }
        return id
    }
}

/// The list, and the task that is picked in it on the right.
private struct WideDownloads: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let picked = model.pickedTask
        HStack(spacing: 0) {
            NavigationStack {
                DownloadsList(tasks: model.store.tasks.filter(model.taskFilter.has),
                              selection: Binding(get: { picked }, set: { model.downloadsPath = $0.map { [.task($0)] } ?? [] }))
                    .navigationTitle(model.taskFilter.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .sidebarButton()
            }
            if let picked {
                Divider().ignoresSafeArea()
                NavigationStack(path: Binding(get: { Array(model.downloadsPath.dropFirst()) }, set: { model.downloadsPath = [.task(picked)] + $0 })) {
                    TaskDetailView(taskID: picked)
                        .downloadPages()
                        .toolbar {
                            // Not beside the button to share, which only some tasks have: it is always in the same place.
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Hide Details", systemImage: "sidebar.trailing") { withAnimation(.snappy(duration: 0.25)) { model.downloadsPath = [] } }
                            }
                        }
                }
                .id(picked)
                .frame(width: 360)
            }
        }
    }
}

/// What can be set on the left, with every plug-in that has settings; the page of it on the right.
private struct WideSettings: View {
    private enum Page: Hashable { case general, firewall, sources, log, about, plugin(String) }
    @Environment(AppModel.self) private var model
    @State private var page: Page? = .general
    @State private var resets = 0

    var body: some View {
        HStack(spacing: 0) {
            categories.frame(width: 280)
            Divider().ignoresSafeArea()
            content.id(page)
        }
        #if !STORE_BUILD
        .addsSource()
        .onChange(of: model.addingSource?.id, initial: true) { if model.addingSource != nil { page = .sources } }
        #endif
    }

    private var categories: some View {
        NavigationStack {
            List(selection: $page) {
                Section {
                    Label("General", systemImage: "gearshape").tag(Page.general)
                    Label("Firewall", systemImage: "flame").tag(Page.firewall)
                    #if !STORE_BUILD
                    Label("Sources", systemImage: "shippingbox").tag(Page.sources)
                    #endif
                    Label("Log", systemImage: "doc.text").tag(Page.log)
                    Label("About", systemImage: "info.circle").tag(Page.about)
                }
                Section("Plug-ins") {
                    ForEach(model.plugins.plugins.filter(\.hasSettingsPage)) { plugin in
                        Text(plugin.manifest.name).tag(Page.plugin(plugin.id))
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .sidebarButton()
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .plugin(let id) = page, let plugin = model.plugins.plugin(id) {
            PluginSettingsView(plugin: plugin, column: .init(draft: Binding(get: { model.settingsDrafts[id] ?? [:] }, set: { model.settingsDrafts[id] = $0.isEmpty ? nil : $0 }),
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
                    List {
                        AboutRows()
                        NavigationLink("Open Source Licenses") { LicensesView() }
                    }
                    .navigationTitle("About")
                    .navigationBarTitleDisplayMode(.inline)
                default:
                    List {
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
