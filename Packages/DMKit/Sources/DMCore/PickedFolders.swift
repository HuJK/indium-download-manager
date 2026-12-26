import Foundation

/// Folders the user gave to plug-ins (`prompt.folder`): the folders themselves, wherever they are, not copies. The same
/// question gets the same folder, until the user takes it back; so a task that starts again need not ask.
public final class PickedFolders: @unchecked Sendable {
    public struct Folder: Codable, Hashable, Identifiable, Sendable {
        /// What the program knows it by.
        public var id: String
        public var plugin: String
        /// The task it was asked for; nil: the plug-in as a whole.
        public var task: UUID?
        public var writable: Bool
        var question: String
        var place: UUID
    }

    /// Told when the user took one back.
    @MainActor public var takenBack: ((String) -> Void)?
    let places: SavePlaces
    private let file: URL?
    private let lock = NSLock()
    private var folders: [Folder]

    /// - Parameter folder: where they are remembered; nil: nowhere (tests).
    public init(in folder: URL?) {
        file = folder?.appendingPathComponent("picked-folders.json")
        places = SavePlaces(file: folder?.appendingPathComponent("picked-places.json"))
        folders = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Folder].self, from: $0) } ?? []
    }

    public func all(of plugin: String) -> [Folder] { lock.withLock { folders.filter { $0.plugin == plugin } } }
    public func folder(_ id: String) -> Folder? { lock.withLock { folders.first { $0.id == id } } }
    /// "T7", or "T7 > Movies" for a folder of it.
    public func name(_ folder: Folder) -> String { places.name(folder.place) }
    /// Nil while its disk is not connected, and once it was taken back.
    public func url(_ id: String) -> URL? { folder(id).flatMap { places.url($0.place) } }

    /// The answer the user gave to this question before.
    public func known(plugin: String, task: UUID?, question: String, writing: Bool) -> Folder? {
        lock.withLock { folders.last { $0.plugin == plugin && $0.task == task && $0.question == question && ($0.writable || !writing) } }
    }

    /// The user picked it. Throws when it cannot be used, or not be written to.
    public func add(_ url: URL, plugin: String, task: UUID?, question: String, writing: Bool) throws -> Folder {
        let place = try places.add(url, writing: writing)
        let folder = Folder(id: "d_" + UUID().uuidString.prefix(8).lowercased(), plugin: plugin, task: task, writable: writing, question: question, place: place.id)
        change { $0.removeAll { $0.plugin == plugin && $0.task == task && $0.question == question }; $0.append(folder) }
        return folder
    }

    /// Programs that have it lose it at once.
    @MainActor
    public func takeBack(_ id: String) {
        change { $0.removeAll { $0.id == id } }
        takenBack?(id)
    }

    /// Forgets those of tasks and plug-ins that are gone.
    public func tidy(tasks: Set<UUID>, plugins: Set<String>) {
        change { $0.removeAll { folder in !plugins.contains(folder.plugin) || folder.task.map { !tasks.contains($0) } == true } }
    }

    private func change(_ change: (inout [Folder]) -> Void) {
        let left = lock.withLock { () -> Set<UUID> in
            let old = folders
            change(&folders)
            if folders != old, let file {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? JSONEncoder().encode(folders).write(to: file, options: .atomic)
            }
            return Set(folders.map(\.place))
        }
        for place in places.all where !left.contains(place.id) { places.remove(place.id) }
    }
}
