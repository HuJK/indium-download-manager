import DMCore
import Foundation
import Observation

/// Where to save (App/iOS/SaveFolderPicker.swift): a folder in the app's own space, or in one elsewhere that the user chose
/// before or chooses now. One level at a time, with a new folder made where the user is.
@MainActor
@Observable
final class FolderPicker {
    @ObservationIgnored private let bridge: Bridge
    @ObservationIgnored private let choose: (SaveSpot) -> Void
    @ObservationIgnored private(set) var page: FormPage!
    /// The place this level is in; nil: the app's own space.
    private var place: UUID?
    /// Where this level is in it ("" for the top).
    private var path = ""
    private var folders: [String] = []
    private var places: [SavePlaces.Place] = []
    private var failure: String?
    private var model: AppModel { bridge.model }
    private var layout: StorageLayout { model.layout }
    private var here: URL { layout.directory(path, in: place) }

    init(_ bridge: Bridge, _ spot: SaveSpot, _ choose: @escaping (SaveSpot) -> Void) {
        (self.bridge, self.choose) = (bridge, choose)
        // Where it was put last, if that is still there.
        if model.store.ownedFolders.owner(of: spot.directory, in: spot.outside) == nil, FileManager.default.fileExists(atPath: layout.directory(spot.directory, in: spot.outside).path) {
            (place, path) = (spot.outside, spot.directory ?? "")
        }
        page = FormPage { self.form }
        load()
    }

    private func go(_ place: UUID?, _ path: String) {
        (self.place, self.path, failure) = (place, path, nil)
        load()
    }

    private func load() {
        places = layout.places.all
        let items = (try? FileManager.default.contentsOfDirectory(at: here, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        folders = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var form: Form {
        let isTop = place == nil && path.isEmpty, root = place.map(layout.places.name) ?? BuildFlavor.appName, owned = model.store.ownedFolders
        return Form(path.isEmpty ? root : (path as NSString).lastPathComponent) {
            Group { Row.button(isTop ? L("At the top level of \(BuildFlavor.appName)") : L("Save Here"), "checkmark.circle") {
                self.choose(SaveSpot(outside: self.place, directory: self.path.isEmpty ? nil : self.path))
                self.bridge.places.close(self.page.id)
            } }
            Group(note: failure, isBad: true) {
                if !isTop { Row.button(L("Up One Level"), "arrow.up") { if self.path.isEmpty { self.go(nil, "") } else { self.go(self.place, (self.path as NSString).deletingLastPathComponent) } } }
                folders.map { name in
                    let inside = path.isEmpty ? name : path + "/" + name
                    // A task's own folder goes when that task is deleted with its files.
                    if let task = owned.owner(of: inside, in: place) {
                        return Row.card(name, key: "folder/" + name, symbol: "folder.badge.gearshape", color: "gray", detail: L("This is the folder of the task \"\(task)\"; other downloads can't go in it"))
                    }
                    return Row.link(name, symbol: "folder") { self.go(self.place, inside) }.with { $0.key = "folder/" + name }
                }
                Row.action(Action(L("New Folder"), "folder.badge.plus", ask: .init(title: L("New Folder"), hint: L("Name"), button: L("Create"))) { self.make($0) })
            }
            if isTop {
                Group(L("Other Places")) {
                    places.map { one in
                        let isThere = layout.places.url(one.id) != nil
                        let row = Row.card(one.name, key: one.id.uuidString, symbol: "externaldrive", color: isThere ? nil : "gray", isThere ? { self.go(one.id, "") } : nil).with { if !isThere { $0.value = L("Not Connected") } }
                        // The app could not find the files of its downloads any more.
                        guard !model.store.tasks.contains(where: { $0.outside == one.id }) else { return row }
                        return row.deletes(L("Remove"), asks: .init(title: L("Remove \"\(one.name)\" from the list?"), message: nil, button: L("Remove"))) {
                            self.layout.places.remove(one.id)
                            self.load()
                        }
                    }
                    Row.action(Action(L("Choose Another Folder"), "folder.badge.questionmark") { self.pick() })
                }
            }
        }
    }

    private func pick() {
        Task {
            do {
                guard let folder = try await bridge.pick(.folder) else { return }
                let spot = try SaveSpot(folder, in: layout)
                // The folder of a task goes with it.
                if let task = model.store.ownedFolders.owner(of: spot.directory, in: spot.outside) { return failure = L("This is the folder of the task \"\(task)\"; other downloads can't go in it") }
                go(spot.outside, spot.directory ?? "")
            } catch { failure = error.localizedDescription }
        }
    }

    private func make(_ text: String) {
        guard let name = TaskPlacement(name: text).cleanName else { return }
        do {
            try FolderAbilities(of: here).check(name)
            try FileManager.default.createDirectory(at: here.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
            // Made to be used: go in, one tap from "Save Here".
            go(place, path.isEmpty ? name : path + "/" + name)
        } catch let refusal as FolderAbilities.Refusal { failure = L("This disk can't have a folder named \"\(refusal.name)\"") } catch { failure = error.localizedDescription }
    }
}
