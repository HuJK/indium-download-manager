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
        let fm = FileManager.default
        let rootPath = directory.path
        guard let walker = fm.enumerator(atPath: rootPath) else {
            throw MarketError.fileSystem("Cannot read directory \(rootPath)")
        }
        var entries: [Entry] = []
        while let relative = walker.nextObject() as? String {
            let fullPath = (rootPath as NSString).appendingPathComponent(relative)
            let name = (relative as NSString).lastPathComponent
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try fm.attributesOfItem(atPath: fullPath)  // lstat: does not follow links
            } catch {
                throw MarketError.fileSystem("Cannot read \(fullPath): \(error.localizedDescription)")
            }
            let type = attributes[.type] as? FileAttributeType
            if name == ".git" || name == ".DS_Store" {
                if type == .typeDirectory { walker.skipDescendants() }
                continue
            }
            switch type {
            case .typeDirectory?:
                entries.append(.directory(relative))
            case .typeRegular?:
                let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
                let data = try readFile(fullPath)
                entries.append(.file(relative, data, executable: permissions & 0o111 != 0))
            case .typeSymbolicLink?:
                throw MarketError.unsupportedEntry(path: relative, type: "symbolic link")
            default:
                throw MarketError.unsupportedEntry(path: relative, type: "special file")
            }
        }
        return try write(entries)
    }

    private static func readFile(_ path: String) throws -> Data {
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw MarketError.fileSystem("Cannot read \(path): \(error.localizedDescription)")
        }
    }
}
