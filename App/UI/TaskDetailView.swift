import SwiftUI
import DMCore

struct TaskDetailView: View {
    @Environment(AppModel.self) private var model
    let taskID: UUID
    @State private var login: LoginRequest?

    var body: some View {
        if let task = model.store.task(taskID) {
            List {
                // The sign-in expired (plan section 1.7): log in again and the task goes on by itself.
                if let account = task.needsLogin,
                   let plugin = model.plugins.plugin(task.engine.id) ?? task.source.pluginID.flatMap(model.plugins.plugin) {
                    Section {
                        Button {
                            login = model.loginRequest(plugin, account: account.isEmpty ? nil : account)
                        } label: {
                            Label("登入「\(plugin.manifest.account(account)?.title ?? plugin.manifest.name)」", systemImage: "person.crop.circle.badge.exclamationmark")
                        }
                        .disabled(plugin.manifest.account(account) == nil)
                    } footer: {
                        Text(plugin.manifest.account(account) == nil ? "插件沒有宣告登入的網站，請到插件的畫面登入後再按繼續。"
                             : "登入完成後任務自動繼續。")
                    }
                }
                Section {
                    LabeledContent("狀態", value: task.state.label)
                    if let rate = model.rateText([task]) { LabeledContent("速度", value: rate) }
                    LabeledContent("引擎") { EngineBadge(engine: task.engine, state: task.state) }
                    LabeledContent("類型", value: task.kind.label)
                    if let group = task.groupID.flatMap({ model.store.group($0) }) {
                        LabeledContent("所屬任務", value: group.title)
                    }
                    if let plugin = task.source.pluginID {
                        LabeledContent("來源插件", value: model.plugins.plugin(plugin)?.manifest.name ?? plugin)
                    }
                    if let origin = task.source.originURL {
                        LabeledContent("來源網址") { Text(origin.absoluteString).lineLimit(2).textSelection(.enabled) }
                    }
                    LabeledContent("建立時間", value: task.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                if task.engine.id == EngineRef.recorder.id { RecordingSection(task: task) }
                TaskPlacementSection(task: task)
                // A daemon's handle (plan section 7): it adds files without asking; the user can take it back.
                if let manager = task.managedBy {
                    Section {
                        LabeledContent("管理", value: "由「\(model.plugins.plugin(manager)?.manifest.name ?? manager)」管理")
                        Button("收回管理權", role: .destructive) { model.releaseHandle(of: task.id) }
                    } footer: {
                        Text("插件可以往這個任務加新檔案、暫停和繼續。收回後任務留著，插件不能再動它。")
                    }
                }
                #if HAS_BITTORRENT
                if task.engine.id == EngineRef.libtorrent.id, let torrents = model.torrentEngine {
                    TorrentSection(task: task, engine: torrents)
                }
                #endif
                // The options and actions the task's engine declares (plan section 6); changes go to
                // the engine as an update, and are kept for its next start.
                if let plugin = model.plugins.plugin(task.engine.id) {
                    PluginFieldsSection(fields: plugin.manifest.fields(.taskOptions),
                                        values: task.descriptor?.options ?? [:]) { field, value in
                        model.coordinator.update(task.id, .options([field.name: value]))
                    }
                }
                Section("檔案") {
                    ForEach(task.entries) { entry in
                        EntryRow(entry: entry)
                    }
                }
                if let url = task.openURL(in: model.layout) {
                    Section {
                        ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
                    }
                }
            }
            .navigationTitle(task.title)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $login) { LoginView(request: $0).environment(model) }
        } else {
            ContentUnavailableView("任務已移除", systemImage: "trash")
        }
    }
}

private struct EntryRow: View {
    let entry: TaskEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(displayName).lineLimit(2)
            if entry.state != .completed, let total = entry.expectedBytes, total > 0 {
                ProgressView(value: min(1, Double(entry.receivedBytes) / Double(total)))
            }
            HStack {
                Text(entry.state.label).foregroundStyle(entry.state.color)
                Text(Bytes.string(entry.receivedBytes))
                if let error = entry.error { Text(error).foregroundStyle(.red).lineLimit(1) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var displayName: String {
        let name = entry.name.isEmpty ? (entry.request.url.lastPathComponent) : entry.name
        return entry.path.isEmpty ? name : "\(entry.path)/\(name)"
    }
}

/// The new-task window's two fixed fields, on the task's page (plan section 7): the title any time;
/// the file's name and folder until the file is placed.
private struct TaskPlacementSection: View {
    @Environment(AppModel.self) private var model
    let task: DownloadTask
    @State private var title = ""
    @State private var name = ""
    @State private var directory: String?
    @State private var loaded = false
    @State private var failure: String?

    var body: some View {
        Section {
            LabeledContent("任務名稱") {
                TextField("任務名稱", text: $title).multilineTextAlignment(.trailing).onSubmit(save)
            }
            if task.canMove {
                LabeledContent("檔名") {
                    TextField("檔名", text: $name).multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit(save)
                }
                NavigationLink {
                    DocumentsFolderPicker(root: model.layout.downloadsRoot, owned: model.store.ownedFolders, selection: Binding(
                        get: { directory }, set: { directory = $0; save() }))
                } label: {
                    LabeledContent("下載位置", value: directory.map { "Indium › " + $0.replacingOccurrences(of: "/", with: " › ") } ?? "Indium")
                }
            }
        } header: {
            Text("任務")
        } footer: {
            if let failure {
                Text(failure).foregroundStyle(.red)
            } else {
                Text(task.canMove ? "檔案還沒存好之前，可以改檔名和存放的資料夾。" : "檔案已經存好（或任務是資料夾），只能改名稱。")
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            title = task.title
            name = task.finalName
            directory = task.directory
        }
        .onDisappear(perform: save)
    }

    private func save() {
        let changedTitle = title != task.title
        let changedName = task.canMove && name != task.finalName
        let changedFolder = task.canMove && directory != task.directory
        guard changedTitle || changedName || changedFolder else { return }
        do {
            try model.coordinator.edit(task.id, TaskPlacement(title: changedTitle ? title : nil, name: changedName ? name : nil,
                                                              directory: task.canMove ? directory : task.directory))
            failure = nil
        } catch {
            failure = error.localizedDescription
            directory = task.directory
        }
    }
}
