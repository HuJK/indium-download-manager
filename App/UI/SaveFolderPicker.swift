import SwiftUI
import DMCore

/// Picks where to save: a folder in the app's own space in the Files app (Documents), or in one elsewhere that the user chose
/// before or chooses now (an external disk). One level at a time, with a new folder made where the user is. One screen for
/// every level, so choosing goes straight back to where it was opened.
/// A task's own folder is shown but cannot be entered: it goes when that task is deleted with its files.
struct SaveFolderPicker: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SaveSpot
    /// The place this level is in; nil: the app's own space.
    @State private var place: UUID?
    /// Where this level is in it ("" for the top).
    @State private var path = ""
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [String] = []
    @State private var places: [SavePlaces.Place] = []
    @State private var naming = false
    @State private var newName = ""
    @State private var picking = false
    @State private var forgetting: SavePlaces.Place?
    @State private var failure: String?

    private var layout: StorageLayout { model.layout }
    private var owned: OwnedFolders { model.store.ownedFolders }
    private var here: URL { layout.directory(path, in: place) }
    private var isTop: Bool { place == nil && path.isEmpty }
    private var rootName: String { place.map(layout.places.name) ?? BuildFlavor.appName }

    var body: some View {
        List {
            Section {
                Button {
                    selection = SaveSpot(outside: place, directory: path.isEmpty ? nil : path)
                    dismiss()
                } label: {
                    Label(isTop ? "At the top level of \(BuildFlavor.appName)" : "Save Here", systemImage: "checkmark.circle")
                }
            }
            Section {
                if !isTop {
                    Button { if path.isEmpty { place = nil } else { path = (path as NSString).deletingLastPathComponent } } label: {
                        Label("Up One Level", systemImage: "arrow.up")
                    }
                }
                ForEach(folders, id: \.self, content: folder)
                Button {
                    newName = ""
                    naming = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
            } footer: {
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            if isTop { elsewhere }
        }
        .navigationTitle(path.isEmpty ? rootName : (path as NSString).lastPathComponent)
        .onAppear {
            // Where it was put last, if that is still there.
            if owned.owner(of: selection.directory, in: selection.outside) == nil,
               FileManager.default.fileExists(atPath: layout.directory(selection.directory, in: selection.outside).path) {
                (place, path) = (selection.outside, selection.directory ?? "")
            }
            load()
        }
        .onChange(of: SaveSpot(outside: place, directory: path)) {
            failure = nil
            load()
        }
        .alert("New Folder", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { make() }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { enter(url) }
        }
    }

    @ViewBuilder
    private func folder(_ name: String) -> some View {
        let inside = path.isEmpty ? name : path + "/" + name
        if let task = owned.owner(of: inside, in: place) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(.secondary)
                    Text("This is the folder of the task \"\(task)\"; other downloads can't go in it").font(.caption).foregroundStyle(.tertiary)
                }
            } icon: {
                Image(systemName: "folder.badge.gearshape").foregroundStyle(.secondary)
            }
        } else {
            row(name, "folder") { path = inside }
        }
    }

    private func row(_ name: String, _ image: String, _ open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack {
                Label(name, systemImage: image)
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
    }

    private var elsewhere: some View {
        Section("Other Places") {
            ForEach(places) { one in
                Group {
                    if layout.places.url(one.id) != nil {
                        row(one.name, "externaldrive") { (place, path) = (one.id, "") }
                    } else {
                        LabeledContent { Text("Not Connected") } label: { Label(one.name, systemImage: "externaldrive").foregroundStyle(.secondary) }
                    }
                }
                .swipeActions(allowsFullSwipe: false) {
                    // The app could not find the files of its downloads any more.
                    if !model.store.tasks.contains(where: { $0.outside == one.id }) {
                        Button { forgetting = one } label: { Label("Remove", systemImage: "trash").labelStyle(.iconOnly) }.tint(.red)
                    }
                }
            }
            Button { picking = true } label: { Label("Choose Another Folder", systemImage: "folder.badge.questionmark") }
        }
        .confirmationDialog(L("Remove \"\(forgetting?.name ?? "")\" from the list?"), isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
                            titleVisibility: .visible, presenting: forgetting) { one in
            Button("Remove", role: .destructive) {
                layout.places.remove(one.id)
                load()
            }
        }
    }

    private func load() {
        places = layout.places.all
        let items = (try? FileManager.default.contentsOfDirectory(at: here, includingPropertiesForKeys: [.isDirectoryKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        folders = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .filter { !(isTop && $0 == "Inbox") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The folder the user picked: one of the app's own, or a place from now on.
    private func enter(_ url: URL) {
        let own = layout.downloadsRoot.resolvingSymlinksInPath().path, path = url.resolvingSymlinksInPath().path
        if path == own || path.hasPrefix(own + "/") {
            (place, self.path) = (nil, String(path.dropFirst(own.count).drop { $0 == "/" }))
            return
        }
        do { (place, self.path) = (try layout.places.add(url).id, "") } catch { failure = error.localizedDescription }
    }

    private func make() {
        guard let name = TaskPlacement(name: newName).cleanName else { return }
        do {
            try FolderAbilities(of: here).check(name)
            try FileManager.default.createDirectory(at: here.appendingPathComponent(name, isDirectory: true),
                                                    withIntermediateDirectories: true)
            failure = nil
            // Made to be used: go in, one tap from "Save Here".
            path = path.isEmpty ? name : path + "/" + name
        } catch let refusal as FolderAbilities.Refusal {
            failure = L("This disk can't have a folder named \"\(refusal.name)\"")
        } catch {
            failure = error.localizedDescription
        }
    }
}

extension SaveSpot {
    /// "Indium > Movies", "T7 > Movies".
    @MainActor
    func name(in layout: StorageLayout) -> String {
        ([outside.map(layout.places.name) ?? BuildFlavor.appName] + (directory ?? "").split(separator: "/").map(String.init)).joined(separator: " \u{203A} ")
    }
}
