import Foundation
#if canImport(Android)
import Android
#endif

/// The folder an engine works in, seen from the app. A plugin's code is not trusted: it may leave a
/// symbolic link there, and a path that looks as if it were inside would lead the app elsewhere (the
/// other plugins' files, the task list). The environments do not let it make one, and what the app
/// itself writes, reads or moves by a path from an engine is checked here again.
public enum EngineFolder {
    /// `path` inside `folder`. Throws when the path is not a plain relative one, or when a part of it
    /// that is there already is a symbolic link.
    public static func url(_ path: String, in folder: URL) throws -> URL {
        let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        guard !path.hasPrefix("/"), !parts.isEmpty, !parts.contains(".."), !path.contains("\0") else {
            throw EngineContractError.pathOutsideTaskFolder(path)
        }
        var url = folder
        for part in parts where part != "." {
            url.appendPathComponent(part)
            if isLink(url) { throw EngineContractError.pathOutsideTaskFolder(path) }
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

    private static func isLink(_ url: URL) -> Bool { type(of: url) == S_IFLNK }

    /// What is there itself, not what a link leads to; nil when there is nothing.
    private static func type(of url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }
}
