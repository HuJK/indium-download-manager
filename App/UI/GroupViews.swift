import SwiftUI
import DMCore

/// A folder task whose files are on engines of their own (a `TaskGroup` in the code): one row of the
/// download list, like any other folder task. The user only knows tasks (plan section 0).
struct GroupRow: View {
    @Environment(AppModel.self) private var model
    let group: TaskGroup
    let tasks: [DownloadTask]

    var body: some View {
        let totals = TaskTotals(tasks)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.title2)
                .foregroundStyle(.blue)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(group.title)
                        .font(.body)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    if let engine = totals.commonEngine {
                        EngineBadge(engine: engine, state: totals.state)
                    } else {
                        Text("多種引擎")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .foregroundStyle(.secondary)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }
                if totals.state != .completed {
                    if let fraction = totals.fractionCompleted {
                        ProgressView(value: fraction)
                    } else if totals.state == .downloading {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                HStack(spacing: 6) {
                    Text(totals.state.label).foregroundStyle(totals.state.color)
                    Text("·").foregroundStyle(.tertiary)
                    Text(sizeText(totals))
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(totals.taskCount) 個檔案")
                    let failed = tasks.filter { $0.state == .failed }.count
                    if failed > 0 {
                        Text("·").foregroundStyle(.tertiary)
                        Text("\(failed) 個失敗").foregroundStyle(.red)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let rate = model.rateText(tasks) {
                    Text(rate).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func sizeText(_ totals: TaskTotals) -> String {
        let received = Bytes.string(totals.receivedBytes)
        guard let total = totals.expectedBytes else { return received }
        if totals.state == .completed { return Bytes.string(total) }
        return "\(received) / \(Bytes.string(total))"
    }
}

/// Such a folder task's page: its files, with actions for all of them.
struct GroupDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let groupID: UUID
    @State private var title = ""

    var body: some View {
        if let group = model.store.group(groupID) {
            let tasks = model.store.tasks(inGroup: groupID)
            let totals = TaskTotals(tasks)
            List {
                Section {
                    LabeledContent("狀態", value: totals.state.label)
                    if let rate = model.rateText(tasks) { LabeledContent("速度", value: rate) }
                    LabeledContent("類型", value: "資料夾")
                    LabeledContent("檔案", value: "\(totals.taskCount) 個")
                    LabeledContent("資料夾", value: group.folderName)
                    if let plugin = group.source.pluginID {
                        LabeledContent("來源插件", value: model.plugins.plugin(plugin)?.manifest.name ?? plugin)
                    }
                    if let origin = group.source.originURL {
                        LabeledContent("來源網址") { Text(origin.absoluteString).lineLimit(2).textSelection(.enabled) }
                    }
                    LabeledContent("建立時間", value: group.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                Section {
                    LabeledContent("任務名稱") {
                        TextField("任務名稱", text: $title).multilineTextAlignment(.trailing).onSubmit(rename)
                    }
                } header: {
                    Text("任務")
                }
                Section("檔案") {
                    ForEach(tasks) { task in
                        NavigationLink(value: DownloadRoute.task(task.id)) { TaskRow(task: task) }
                            .taskActions(task)
                    }
                }
                if let url = group.openURL(in: model.layout) {
                    Section {
                        ShareLink(item: url) { Label("分享資料夾", systemImage: "square.and.arrow.up") }
                    }
                }
            }
            .onAppear { title = group.title }
            .onDisappear(perform: rename)
            .navigationTitle(group.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if [.queued, .downloading].contains(totals.state) {
                            Button { model.pauseGroup(groupID) } label: { Label("全部暫停", systemImage: "pause") }
                        }
                        if tasks.contains(where: { [.paused, .failed, .needsForeground].contains($0.state) }) {
                            Button { model.resumeGroup(groupID) } label: { Label("全部繼續", systemImage: "play") }
                        }
                        Button(role: .destructive) {
                            model.deleteGroup(groupID, deleteFiles: false)
                            dismiss()
                        } label: { Label("移除任務（保留檔案）", systemImage: "minus.circle") }
                        Button(role: .destructive) {
                            model.deleteGroup(groupID, deleteFiles: true)
                            dismiss()
                        } label: { Label("移除任務和檔案", systemImage: "trash") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("任務動作")
                }
            }
        } else {
            ContentUnavailableView("任務已移除", systemImage: "trash")
        }
    }

    private func rename() {
        guard let name = TaskPlacement(title: title).cleanTitle, name != model.store.group(groupID)?.title else { return }
        model.store.updateGroup(groupID) { $0.title = name }
    }
}
