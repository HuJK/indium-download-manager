import SwiftUI
import DMCore

struct TaskDetailView: View {
    @Environment(AppModel.self) private var model
    let taskID: UUID
    @State private var login: LoginRequest?
    @State private var editMode = EditMode.inactive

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
                            Label("Sign In to \"\(plugin.manifest.account(account)?.title ?? plugin.manifest.name)\"", systemImage: "person.crop.circle.badge.exclamationmark")
                        }
                        .disabled(plugin.manifest.account(account) == nil)
                    } footer: {
                        if plugin.manifest.account(account) == nil {
                            Text("The plug-in doesn't declare a sign-in site. Sign in from the plug-in's own screen, then tap Resume.")
                        }
                    }
                }
                // What its program asks (`indium.prompt`); shown by itself while this page is open.
                if let prompt = task.prompts?.first {
                    Section {
                        Button { model.pluginService.desk.present(task.id) } label: {
                            Label(prompt.title, systemImage: "questionmark.bubble")
                        }
                    } header: {
                        Text("Needs You")
                    } footer: {
                        Text([prompt.message, model.asker(of: prompt)].compactMap { $0 }.joined(separator: "\n"))
                    }
                }
                TaskProgressSection(task: task)
                FileListSection(owner: task.id, editMode: $editMode)
                Section("Details") {
                    ForEach(model.facts(of: task), id: \.title) { LabeledContent($0.title, value: $0.value) }
                    LabeledContent("Engine") { EngineBadge(engine: task.engine) }
                    LabeledContent("Type", value: task.kind.label)
                    if let plugin = task.source.pluginID {
                        LabeledContent("From Plug-in", value: model.plugins.plugin(plugin)?.manifest.name ?? plugin)
                    }
                    if let origin = task.source.originURL {
                        LabeledContent("From Address") { Text(LinkText.text(of: origin)).lineLimit(2).textSelection(.enabled) }
                    }
                    LabeledContent("Created", value: task.createdAt.formatted(date: .abbreviated, time: .shortened))
                    ForEach(model.links(of: task), id: \.title) { link in ShareLink(item: link.link) { Label(L("Share \(link.title)"), systemImage: "link") } }
                    if task.canMove { TaskFolderRow(task: task) }
                }
                // A daemon's handle (plan section 7): it adds files without asking; the user can take it back.
                if let manager = task.managedBy {
                    Section {
                        LabeledContent("Control", value: L("Managed by \"\(model.plugins.plugin(manager)?.manifest.name ?? manager)\""))
                        Button("Take Back Control", role: .destructive) { model.releaseHandle(of: task.id) }
                    } footer: {
                        Text("If you take back control, the task stays and the plug-in can't touch it any more.")
                    }
                }
                let children = model.store.subtasks(of: task.id)
                if !children.isEmpty {
                    Section {
                        ForEach(children) { SubtaskRow(task: $0) }
                    } header: {
                        Text("Subtasks")
                    }
                }
            }
            .environment(\.editMode, $editMode)
            // The title's own menu renames the task.
            .navigationTitle(Binding(get: { model.store.task(taskID)?.title ?? "" }, set: { try? model.coordinator.edit(taskID, TaskPlacement(title: $0, directory: task.directory, outside: task.outside)) }))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let url = task.openURL(in: model.layout) {
                    ToolbarItem(placement: .primaryAction) { ShareLink(item: url) }
                }
            }
            .signsIn($login)
            .onAppear { model.pluginService.desk.viewed = taskID }
            .onDisappear { if model.pluginService.desk.viewed == taskID { model.pluginService.desk.viewed = nil } }
        } else {
            ContentUnavailableView("Task Removed", systemImage: "trash")
        }
    }
}

private struct SubtaskRow: View {
    @Environment(AppModel.self) private var model
    let task: DownloadTask

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(task.title).lineLimit(2)
                Spacer()
                EngineBadge(engine: task.engine)
            }
            if task.state != .completed, let done = task.fractionCompleted { ProgressView(value: done) }
            HStack {
                Text(model.stateText(of: task)).foregroundStyle(task.state.color)
                Text(model.amountText(of: task))
                if let error = task.entries.lazy.compactMap(\.error).first { Text(error).foregroundStyle(.red).lineLimit(1) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// Where the file will be saved, until it is.
private struct TaskFolderRow: View {
    @Environment(AppModel.self) private var model
    let task: DownloadTask

    var body: some View { SaveInRow(selection: Binding(get: { spot(model.store.task(task.id) ?? task) }, set: move)) }

    private func spot(_ task: DownloadTask) -> SaveSpot { SaveSpot(outside: task.outside, directory: task.directory) }

    private func move(to spot: SaveSpot) {
        do { try model.coordinator.edit(task.id, TaskPlacement(directory: spot.directory, outside: spot.outside)) } catch { model.showBanner(error.localizedDescription) }
    }
}

extension View {
    /// What the links in the list and on a task's page open.
    func downloadPages() -> some View {
        navigationDestination(for: DownloadRoute.self) { route in
            switch route {
            case .task(let id): TaskDetailView(taskID: id)
            case .folder(let id, let folder): FileFolderView(owner: id, folder: folder)
            }
        }
    }
}

/// How far the task is, and a button for its own fields.
private struct TaskProgressSection: View {
    @Environment(AppModel.self) private var model
    let task: DownloadTask
    @State private var showsOptions = false

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(model.stateText(of: task)).foregroundStyle(task.state.color)
                    Spacer()
                    if !model.options(of: task).isEmpty {
                        Button("Task Options", systemImage: "gearshape") { showsOptions = true }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                if task.state != .completed, let done = task.fractionCompleted { ProgressView(value: done) }
                Text([model.amountText(of: task), model.rateText([task]) ?? ""].filter { !$0.isEmpty }.joined(separator: " \u{00B7} "))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showsOptions) { TaskOptionsView(taskID: task.id) }
    }
}

/// What the task's engine declares for the user (`taskOptions`): what is changed goes to it at once.
private struct TaskOptionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let taskID: UUID

    var body: some View {
        NavigationStack {
            Form {
                if let task = model.store.task(taskID) {
                    let all = model.options(of: task)
                    PluginFieldsSection(fields: all.map(\.field), values: task.descriptor?.options ?? [:], disabled: Set(all.filter { !$0.isEnabled }.map(\.field.name)), isLive: true) { model.use($0, $1, of: taskID) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Task Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .showsEnginePages()
        #if os(macOS)
        .frame(width: 460, height: 420)
        #endif
    }
}
