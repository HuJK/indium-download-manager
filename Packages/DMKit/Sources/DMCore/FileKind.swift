import Foundation
#if canImport(WinSDK)
import WinSDK
#elseif canImport(Android)
import Android
#endif

/// What is at a path itself, not what a link there leads to.
package enum FileKind {
    case file, folder, link, other

    /// Nil: nothing is there.
    package init?(at url: URL) {
        #if os(Windows)
        guard let (attributes, tag) = Self.look(url) else { return nil }
        // A junction leads elsewhere just as a symbolic link does: all that have this bit do. What a cloud's folder keeps
        // for a file that is not here has a tag, too, and is the file itself.
        if let tag, tag & 0x2000_0000 != 0 { self = .link } else { self = attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 ? .folder : .file }
        #else
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: self = .file
        case S_IFDIR: self = .folder
        case S_IFLNK: self = .link
        default: self = .other
        }
        #endif
    }

    #if os(Windows)
    private static func look(_ url: URL) -> (attributes: DWORD, tag: DWORD?)? {
        url.path.replacingOccurrences(of: "/", with: "\\").withCString(encodedAs: UTF16.self) { path in
            let attributes = GetFileAttributesW(path)
            guard attributes != INVALID_FILE_ATTRIBUTES else { return nil }
            guard attributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0 else { return (attributes, nil) }
            let file = CreateFileW(path, 0, DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil, DWORD(OPEN_EXISTING),
                                   DWORD(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS), nil)
            // What cannot be looked at is taken for a link.
            guard let file, file != INVALID_HANDLE_VALUE else { return (attributes, .max) }
            defer { CloseHandle(file) }
            var info = FILE_ATTRIBUTE_TAG_INFO()
            guard GetFileInformationByHandleEx(file, FileAttributeTagInfo, &info, DWORD(MemoryLayout<FILE_ATTRIBUTE_TAG_INFO>.size)) else { return (attributes, .max) }
            return (info.FileAttributes, info.ReparseTag)
        }
    }
    #endif
}

extension URL {
    /// Goes through all there is in a folder and deeper, links to nothing included (`FileManager.enumerator` leaves those out on
    /// Windows). No link is followed. `visit` gets the path inside the folder, and says whether to go into it when it is one.
    /// - Parameter all: throws at a folder that cannot be read; else it is left out.
    package func walk(all: Bool = true, _ visit: (_ path: String, _ kind: FileKind) throws -> Bool) throws {
        var folders = [""]
        while let folder = folders.popLast() {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: folder.isEmpty ? path : appendingPathComponent(folder).path) } catch {
                if all { throw error }
                continue
            }
            for name in names {
                let inner = folder.isEmpty ? name : folder + "/" + name
                guard let kind = FileKind(at: appendingPathComponent(inner)) else { continue }
                if try visit(inner, kind), kind == .folder { folders.append(inner) }
            }
        }
    }

    /// Whether this is something in `folder`, or deeper. Both as they are written, without looking at the disk: `..` has to be
    /// gone from it already (`standardizedFileURL`).
    public func isInside(_ folder: URL) -> Bool {
        let (path, root) = (path, folder.path)
        #if os(Windows)
        // There a "\" separates names, too, and `standardizedFileURL` need not see what follows one.
        if path.contains("\\") { return false }
        #endif
        return path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Does something with this file. On Windows another program may have it for itself for a moment, most of all the one that looks for
    /// viruses in what was just written: it is tried again then, for half a second. Elsewhere nobody can keep a file from others.
    package func patiently<T>(_ act: () throws -> T) throws -> T {
        #if os(Windows)
        for _ in 0..<10 {
            do { return try act() } catch {
                guard FileManager.default.fileExists(atPath: path) else { throw error }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        #endif
        return try act()
    }

    /// Takes this away, with all that is in it; nobody waits for it. What another program looks at just then goes a little later.
    package func discard() {
        let fm = FileManager.default
        guard (try? fm.removeItem(at: self)) == nil else { return }
        #if os(Windows)
        // Not what somebody else puts there meanwhile.
        func made() -> Date? { (try? fm.attributesOfItem(atPath: path))?[.creationDate] as? Date }
        guard let old = made() else { return }
        DispatchQueue.global(qos: .utility).async {
            for _ in 0..<20 {
                Thread.sleep(forTimeInterval: 0.25)
                guard made() == old, (try? FileManager.default.removeItem(at: self)) == nil else { return }
            }
        }
        #endif
    }

    /// Moves this file, or folder, to where nothing is yet.
    package func move(to place: URL) throws { try patiently { try FileManager.default.moveItem(at: self, to: place) } }

    /// This file takes the place of another one, which is there until then.
    package func takePlace(of other: URL) throws {
        #if os(Windows)
        // (Foundation has no `replaceItemAt` there.)
        try patiently { try replace(other) }
        #else
        _ = try FileManager.default.replaceItemAt(other, withItemAt: self)
        #endif
    }

    #if os(Windows)
    private func replace(_ other: URL) throws {
        let isDone = path.replacingOccurrences(of: "/", with: "\\").withCString(encodedAs: UTF16.self) { from in
            other.path.replacingOccurrences(of: "/", with: "\\").withCString(encodedAs: UTF16.self) { to in
                MoveFileExW(from, to, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_COPY_ALLOWED))
            }
        }
        guard isDone else { throw CocoaError(GetLastError() == ERROR_ACCESS_DENIED ? .fileWriteNoPermission : .fileWriteUnknown, userInfo: [NSFilePathErrorKey: other.path]) }
    }
    #endif

    /// Takes a folder away that nothing is in, and leaves any other as it is.
    func removeIfEmpty() {
        #if os(Windows)
        _ = path.replacingOccurrences(of: "/", with: "\\").withCString(encodedAs: UTF16.self) { RemoveDirectoryW($0) }
        #else
        _ = rmdir(path)
        #endif
    }

    /// The folder itself, or the nearest above it that is there. Of a disk that is not: its root.
    var nearestThere: URL {
        var place = standardizedFileURL
        while !FileManager.default.fileExists(atPath: place.path) {
            let above = place.deletingLastPathComponent().standardizedFileURL
            #if os(Windows)
            // Above "Z:/" is "/", which is another disk.
            if above.path == "/" { break }
            #endif
            if above.path.count >= place.path.count { break }
            place = above
        }
        return place
    }
}

public extension Data {
    /// This becomes all there is in a file, or the file stays as it was. On Windows it is tried again when another program has the file
    /// for itself just then, as `URL.patiently` does: most of these are written again and again, and nobody looks whether it worked.
    func write(whole file: URL) throws {
        #if os(Windows)
        for _ in 0..<10 {
            do { return try write(to: file, options: .atomic) } catch let error as CocoaError where [.fileWriteNoPermission, .fileWriteUnknown].contains(error.code) {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        #endif
        try write(to: file, options: .atomic)
    }
}
