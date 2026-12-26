import DMCore
import Foundation

extension SaveSpot {
    /// "Downloads > Movies", "T7 > Movies".
    /// - Parameter root: what the app's own space is called (`RowsProgram.rootName`).
    @MainActor
    func name(in layout: StorageLayout, root: String) -> String {
        ([outside.map(layout.places.name) ?? root] + (directory ?? "").split(separator: "/").map(String.init)).joined(separator: " \u{203A} ")
    }

    /// The folder the user picked: one of the app's own, or a place that it may use from now on.
    init(_ folder: URL, in layout: StorageLayout) throws {
        let own = layout.downloadsRoot.resolvingSymlinksInPath(), folder = folder.resolvingSymlinksInPath()
        guard folder.isInside(own) || folder.path == own.path else {
            self.init(outside: try layout.places.add(folder).id)
            return
        }
        let inside = String(folder.path.dropFirst(own.path.count).drop { $0 == "/" })
        self.init(directory: inside.isEmpty ? nil : inside)
    }
}

extension URL {
    /// As the system writes it.
    var nativePath: String { withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? path }
}
