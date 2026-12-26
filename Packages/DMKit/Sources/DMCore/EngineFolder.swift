import Foundation
#if canImport(Android)
import Android
#endif

/// The folder an engine works in, seen from the app. A plugin's code is not trusted: it may leave a
/// symbolic link there, and a path that looks as if it were inside would lead the app elsewhere (the
/// other plugins' files, the task list). The environments do not let it make one, and what the app
/// itself writes, reads or moves by a path from an engine is checked here again.
public enum EngineFolder {
    /// The names in a path of an engine's, as they are: nothing is changed about them. Throws when it is not a plain relative
    /// path.
    public static func parts(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/").map(String.init).filter { $0 != "." }
        // (A "\\" is a character like any other, but nowhere a way out.)
        guard !path.hasPrefix("/"), !parts.isEmpty, !path.contains("\0"), !path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains("..") else {
            throw EngineContractError.pathOutsideTaskFolder(path)
        }
        return parts
    }

    /// `path` inside `folder`. Throws when the path is not a plain relative one, or when a part of it
    /// that is there already is a symbolic link.
    /// - Parameter making: something is to be made there: a name that is not there yet and cannot be made as it is throws
    ///   `FolderAbilities.Refusal`.
    public static func url(_ path: String, in folder: URL, making: Bool = false) throws -> URL {
        var url = folder
        lazy var abilities = FolderAbilities(of: folder)
        for part in try parts(path) {
            url.appendPathComponent(part)
            let type = type(of: url)
            if type == S_IFLNK { throw EngineContractError.pathOutsideTaskFolder(path) }
            if making, type == nil { try abilities.check(part) }
        }
        return url
    }

    /// A file an engine made at `path`: there, and a file.
    public static func file(_ path: String, in folder: URL) throws -> URL? {
        let url = try url(path, in: folder)
        return type(of: url) == S_IFREG ? url : nil
    }

    /// Takes away the links an engine left there, before one runs in it again (one may be from a version
    /// that let it make them).
    public static func removeLinks(in folder: URL) {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return }
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// What is there itself, not what a link leads to; nil when there is nothing.
    private static func type(of url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }
}
