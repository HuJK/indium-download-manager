import SwiftUI
import DMCore

/// Picks a folder under Documents (the app's own space in the Files app): one level at a time,
/// with a new folder made where the user is. The choice is relative to Documents. One screen for every
/// level, so choosing goes straight back to where it was opened.
/// A task's own folder is shown but cannot be entered: it goes when that task is deleted with its files.
struct DocumentsFolderPicker: View {
    let root: URL
    let owned: OwnedFolders
    @Binding var selection: String?
    /// Where this level is, relative to `root` ("" for Documents itself).
    @State private var path = ""
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [String] = []
    @State private var naming = false
    @State private var newName = ""
    @State private var failure: String?

    private var here: URL { path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true) }

    var body: some View {
        List {
            Section {
                Button {
                    selection = path.isEmpty ? nil : path
                    dismiss()
                } label: {
                    Label(path.isEmpty ? "At the top level of \(BuildFlavor.appName)" : "Save Here", systemImage: "checkmark.circle")
                }
            }
            Section {
                if !path.isEmpty {
                    Button { path = (path as NSString).deletingLastPathComponent } label: {
                        Label("Up One Level", systemImage: "arrow.up")
                    }
                }
                ForEach(folders, id: \.self) { name in
                    let inside = path.isEmpty ? name : path + "/" + name
                    if let task = owned.owner(of: inside) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).foregroundStyle(.secondary)
                                Text("This is the folder of the task \"\(task)\"; other downloads can't go in it").font(.caption).foregroundStyle(.tertiary)
                            }
                        } icon: {
                            Image(systemName: "folder.badge.gearshape").foregroundStyle(.secondary)
                        }
                    } else {
                        Button { path = inside } label: {
                            HStack {
                                Label(name, systemImage: "folder")
                                Spacer()
                                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .tint(.primary)
                    }
                }
                Button {
                    newName = ""
                    naming = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
            } footer: {
                if let failure { Text(failure).foregroundStyle(.red) }
            }
        }
        .navigationTitle(path.isEmpty ? BuildFlavor.appName : (path as NSString).lastPathComponent)
        .onAppear {
            // Where it was put last, if that is still there.
            if let selection, owned.owner(of: selection) == nil,
               FileManager.default.fileExists(atPath: root.appendingPathComponent(selection).path) { path = selection }
            load()
        }
        .onChange(of: path) {
            failure = nil
            load()
        }
        .alert("New Folder", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { make() }
        }
    }

    private func load() {
        let items = (try? FileManager.default.contentsOfDirectory(at: here, includingPropertiesForKeys: [.isDirectoryKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        folders = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .filter { !(path.isEmpty && $0 == "Inbox") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func make() {
        guard let name = TaskPlacement(name: newName).cleanName else { return }
        do {
            try FileManager.default.createDirectory(at: here.appendingPathComponent(name, isDirectory: true),
                                                    withIntermediateDirectories: true)
            failure = nil
            // Made to be used: go in, one tap from "Save Here".
            path = path.isEmpty ? name : path + "/" + name
        } catch {
            failure = error.localizedDescription
        }
    }
}
