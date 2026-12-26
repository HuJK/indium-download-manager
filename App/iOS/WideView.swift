import DMCore
import SwiftUI

/// The app where there is room for pages beside each other (docs/architecture-next.md, the interface on wide screens). They
/// are the same pages as in the tabs of `RootView`, and the model has where the user is: a window can get narrow and wide.
///
/// Not a `NavigationSplitView`: that makes one bar of the bars of all that is in a column, and here two pages are in one.
struct WideView: View {
    private enum Page: Hashable { case downloads(TaskFilter), plugins, settings }
    @Environment(AppModel.self) private var model
    @Environment(MobileShell.self) private var shell
    @State private var width: CGFloat = 0
    @State private var hidesSidebar = false

    /// The page has two columns itself, and there is no room for a third (an iPad held upright): the sidebar goes, and comes
    /// over the page when it is called.
    private var isTight: Bool { width < 1000 && (shell.selectedTab == .settings || shell.selectedTab == .downloads && shell.pickedTask != nil) }

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                if !hidesSidebar, !isTight {
                    sidebar
                    Divider().ignoresSafeArea()
                }
                Group {
                    switch shell.selectedTab {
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
                    row(L("Plug-ins"), "puzzlepiece.extension", .plugins)
                    row(L("Settings"), "gearshape", .settings)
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
    private func row(_ title: String, _ icon: String, _ page: Page, count: Int = 0) -> some View {
        Label(title, systemImage: icon)
            .badge(count) // before the background: it would undo it
            .tag(page)
            .listRowSeparator(.hidden)
            .listRowBackground(RoundedRectangle(cornerRadius: 14).fill(page == self.page ? Color(.systemFill) : .clear))
    }

    private var page: Page? {
        switch shell.selectedTab {
        case .downloads: .downloads(shell.taskFilter)
        case .plugins: .plugins
        case .settings: .settings
        }
    }

    private func open(_ page: Page) {
        switch page {
        case .downloads(let filter):
            shell.selectedTab = .downloads
            shell.taskFilter = filter
        case .plugins: shell.selectedTab = .plugins
        case .settings: shell.selectedTab = .settings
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

/// The list, and the task that is picked in it on the right.
private struct WideDownloads: View {
    @Environment(AppModel.self) private var model
    @Environment(MobileShell.self) private var shell

    var body: some View {
        let picked = shell.pickedTask
        HStack(spacing: 0) {
            NavigationStack {
                DownloadsList(tasks: model.store.tasks.filter(shell.taskFilter.has),
                              selection: Binding(get: { picked }, set: { shell.downloadsPath = $0.map { [.task($0)] } ?? [] }))
                    .navigationTitle(shell.taskFilter.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .sidebarButton()
            }
            if let picked {
                Divider().ignoresSafeArea()
                NavigationStack(path: Binding(get: { Array(shell.downloadsPath.dropFirst()) }, set: { shell.downloadsPath = [.task(picked)] + $0 })) {
                    TaskDetailView(taskID: picked)
                        .downloadPages()
                        .toolbar {
                            // Not beside the button to share, which only some tasks have: it is always in the same place.
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Hide Details", systemImage: "sidebar.trailing") { withAnimation(.snappy(duration: 0.25)) { shell.downloadsPath = [] } }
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
    @Environment(PageState.self) private var pages
    @State private var page: SettingsPage? = .general

    var body: some View {
        HStack(spacing: 0) {
            NavigationStack {
                SettingsPageList(page: $page)
                    .navigationTitle("Settings")
                    .navigationBarTitleDisplayMode(.inline)
                    .sidebarButton()
            }
            .frame(width: 280)
            Divider().ignoresSafeArea()
            SettingsPageView(page: page).id(page)
        }
        #if !STORE_BUILD
        .addsSource()
        .onChange(of: pages.addingSource?.id, initial: true) { if pages.addingSource != nil { page = .sources } }
        #endif
    }
}
