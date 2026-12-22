import Foundation

extension TarArchive {
    /// Parses an archive, rejecting anything other than regular files and directories with
    /// safe relative paths (no absolute paths, no "..", no links or device files).
    public static func read(_ data: Data, limits: Limits = .default) throws -> [Entry] {
        guard Int64(data.count) <= limits.maxArchiveSize else { throw MarketError.archiveTooLarge(limit: limits.maxArchiveSize) }
        let bytes = [UInt8](data)
        var entries: [Entry] = []
        var seen = Set<String>()
        var offset = 0

        while true {
            guard offset + blockSize <= bytes.count else {
                throw MarketError.malformedArchive("missing end-of-archive marker")
            }
            let header = bytes[offset..<(offset + blockSize)]
            if header.allSatisfy({ $0 == 0 }) { break }
            guard entries.count < limits.maxEntries else { throw MarketError.tooManyEntries(limit: limits.maxEntries) }

            var entry = try parseHeader(header)
            let size = try parseSize(header, path: entry.path)
            let dataStart = offset + blockSize
            guard size <= Int64(bytes.count - dataStart) else { throw MarketError.malformedArchive("\(entry.path) is truncated") }
            let dataEnd = dataStart + Int(size)
            if entry.kind == .file {
                entry.data = Data(bytes[dataStart..<dataEnd])
            } else if size != 0 {
                throw MarketError.malformedArchive("directory \(entry.path) has a size")
            }
            guard seen.insert(entry.path).inserted else { throw MarketError.duplicateEntry(entry.path) }
            entries.append(entry)
            offset = dataStart + (Int(size) + blockSize - 1) / blockSize * blockSize
        }
        return entries
    }

    /// Extracts into `directory`, which should be new and empty. Files are never overwritten.
    public static func extract(_ data: Data, to directory: URL, limits: Limits = .default) throws {
        let entries = try read(data, limits: limits)
        let fm = FileManager.default
        let root = directory.standardizedFileURL
        for entry in entries {
            let target = root.appendingPathComponent(entry.path, isDirectory: entry.kind == .directory).standardizedFileURL
            // read() already rejected unsafe paths; this guards against future changes there.
            guard target.path.hasPrefix(root.path + "/") else { throw MarketError.unsafePath(entry.path) }
            do {
                switch entry.kind {
                case .directory:
                    try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
                case .file:
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o755])
                    try entry.data.write(to: target, options: .withoutOverwriting)
                    try fm.setAttributes([.posixPermissions: entry.executable ? 0o755 : 0o644], ofItemAtPath: target.path)
                }
            } catch {
                throw MarketError.fileSystem("Could not extract \(entry.path): \(error.localizedDescription)")
            }
        }
    }

    private static func parseHeader(_ header: ArraySlice<UInt8>) throws -> Entry {
        let base = header.startIndex
        guard TarHeader.checksumMatches(header) else { throw MarketError.malformedArchive("bad header checksum") }
        // Accept POSIX ("ustar\0") and GNU ("ustar ") magic; reject pre-POSIX archives.
        guard Array(header[(base + 257)..<(base + 262)]) == Array("ustar".utf8) else {
            throw MarketError.malformedArchive("not a ustar archive")
        }
        guard let name = TarHeader.string(header[base..<(base + 100)]),
              let prefix = TarHeader.string(header[(base + 345)..<(base + 500)])
        else { throw MarketError.malformedArchive("entry name is not UTF-8") }
        var path = prefix.isEmpty ? name : prefix + "/" + name

        let typeflag = header[base + 156]
        let kind: EntryKind
        switch typeflag {
        case TarHeader.typeFile, 0:
            kind = .file
        case TarHeader.typeDirectory:
            kind = .directory
            if path.hasSuffix("/") { path.removeLast() }
        default:
            throw MarketError.unsupportedEntry(path: path, type: describe(typeflag))
        }
        guard MarketValidation.isSafeRelativePath(path) else { throw MarketError.unsafePath(path) }

        let mode = TarHeader.parseOctal(header[(base + 100)..<(base + 108)]) ?? 0o644
        return Entry(path: path, kind: kind, executable: kind == .file && mode & 0o111 != 0)
    }

    private static func parseSize(_ header: ArraySlice<UInt8>, path: String) throws -> Int64 {
        let base = header.startIndex
        guard let size = TarHeader.parseOctal(header[(base + 124)..<(base + 136)]) else {
            throw MarketError.malformedArchive("bad size field for \(path)")
        }
        return size
    }

    private static func describe(_ typeflag: UInt8) -> String {
        switch typeflag {
        case UInt8(ascii: "1"): return "hard link"
        case UInt8(ascii: "2"): return "symbolic link"
        case UInt8(ascii: "3"): return "character device"
        case UInt8(ascii: "4"): return "block device"
        case UInt8(ascii: "6"): return "FIFO"
        case UInt8(ascii: "x"), UInt8(ascii: "g"): return "pax extended header"
        case UInt8(ascii: "L"), UInt8(ascii: "K"): return "GNU long name"
        default: return "type \(Character(Unicode.Scalar(typeflag)))"
        }
    }
}
