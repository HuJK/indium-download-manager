import CSystem
import Foundation
#if canImport(WinSDK)
import WinSDK
#endif

/// What the file system under a folder can do. Programs ask for it (`files.info`), and nobody makes a name in the folder that
/// would be another one there: folders look the same from inside and from outside, or the name is refused.
public struct FolderAbilities: Hashable, Sendable {
    /// "apfs", "exfat"... For people; nothing is decided by it.
    public var type: String
    public var caseSensitive: Bool
    /// The two ways to write an accent (NFC, NFD) are one name.
    public var normalized: Bool
    /// Characters no name may have, besides "/".
    public var forbidden: String
    /// No name may end with a dot or a space, or be one of DOS's devices.
    public var reserved: Bool
    /// In UTF-16 units, as Apple's and Microsoft's file systems count, or in bytes.
    public var maxName: Int
    /// As Linux's own file systems count: a name in Chinese is full after 85 characters.
    public var countsBytes: Bool
    /// Nil: larger than any disk.
    public var maxFile: Int64?
    /// Holes take no room.
    public var sparse: Bool
    public var permissions: Bool

    public init(type: String, caseSensitive: Bool, normalized: Bool, forbidden: String, reserved: Bool, maxName: Int = 255, countsBytes: Bool = false, maxFile: Int64? = nil,
                sparse: Bool, permissions: Bool) {
        self.type = type
        self.caseSensitive = caseSensitive
        self.normalized = normalized
        self.forbidden = forbidden
        self.reserved = reserved
        self.maxName = maxName
        self.countsBytes = countsBytes
        self.maxFile = maxFile
        self.sparse = sparse
        self.permissions = permissions
    }

    /// Of a disk every system can read (FAT, exFAT, NTFS): what one of them would not take, or would change.
    static let foreign = "\"*:<>?\\|"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: FolderAbilities] = [:]

    /// Of the volume a folder is on; of a folder that is not there yet, the nearest above it.
    public init(of folder: URL) {
        let place = folder.nearestThere
        #if canImport(Darwin)
        var volume = statfs()
        guard statfs(place.path, &volume) == 0 else {
            self = Self(type: "unknown", caseSensitive: false, normalized: true, forbidden: Self.foreign, reserved: true, sparse: false, permissions: false)
            return
        }
        func text<T>(_ tuple: T) -> String { withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        let type = text(volume.f_fstypename), key = text(volume.f_mntonname) + "\0" + text(volume.f_mntfromname)
        if let known = Self.lock.withLock({ Self.known[key] }) {
            self = known
            return
        }
        let has = try? place.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey, .volumeSupportsSparseFilesKey, .volumeMaximumFileSizeKey,
                                                      .volumeSupportsAccessPermissionsKey])
        // Every other one is taken for a disk that goes to other systems, too. (On iOS its type may not say which.)
        let isOwn = ["apfs", "hfs"].contains(type)
        let most = Int64(has?.volumeMaximumFileSize ?? 0)
        // Apple shows a ":" as "/".
        self = Self(type: type, caseSensitive: has?.volumeSupportsCaseSensitiveNames ?? false, normalized: true, forbidden: isOwn ? ":" : Self.foreign,
                    reserved: !isOwn, maxFile: most > 0 && most < 1 << 50 ? most : nil, sparse: has?.volumeSupportsSparseFiles ?? false,
                    permissions: has?.volumeSupportsAccessPermissions ?? false)
        Self.lock.withLock { Self.known[key] = self }
        #elseif os(Windows)
        let volume = Self.volume(of: place)
        // What a name may not have is the system's, whatever the disk. It tells names apart by their letters only.
        self = Self(type: volume?.type ?? "unknown", caseSensitive: false, normalized: false, forbidden: Self.foreign, reserved: true,
                    maxName: volume?.maxName ?? 255, maxFile: volume?.type.hasPrefix("fat") == true ? 1 << 32 - 1 : nil, sparse: volume?.sparse ?? false, permissions: false)
        #elseif os(Android)
        // What the user's other apps see too is under /storage, and goes by rules of its own (the kernel only says "fuse"). So does
        // a folder the user picked, whose path is one the app gave it (Content.kt).
        let picked = place.path.range(of: "/files/Folders/").map { place.path[$0.upperBound...] }
        guard let shared = ["/storage/", "/sdcard", "/mnt/media_rw/"].first(where: { place.path.hasPrefix($0) }) ?? (picked != nil ? "" : nil) else {
            self = Self(type: "private", caseSensitive: true, normalized: false, forbidden: "", reserved: false, countsBytes: true, sparse: true, permissions: true)
            return
        }
        // A card or a stick goes to other systems. In the app's own folder on the phone any name can be. Elsewhere there a file
        // whose name ends with a dot could be made, but not deleted.
        let isCard = picked?.hasPrefix("card-") == true || shared == "/mnt/media_rw/" || (shared == "/storage/" && !["/storage/emulated", "/storage/self"].contains { place.path.hasPrefix($0) })
        let isOwn = !isCard && place.path.contains("/Android/data/")
        self = Self(type: isCard ? "card" : "shared", caseSensitive: false, normalized: true, forbidden: isOwn ? "" : Self.foreign, reserved: !isOwn, countsBytes: true,
                    sparse: !isCard, permissions: false)
        #else
        #if os(Linux)
        self = Self(linux: indium_fs_number(place.path))
        #else
        self = Self(type: "unknown", caseSensitive: true, normalized: false, forbidden: "", reserved: false, sparse: true, permissions: true)
        #endif
        #endif
    }

    /// Of a file system by its number (`linux/magic.h`). One that is not Linux's own is taken for a disk, or a server, that other
    /// systems read, too.
    init(linux number: UInt32) {
        let own: [UInt32: String] = [0xef53: "ext4", 0x9123_683e: "btrfs", 0x5846_5342: "xfs", 0xf2f5_2010: "f2fs", 0x2fc1_2fc1: "zfs", 0xca45_1a4e: "bcachefs",
                                     0x0102_1994: "tmpfs", 0x794c_7630: "overlay", 0x6969: "nfs"]
        if let type = own[number] {
            self = Self(type: type, caseSensitive: true, normalized: false, forbidden: "", reserved: false, countsBytes: true, sparse: true, permissions: true)
            return
        }
        let (type, caseSensitive, sparse) = switch number {
        case 0x4d44: ("vfat", false, false)
        case 0x2011_bab0: ("exfat", false, false)
        case 0x5346_544e, 0x7366_746e: ("ntfs", true, true)
        case 0xff53_4d42, 0xfe53_4d42, 0x517b: ("smb", false, false)
        case 0x6573_5546: ("fuse", true, false)
        default: ("unknown", false, false)
        }
        self = Self(type: type, caseSensitive: caseSensitive, normalized: false, forbidden: Self.foreign, reserved: true, maxFile: number == 0x4d44 ? 0xffff_ffff : nil,
                    sparse: sparse, permissions: false)
    }

    #if os(Windows)
    private typealias Volume = (type: String, maxName: Int, sparse: Bool)
    /// By the volume's root, with when it was asked: another disk may be there later.
    nonisolated(unsafe) private static var volumes: [String: (Volume, Date)] = [:]

    private static func volume(of place: URL) -> Volume? {
        var root = [WCHAR](repeating: 0, count: Int(MAX_PATH) + 1), type = root
        guard place.path.replacingOccurrences(of: "/", with: "\\").withCString(encodedAs: UTF16.self, { GetVolumePathNameW($0, &root, DWORD(root.count)) }) else { return nil }
        let key = String(decoding: root.prefix { $0 != 0 }, as: UTF16.self)
        if let (known, since) = lock.withLock({ volumes[key] }), abs(since.timeIntervalSinceNow) < 5 { return known }
        var maxName: DWORD = 0, flags: DWORD = 0
        guard GetVolumeInformationW(root, nil, 0, nil, &maxName, &flags, &type, DWORD(type.count)) else { return nil }
        let found = (String(decoding: type.prefix { $0 != 0 }, as: UTF16.self).lowercased(), Int(maxName), flags & DWORD(FILE_SUPPORTS_SPARSE_FILES) != 0)
        lock.withLock { volumes[key] = (found, Date()) }
        return found
    }
    #endif

    /// Why a name cannot be made here.
    public enum Refusal: Error, Hashable, Sendable, CustomStringConvertible {
        case character(String, Character)
        case reserved(String)
        case tooLong(String)

        public var name: String {
            switch self { case .character(let name, _), .reserved(let name), .tooLong(let name): name }
        }

        public var description: String {
            switch self {
            case .character(let name, let character): "no name can have \"\(character)\" here: \(name)"
            case .reserved(let name): "no name can be or end like this here: \"\(name)\""
            case .tooLong(let name): "the name is too long: \(name)"
            }
        }
    }

    private static let devices: Set<String> = Set(["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

    /// Throws `Refusal` when a file of this name would not be there under it.
    public func check(_ name: String) throws {
        if let bad = name.first(where: { forbidden.contains($0) || (reserved && $0.unicodeScalars.contains { $0.value < 32 }) }) { throw Refusal.character(name, bad) }
        if reserved {
            let stem = name.prefix { $0 != "." }.uppercased()
            if name.hasSuffix(".") || name.hasSuffix(" ") || Self.devices.contains(stem) { throw Refusal.reserved(name) }
        }
        if length(name) > maxName { throw Refusal.tooLong(name) }
    }

    private func length(_ name: String) -> Int { countsBytes ? name.utf8.count : name.utf16.count }

    /// A name of the app's own choosing (from an address, a title), so that it can be made here.
    public func fitting(_ name: String) -> String {
        var name = String(name.map { forbidden.contains($0) ? "_" : $0 })
        if reserved {
            while name.hasSuffix(".") || name.hasSuffix(" ") { name.removeLast() }
            if Self.devices.contains(name.prefix { $0 != "." }.uppercased()) { name = "_" + name }
        }
        if length(name) > maxName {
            // The ending stays, and there is room for the number of a second one (`FileNames.unique`).
            let stem = FileNames.stem(name), ending = name.dropFirst(stem.count)
            var short = stem
            while !short.isEmpty, length(short) + length(String(ending)) > maxName - 8 { short.removeLast() }
            name = short + ending
        }
        return name.isEmpty ? "_" : name
    }
}
