import DMCore
import SwiftUI

extension AppModel {
    func files(of id: UUID) -> TaskFiles? { store.task(id).map { TaskFiles($0) } }

    /// Where the user finds a file or a folder of the list; nil while there is none.
    func place(of item: TaskFiles.Item, in owner: UUID) -> URL? {
        if let file = item.file { return store.task(file.task).flatMap { coordinator.finishedFile(file.entry, of: $0) } }
        guard let folder = folder(of: owner)?.appendingPathComponent(item.path, isDirectory: true), FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return folder
    }

    private func folder(of id: UUID) -> URL? {
        store.task(id).flatMap { $0.kind == .folder && $0.folderName != nil ? coordinator.folder(for: $0) : nil }
    }

    func move(_ from: IndexSet, to: Int, in folder: String, of owner: UUID) {
        if let files = files(of: owner) { store.update(owner) { $0.fileOrder = files.moved(from, to: to, in: folder) } }
    }

    func rename(_ item: TaskFiles.Item, to name: String, in owner: UUID) {
        do {
            if let file = item.file { return try coordinator.renameFile(file.entry.id, of: file.task, to: name) }
            try coordinator.renameFolder(item.path, of: owner, to: name)
        } catch { showBanner(error.localizedDescription) }
    }

    func delete(_ item: TaskFiles.Item, in owner: UUID) {
        let files = item.file.map { [$0] } ?? files(of: owner)?.all(in: item.path).compactMap(\.file) ?? []
        for (task, files) in Dictionary(grouping: files, by: \.task) { coordinator.deleteFiles(Set(files.map(\.entry.id)), of: task) }
    }

    /// The task has nothing else, and goes with it.
    func isAll(_ item: TaskFiles.Item, of owner: UUID) -> Bool {
        let all = files(of: owner)?.all(in: "").compactMap(\.file).count ?? 0
        return (item.file.map { _ in 1 } ?? files(of: owner)?.all(in: item.path).compactMap(\.file).count ?? 0) == all
    }

    func canChange(_ item: TaskFiles.Item, in owner: UUID) -> Bool {
        let files = item.file.map { [$0] } ?? files(of: owner)?.all(in: item.path).compactMap(\.file) ?? []
        return files.allSatisfy { coordinator.canChange($0.entry.id, of: $0.task) }
    }

    /// Finished, or an engine that lets it be read on the way.
    func canPlay(_ item: TaskFiles.Item) -> Bool {
        guard let file = item.file, MediaKind(item.name) != nil, let task = store.task(file.task) else { return false }
        if coordinator.finishedFile(file.entry, of: task) != nil { return true }
        return file.entry.state != .needsUser && coordinator.playsUnfinished(file.entry.id, in: file.task)
    }

    /// Its turn may come: film or sound that is here, or on its way.
    func mayPlay(_ item: TaskFiles.Item) -> Bool {
        guard let file = item.file, MediaKind(item.name) != nil else { return false }
        return file.entry.savedPath != nil || ![.failed, .needsUser].contains(file.entry.state)
    }

    /// The Files app, at this folder, or at the folder a file is in.
    func showInFiles(_ url: URL) {
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let folder = isFolder ? url : url.deletingLastPathComponent()
        guard let address = URL(string: "shareddocuments://" + folder.standardizedFileURL.path(percentEncoded: true)) else { return }
        UIApplication.shared.open(address)
    }
}

/// One folder of a task's files, as a section of its page: enter a folder, tap a file to share it, hold for the rest.
struct FileListSection: View {
    @Environment(AppModel.self) private var model
    let owner: UUID
    var folder = ""
    @Binding var editMode: EditMode
    @State private var renaming: TaskFiles.Item?
    @State private var newName = ""
    @State private var details: TaskFiles.Item?
    @State private var deletion: Deletion?

    var body: some View {
        let items = model.files(of: owner)?.items(in: folder) ?? []
        Section {
            ForEach(items) { item in
                let url = model.place(of: item, in: owner), changes = model.canChange(item, in: owner)
                row(item)
                    .swipeActions(edge: .leading) { if let url { FileActions(url: url).labelStyle(.iconOnly) } }
                    // Not `role: .destructive`: the row would go before the user confirmed.
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if changes {
                            Group {
                                deleteButton(item).tint(.red)
                                renameButton(item).tint(.orange)
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                    .contextMenu {
                        if let url { FileActions(url: url) }
                        renameButton(item).disabled(!changes)
                        Button { details = item } label: { Label("Details", systemImage: "info.circle") }
                        deleteButton(item, role: .destructive).disabled(!changes)
                    }
            }
            .onMove { model.move($0, to: $1, in: folder, of: owner) }
        } header: {
            HStack {
                Text("Files")
                Spacer()
                if items.count > 1 {
                    Button { withAnimation { editMode = editMode.isEditing ? .inactive : .active } } label: {
                        Image(systemName: editMode.isEditing ? "checkmark" : "arrow.up.arrow.down")
                    }
                    .accessibilityLabel(editMode.isEditing ? "Done" : "Sort")
                }
            }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { item in
            TextField("Name", text: $newName).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Rename") { model.rename(item, to: newName, in: owner) }
        }
        .asks($deletion)
        .sheet(item: $details) { FileDetailView(item: $0, owner: owner).environment(model) }
    }

    @ViewBuilder
    private func row(_ item: TaskFiles.Item) -> some View {
        if let file = item.file {
            HStack(spacing: 12) {
                if let url = model.place(of: item, in: owner) {
                    ShareLink(item: url) { FileRow(name: item.name, file: file) }
                } else {
                    Button { details = item } label: { FileRow(name: item.name, file: file) }
                }
                if model.canPlay(item) {
                    Button { model.player.play(item, of: owner) } label: { Image(systemName: "play.circle.fill").font(.title2) }
                        .accessibilityLabel("Play")
                }
            }
            .buttonStyle(.borderless)
        } else {
            NavigationLink(value: DownloadRoute.folder(owner, item.path)) {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill").foregroundStyle(.blue).frame(width: 24)
                    Text(item.name).lineLimit(2)
                }
            }
        }
    }

    private func renameButton(_ item: TaskFiles.Item) -> some View {
        Button {
            newName = item.name
            renaming = item
        } label: { Label("Rename", systemImage: "pencil") }
    }

    private func deleteButton(_ item: TaskFiles.Item, role: ButtonRole? = nil) -> some View {
        Button(role: role) {
            deletion = Deletion(title: L("Delete \"\(item.name)\"?"), button: model.isAll(item, of: owner) ? L("Remove Task and Files") : L("Delete")) { model.delete(item, in: owner) }
        } label: { Label("Delete", systemImage: "trash") }
    }
}

private struct FileRow: View {
    let name: String
    let file: TaskFiles.File

    var body: some View {
        let entry = file.entry
        // All of it is there, also while the task goes on with others.
        let isWhole = entry.state == .completed || entry.savedPath != nil || entry.error == nil && entry.knownBytes.map { entry.receivedBytes >= $0 } == true
        HStack(spacing: 12) {
            Image(systemName: MediaKind(name)?.symbol ?? "doc.fill").foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                if !isWhole, let total = entry.expectedBytes, total > 0 {
                    ProgressView(value: min(1, Double(entry.receivedBytes) / Double(total)))
                }
                HStack(spacing: 6) {
                    if !isWhole { Text(entry.state.label).foregroundStyle(entry.state.color) }
                    Text(Bytes.string(entry.receivedBytes))
                    if let error = entry.error { Text(error).foregroundStyle(.red).lineLimit(1) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.primary)
        .contentShape(Rectangle())
    }
}

/// A folder of a task, on a page of its own.
struct FileFolderView: View {
    let owner: UUID
    let folder: String
    @State private var editMode = EditMode.inactive

    var body: some View {
        List { FileListSection(owner: owner, folder: folder, editMode: $editMode) }
            .environment(\.editMode, $editMode)
            .navigationTitle(folder.split(separator: "/").last.map(String.init) ?? "")
            .navigationBarTitleDisplayMode(.inline)
    }
}

private struct FileDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let item: TaskFiles.Item
    let owner: UUID

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Name", value: item.name)
                if let folder = item.path.split(separator: "/").dropLast().map(String.init).joined(separator: " \u{203A} ").nonEmpty {
                    LabeledContent("Folder", value: folder)
                }
                if let entry = current {
                    LabeledContent("Status", value: entry.state.label)
                    if let error = entry.error { Text(error).foregroundStyle(.red) }
                    LabeledContent("Size", value: entry.expectedBytes.map { entry.receivedBytes == $0 ? Bytes.string($0) : "\(Bytes.string(entry.receivedBytes)) / \(Bytes.string($0))" }
                        ?? Bytes.string(entry.receivedBytes))
                    LabeledContent("Address") { Text(LinkText.text(of: entry.request.url)).lineLimit(4).textSelection(.enabled) }
                } else {
                    let files = model.files(of: owner)?.all(in: item.path) ?? []
                    LabeledContent("Files", value: files.count.formatted())
                    LabeledContent("Size", value: Bytes.string(files.reduce(0) { $0 + ($1.file?.entry.receivedBytes ?? 0) }))
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private var current: TaskEntry? {
        guard let file = item.file else { return nil }
        return model.store.task(file.task)?.entries.first { $0.id == file.entry.id } ?? file.entry
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
