import DMCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The downloads, and the plug-ins: what there is on the left, the list in the middle, what there is to know of the picked
/// task on the right.
struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(DesktopShell.self) private var shell

    var body: some View {
        @Bindable var shell = shell
        NavigationSplitView {
            List(selection: Binding(get: { shell.page }, set: { if let page = $0 { shell.page = page } })) {
                Section("Downloads") {
                    ForEach(TaskFilter.allCases, id: \.self) { filter in
                        Label(filter.title, systemImage: filter.icon).badge(model.store.tasks.count { filter.has($0) }).tag(MainPage.downloads(filter))
                    }
                }
                Section {
                    Label("Plug-ins", systemImage: "puzzlepiece.extension").badge(model.markets.updates.count).tag(MainPage.plugins)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
        } detail: {
            switch shell.page {
            case .downloads(let filter): TaskList(filter: filter)
            case .plugins: PluginsView()
            }
        }
        .frame(minWidth: 720, minHeight: 420)
        .banner(offset: 20)
        .crashNotice()
        .newTaskSheet(active: true)
        .asks($shell.deletion)
        .quickLookPreview($shell.quickLook)
        // Links and files from anywhere.
        .dropDestination(for: URL.self) { urls, _ in take(urls) }
        .onPasteCommand(of: [.url, .text]) { paste($0) }
    }

    private func take(_ urls: [URL]) -> Bool {
        let files = urls.filter(\.isFileURL), links = urls.filter { !$0.isFileURL }
        files.forEach(model.openFile)
        if !links.isEmpty { ask(links.map(LinkText.text(of:)).joined(separator: "\n")) }
        return !urls.isEmpty
    }

    private func paste(_ items: [NSItemProvider]) {
        for item in items where item.canLoadObject(ofClass: String.self) {
            _ = item.loadObject(ofClass: String.self) { text, _ in
                Task { @MainActor in if let text, AppModel.parseLines(text).contains(where: { $0.url?.scheme != nil }) { ask(text) } }
            }
        }
    }

    private func ask(_ links: String) { shell.overlayInFront(for: nil).present(NewTaskRequest(subject: .links(links))) }
}

/// The tasks as a table, and the picked one beside it.
private struct TaskList: View {
    @Environment(AppModel.self) private var model
    @Environment(DesktopShell.self) private var shell
    let filter: TaskFilter
    /// Nil: newest first, as the core has them.
    @State private var order: [KeyPathComparator<DownloadTask>] = []
    @SceneStorage("columns") private var columns: TableColumnCustomization<DownloadTask>

    var body: some View {
        @Bindable var shell = shell
        let tasks = model.store.tasks.filter(filter.has), sorted = order.isEmpty ? tasks : tasks.sorted(using: order)
        Table(sorted, selection: $shell.picked, sortOrder: $order, columnCustomization: $columns) {
            TableColumn("Name", value: \.title) { NameCell(model: model, task: $0) }.width(min: 180, ideal: 260).customizationID("name").disabledCustomizationBehavior(.visibility)
            TableColumn("Status") { StatusCell(model: model, task: $0) }.width(min: 110, ideal: 170).customizationID("status")
            TableColumn("Size", value: \.shownBytes) { Text(Bytes.string($0.shownBytes)).monospacedDigit().foregroundStyle(.secondary) }
                .width(min: 70, ideal: 90).customizationID("size")
            TableColumn("Created", value: \.createdAt) { Text($0.createdAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary) }
                .width(min: 110, ideal: 140).customizationID("created")
            TableColumn("Engine") { EngineName(engine: $0.engine) }.width(min: 70, ideal: 110).customizationID("engine").defaultVisibility(.hidden)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if !ids.isEmpty { TaskCommands(model: model, shell: shell, tasks: ids) }
        } primaryAction: { ids in
            // Two clicks: the file, or what there is to know while there is none.
            let files = model.store.tasks.filter { ids.contains($0.id) }.compactMap { $0.openURL(in: model.layout) }
            if files.isEmpty { shell.showsDetails = true } else { TaskCommands.open(files) }
        }
        .onKeyPress(.space) {
            guard let file = shell.picked.compactMap({ model.store.task($0)?.openURL(in: model.layout) }).first else { return .ignored }
            shell.quickLook = shell.quickLook == nil ? file : nil
            return .handled
        }
        .overlay {
            if sorted.isEmpty { ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle") }
        }
        .navigationTitle(filter.title)
        .navigationSubtitle(model.rateText(tasks) ?? "")
        .toolbar { buttons }
        // Only beside a picked task: there is nothing to say of none, or of many.
        .inspector(isPresented: Binding(get: { shell.showsDetails && pickedOne != nil }, set: { if pickedOne != nil { shell.showsDetails = $0 } })) {
            if let pickedOne {
                NavigationStack { TaskDetailView(taskID: pickedOne).downloadPages() }.id(pickedOne)
                    .inspectorColumnWidth(min: 280, ideal: 330, max: 480)
            }
        }
    }

    @ToolbarContentBuilder
    private var buttons: some ToolbarContent {
        let picked = model.store.tasks.filter { shell.picked.contains($0.id) }
        ToolbarItemGroup(placement: .primaryAction) {
            let running = picked.filter { $0.isActive && $0.state != .seeding }
            if running.isEmpty {
                let stopped = picked.filter { [.paused, .failed, .needsForeground].contains($0.state) }
                Button("Resume", systemImage: "play") { stopped.forEach { model.resume($0.id) } }.disabled(stopped.isEmpty).help("Resume")
            } else {
                Button("Pause", systemImage: "pause") { running.forEach { model.pause($0.id) } }.help("Pause")
            }
            Button("New Download", systemImage: "plus") { shell.overlay.present(NewTaskRequest()) }.help("New Download")
        }
    }

    private var pickedOne: UUID? { shell.picked.count == 1 ? shell.picked.first.flatMap { model.store.task($0)?.id } : nil }
}

// The cells of a table get what they show: SwiftUI draws the cells of a row that was removed once more, without the
// environment, and one that looks something up there ends the app.

private struct NameCell: View {
    let model: AppModel
    let task: DownloadTask

    var body: some View {
        let url = task.openURL(in: model.layout)
        HStack(spacing: 6) {
            Image(nsImage: url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: kind)).resizable().frame(width: 18, height: 18)
            Text(task.title).lineLimit(1).truncationMode(.middle)
        }
        .help(task.title)
        // Dragged out, it is the file.
        .modifier(DragsFile(url: url))
    }

    private var kind: UTType {
        task.kind == .folder ? .folder : UTType(filenameExtension: (task.title as NSString).pathExtension) ?? .data
    }
}

private struct DragsFile: ViewModifier {
    let url: URL?
    func body(content: Content) -> some View {
        if let url { content.draggable(url) } else { content }
    }
}

private struct StatusCell: View {
    let model: AppModel
    let task: DownloadTask

    var body: some View {
        if task.state == .downloading, let done = task.fractionCompleted {
            HStack(spacing: 8) {
                ProgressView(value: done)
                Text(model.rateText([task]) ?? done.formatted(.percent.precision(.fractionLength(0)))).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
        } else {
            Text(task.state.label).foregroundStyle(task.state.color).lineLimit(1).help(task.trouble ?? "")
        }
    }
}

private struct EngineName: View {
    let engine: EngineRef
    var body: some View { Text(engine.displayName).foregroundStyle(.secondary).lineLimit(1) }
}

private extension DownloadTask {
    /// How large it is, or how much of it is there while nobody knows.
    var shownBytes: Int64 { expectedBytes ?? receivedBytes }
}
