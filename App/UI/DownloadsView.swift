import SwiftUI
import DMCore
import UniformTypeIdentifiers

/// What a row in the download list opens.
enum DownloadRoute: Hashable {
    case task(UUID)
    /// A folder in its files.
    case folder(UUID, String)
}

struct DownloadsView: View {
    @Environment(AppModel.self) private var model
    @State private var picksFile = false
    @State private var deletion: Deletion?

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.downloadsPath) {
            Group {
                if model.store.tasks.isEmpty {
                    ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle")
                } else {
                    List {
                        ForEach(model.store.tasks) { task in
                            NavigationLink(value: DownloadRoute.task(task.id)) { TaskRow(task: task) }
                                .modifier(TaskActions(task: task, deletion: $deletion))
                        }
                    }
                    .listStyle(.plain)
                    .asks($deletion)
                }
            }
            .navigationTitle("Downloads")
            .navigationDestination(for: DownloadRoute.self) { route in
                switch route {
                case .task(let id): TaskDetailView(taskID: id)
                case .folder(let id, let folder): FileFolderView(owner: id, folder: folder)
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) { DownloadsWindowButton() }
                // Only while some engine takes files.
                if !model.fileEndings.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button { picksFile = true } label: { Image(systemName: "document.badge.plus") }
                            .accessibilityLabel("Open File")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { model.newTask = NewTaskRequest() } label: { Image(systemName: "plus") }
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
    }
}

/// Opens and closes the Picture in Picture window; only while there is something to show in it.
private struct DownloadsWindowButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let window = model.downloadsWindow
        if window.isOpen || !RunningDownloads(model.store).isEmpty {
            Button { window.isOpen ? window.close() : window.open() } label: { Image(systemName: window.isOpen ? "pip.exit" : "pip.enter") }
                .accessibilityLabel("Picture in Picture")
                .disabled(!DownloadsWindow.isSupported)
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
            Button { model.stopSeeding(task.id) } label: { Label("Stop Seeding", systemImage: "stop") }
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

extension DownloadTask {
    /// The finished file (file task) or folder (folder task), if it exists on disk.
    func openURL(in layout: StorageLayout) -> URL? {
        let url: URL?
        if kind == .folder, let folder = folderName {
            url = layout.directory(directory, in: outside).appendingPathComponent(folder)
        } else {
            url = entries.first?.savedPath.map { layout.root(outside).appendingPathComponent($0) }
        }
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}
