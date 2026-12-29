import SwiftUI
import DMCore
import UniformTypeIdentifiers

struct DownloadsView: View {
    @Environment(AppModel.self) private var model
    @Environment(MobileShell.self) private var shell

    var body: some View {
        @Bindable var shell = shell
        NavigationStack(path: $shell.downloadsPath) {
            DownloadsList(tasks: model.store.tasks)
                .navigationTitle("Downloads")
                .downloadPages()
        }
    }
}

/// The tasks, and the buttons above them. With a `selection` a row is picked, and its task shown beside the list (WideView);
/// without one it opens the task's page.
struct DownloadsList: View {
    @Environment(AppModel.self) private var model
    @Environment(Overlay.self) private var overlay
    let tasks: [DownloadTask]
    var selection: Binding<UUID?>?
    @State private var picksFile = false
    @State private var deletion: Deletion?

    var body: some View {
        Group {
            if tasks.isEmpty {
                ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle")
            } else {
                list.listStyle(.plain).asks($deletion)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { ProgressButton() }
            // Only while some engine takes files.
            if !model.fileEndings.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button { picksFile = true } label: { Image(systemName: "document.badge.plus") }
                        .accessibilityLabel("Open File")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { overlay.newTask = NewTaskRequest() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New Download")
            }
        }
        .fileImporter(isPresented: $picksFile, allowedContentTypes: model.fileEndings.compactMap { UTType(filenameExtension: $0) }) { result in
            switch result {
            case .success(let url): model.openFile(url)
            case .failure(let error): model.showBanner(error.localizedDescription)
            }
        }
    }

    @ViewBuilder
    private var list: some View {
        if let selection {
            List(selection: selection) {
                ForEach(tasks) { TaskRow(task: $0).modifier(TaskActions(task: $0, deletion: $deletion)) }
            }
        } else {
            List {
                ForEach(tasks) { task in
                    NavigationLink(value: DownloadRoute.task(task.id)) { TaskRow(task: task) }
                        .modifier(TaskActions(task: task, deletion: $deletion))
                }
            }
        }
    }
}

/// Swipe actions and the long-press menu of a task row: what deletes comes from the trailing edge, the rest from the leading one.
private struct TaskActions: ViewModifier {
    @Environment(AppModel.self) private var model
    let task: DownloadTask
    @Binding var deletion: Deletion?

    func body(content: Content) -> some View {
        let url = task.openURL(in: model.layout)
        content
            .swipeActions(edge: .leading) {
                Group {
                    pauseResumeButton
                    if let url { FileActions(url: url) }
                }
                .labelStyle(.iconOnly)
            }
            // Not `role: .destructive`: the row would go before the user confirmed.
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Group {
                    removeButton(withFiles: true).tint(.red)
                    removeButton(withFiles: false).tint(.orange)
                }
                .labelStyle(.iconOnly)
            }
            .contextMenu {
                pauseResumeButton
                if let url { FileActions(url: url) }
                removeButton(withFiles: false, role: .destructive)
                removeButton(withFiles: true, role: .destructive)
            }
    }

    private func removeButton(withFiles: Bool, role: ButtonRole? = nil) -> some View {
        let title = withFiles ? L("Remove Task and Files") : L("Remove Task (Keep Files)")
        return Button(role: role) {
            deletion = Deletion(title: L("Remove \"\(task.title)\"?"), button: title) { model.delete(task.id, deleteFiles: withFiles) }
        } label: { Label(title, systemImage: withFiles ? "trash" : "minus.circle") }
            // Where only the icon is shown, it would be read as "Delete".
            .accessibilityLabel(title)
    }

    @ViewBuilder
    private var pauseResumeButton: some View {
        if task.state == .seeding {
            Button { model.coordinator.stopSeeding(task.id) } label: { Label("Stop Seeding", systemImage: "stop") }
                .tint(.orange)
        } else if task.isActive {
            Button { model.pause(task.id) } label: { Label("Pause", systemImage: "pause") }
                .tint(.orange)
        } else if [.paused, .failed, .needsForeground].contains(task.state) {
            Button { model.resume(task.id) } label: { Label("Resume", systemImage: "play") }
                .tint(.green)
        }
    }
}
