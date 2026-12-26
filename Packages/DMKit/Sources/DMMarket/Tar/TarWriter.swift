import DMCore
import Foundation

extension TarArchive {
    /// Writes a deterministic archive: entries sorted bytewise by path, mtime 0, uid/gid 0,
    /// mode 0644 (0755 for directories and executables), no owner names, two zero end blocks.
    public static func write(_ entries: [Entry]) throws -> Data {
        var seen = Set<String>()
        for entry in entries {
            guard MarketValidation.isSafeRelativePath(entry.path) else { throw MarketError.unsafePath(entry.path) }
            guard seen.insert(entry.path).inserted else { throw MarketError.duplicateEntry(entry.path) }
        }
        let sorted = entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }

        var out = Data()
        for entry in sorted {
            let header: TarHeader
            switch entry.kind {
            case .directory:
                header = TarHeader(name: entry.path + "/", mode: 0o755, size: 0, typeflag: TarHeader.typeDirectory)
            case .file:
                header = TarHeader(name: entry.path, mode: entry.executable ? 0o755 : 0o644,
                                   size: Int64(entry.data.count), typeflag: TarHeader.typeFile)
            }
            out.append(contentsOf: try header.encode())
            if entry.kind == .file {
                out.append(entry.data)
                let padding = (blockSize - entry.data.count % blockSize) % blockSize
                out.append(Data(count: padding))
            }
        }
        out.append(Data(count: blockSize * 2))
        return out
    }

    /// Archives every regular file and directory under `directory` (the directory itself is the root).
    /// `.git` and `.DS_Store` are skipped; symbolic links and special files are rejected.
    public static func pack(directory: URL) throws -> Data {
        var entries: [Entry] = []
        do {
            try directory.walk { path, kind in
                let name = (path as NSString).lastPathComponent
                if name == ".git" || name == ".DS_Store" { return false }
                switch kind {
                case .folder: entries.append(.directory(path))
                case .file: entries.append(try file(path, in: directory))
                case .link: throw MarketError.unsupportedEntry(path: path, type: "symbolic link")
                case .other: throw MarketError.unsupportedEntry(path: path, type: "special file")
                }
                return true
            }
        } catch let error as MarketError { throw error } catch {
            throw MarketError.fileSystem("Cannot read directory \(directory.path): \(error.localizedDescription)")
        }
        return try write(entries)
    }

    private static func file(_ path: String, in directory: URL) throws -> Entry {
        let url = directory.appendingPathComponent(path)
        do {
            // (Windows knows nothing of this: there no file is a program by itself.)
            let permissions = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            return .file(path, try Data(contentsOf: url), executable: permissions & 0o111 != 0)
        } catch {
            throw MarketError.fileSystem("Cannot read \(url.path): \(error.localizedDescription)")
        }
    }
}
