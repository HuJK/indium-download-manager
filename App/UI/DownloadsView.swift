import SwiftUI
import DMCore

/// What a row in the download list opens.
enum DownloadRoute: Hashable {
    case task(UUID)
    case group(UUID)
}

struct DownloadsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            Group {
                if model.store.tasks.isEmpty {
                    ContentUnavailableView {
                        Label("沒有下載", systemImage: "arrow.down.circle")
                    } description: {
                        Text("按右上角的 + 貼上連結，或到「插件」打開瀏覽器下載。")
                    }
                } else {
                    List {
                        ForEach(model.store.listItems) { item in
                            switch item {
                            case .task(let task):
                                NavigationLink(value: DownloadRoute.task(task.id)) { TaskRow(task: task) }
                                    .taskActions(task)
                            case .group(let group, let tasks):
                                NavigationLink(value: DownloadRoute.group(group.id)) {
                                    GroupRow(group: group, tasks: tasks)
                                }
                                .groupActions(group, totals: TaskTotals(tasks))
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("下載")
            .navigationDestination(for: DownloadRoute.self) { route in
                switch route {
                case .task(let id): TaskDetailView(taskID: id)
                case .group(let id): GroupDetailView(groupID: id)
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { model.newTask = NewTaskRequest() } label: { Image(systemName: "plus") }
                        .accessibilityLabel("新增下載")
                }
            }

        }
    }
}

/// Swipe actions and the long-press menu of a task row.
private struct TaskActions: ViewModifier {
    @Environment(AppModel.self) private var model
    let task: DownloadTask

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { model.delete(task.id, deleteFiles: false) } label: {
                    Label("移除", systemImage: "trash")
                }
                pauseResumeButton
            }
            .contextMenu {
                pauseResumeButton
                if let url = task.openURL(in: model.layout) {
                    ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
                }
                // A file of a folder task: only it goes, the task stays.
                Button(role: .destructive) { model.delete(task.id, deleteFiles: false) } label: {
                    Label(task.groupID == nil ? "移除任務（保留檔案）" : "從任務移除（保留檔案）", systemImage: "minus.circle")
                }
                Button(role: .destructive) { model.delete(task.id, deleteFiles: true) } label: {
                    Label(task.groupID == nil ? "移除任務和檔案" : "從任務移除並刪除檔案", systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private var pauseResumeButton: some View {
        if task.state == .seeding {
            Button { model.stopSeeding(task.id) } label: { Label("停止做種", systemImage: "stop") }
                .tint(.orange)
        } else if task.isActive {
            Button { model.pause(task.id) } label: { Label("暫停", systemImage: "pause") }
                .tint(.orange)
        } else if [.paused, .failed, .needsForeground].contains(task.state) {
            Button { model.resume(task.id) } label: { Label("繼續", systemImage: "play") }
                .tint(.green)
        }
    }
}

/// Swipe actions and the long-press menu of a folder task's row: they apply to every file in it.
private struct GroupActions: ViewModifier {
    @Environment(AppModel.self) private var model
    let group: TaskGroup
    let totals: TaskTotals

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { model.deleteGroup(group.id, deleteFiles: false) } label: {
                    Label("移除", systemImage: "trash")
                }
                pauseResumeButton
            }
            .contextMenu {
                pauseResumeButton
                if let url = group.openURL(in: model.layout) {
                    ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
                }
                Button(role: .destructive) { model.deleteGroup(group.id, deleteFiles: false) } label: {
                    Label("移除任務（保留檔案）", systemImage: "minus.circle")
                }
                Button(role: .destructive) { model.deleteGroup(group.id, deleteFiles: true) } label: {
                    Label("移除任務和檔案", systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private var pauseResumeButton: some View {
        if [.queued, .downloading].contains(totals.state) {
            Button { model.pauseGroup(group.id) } label: { Label("全部暫停", systemImage: "pause") }
                .tint(.orange)
        } else if [.paused, .failed, .needsForeground].contains(totals.state) {
            Button { model.resumeGroup(group.id) } label: { Label("全部繼續", systemImage: "play") }
                .tint(.green)
        }
    }
}

extension View {
    func taskActions(_ task: DownloadTask) -> some View { modifier(TaskActions(task: task)) }

    func groupActions(_ group: TaskGroup, totals: TaskTotals) -> some View {
        modifier(GroupActions(group: group, totals: totals))
    }
}

extension DownloadTask {
    /// The finished file (file task) or folder (folder task), if it exists on disk.
    func openURL(in layout: StorageLayout) -> URL? {
        let url: URL?
        if kind == .folder, let folder = folderName, groupID == nil {
            url = layout.directory(directory).appendingPathComponent(folder)
        } else {
            url = entries.first?.savedPath.map { layout.downloadsRoot.appendingPathComponent($0) }
        }
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}

extension TaskGroup {
    /// The group's folder, if it exists on disk.
    func openURL(in layout: StorageLayout) -> URL? {
        guard let url = layout.folder(named: folderName, in: directory), FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }
}
