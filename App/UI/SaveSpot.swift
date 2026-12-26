import DMCore
import Foundation

extension SaveSpot {
    /// "Indium > Movies", "T7 > Movies".
    @MainActor
    func name(in layout: StorageLayout) -> String {
        ([outside.map(layout.places.name) ?? System.rootName] + (directory ?? "").split(separator: "/").map(String.init)).joined(separator: " \u{203A} ")
    }

    /// The folder the user picked: one of the app's own, or a place that it may use from now on.
    init(_ folder: URL, in layout: StorageLayout) throws {
        let own = layout.downloadsRoot.resolvingSymlinksInPath().path, path = folder.resolvingSymlinksInPath().path
        guard path == own || path.hasPrefix(own + "/") else {
            self.init(outside: try layout.places.add(folder).id)
            return
        }
        let inside = String(path.dropFirst(own.count).drop { $0 == "/" })
        self.init(directory: inside.isEmpty ? nil : inside)
    }
}
