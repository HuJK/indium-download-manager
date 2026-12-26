import AppKit
import DMCore
import SwiftUI

/// The row that says where to save: the Downloads folder, a folder picked before, or another, picked with the system's panel.
struct SaveInRow: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SaveSpot
    @State private var failure: String?

    var body: some View {
        let places = model.layout.places
        LabeledContent("Save In") {
            Menu(selection.name(in: model.layout)) {
                Button(System.rootName) { choose(SaveSpot()) }
                ForEach(places.all) { place in
                    Button(place.name) { choose(SaveSpot(outside: place.id)) }.disabled(places.url(place.id) == nil)
                }
                Divider()
                Button("Choose Another Folder") { pick() }
            }
            .fixedSize()
        }
        if let failure { Text(failure).foregroundStyle(.red) }
    }

    private func pick() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.canCreateDirectories) = (true, false, true)
        panel.directoryURL = model.layout.directory(selection.directory, in: selection.outside)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do { choose(try SaveSpot(folder, in: model.layout)) } catch { failure = error.localizedDescription }
    }

    private func choose(_ spot: SaveSpot) {
        // The folder of a task goes with it.
        let task = model.store.ownedFolders.owner(of: spot.directory, in: spot.outside)
        failure = task.map { L("This is the folder of the task \"\($0)\"; other downloads can't go in it") }
        if task == nil { selection = spot }
    }
}
