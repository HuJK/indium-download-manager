import Foundation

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
    /// In UTF-16 units, as Apple's and Microsoft's file systems count.
    public var maxName: Int
    /// In UTF-8, as Linux and Android count; nil: they do not count here.
    public var maxNameBytes: Int?
    /// Nil: larger than any disk.
    public var maxFile: Int64?
    /// Holes take no room.
    public var sparse: Bool
    public var permissions: Bool

    public init(type: String, caseSensitive: Bool, normalized: Bool, forbidden: String, reserved: Bool, maxName: Int = 255, maxNameBytes: Int? = nil, maxFile: Int64? = nil, sparse: Bool,
                permissions: Bool) {
        self.type = type
        self.caseSensitive = caseSensitive
        self.normalized = normalized
        self.forbidden = forbidden
        self.reserved = reserved
        self.maxName = maxName
        self.maxNameBytes = maxNameBytes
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
        var place = folder.standardizedFileURL
        while !FileManager.default.fileExists(atPath: place.path), place.path != "/" { place.deleteLastPathComponent() }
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
        #elseif os(Android)
        // What the user's other apps see too is under /storage, and goes by rules of its own (the kernel only says "fuse").
        guard let shared = ["/storage/", "/sdcard", "/mnt/media_rw/"].first(where: { place.path.hasPrefix($0) }) else {
            self = Self(type: "private", caseSensitive: true, normalized: false, forbidden: "", reserved: false, maxNameBytes: 255, sparse: true, permissions: true)
            return
        }
        // A card or a stick goes to other systems. In the app's own folder on the phone any name can be.
        let isCard = shared == "/mnt/media_rw/" || (shared == "/storage/" && !["/storage/emulated", "/storage/self"].contains { place.path.hasPrefix($0) })
        let isOwn = !isCard && place.path.contains("/Android/data/")
        self = Self(type: isCard ? "card" : "shared", caseSensitive: false, normalized: true, forbidden: isOwn ? "" : Self.foreign, reserved: isCard, maxNameBytes: 255,
                    sparse: !isCard, permissions: false)
        #else
        self = Self(type: "unknown", caseSensitive: true, normalized: false, forbidden: "", reserved: false, maxNameBytes: 255, sparse: true, permissions: true)
        #endif
    }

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
        if isTooLong(name, spare: 0) { throw Refusal.tooLong(name) }
    }

    private func isTooLong(_ name: String, spare: Int) -> Bool { name.utf16.count > maxName - spare || name.utf8.count > (maxNameBytes ?? .max) - spare }

    /// A name of the app's own choosing (from an address, a title), so that it can be made here.
    public func fitting(_ name: String) -> String {
        var name = String(name.map { forbidden.contains($0) ? "_" : $0 })
        if reserved {
            while name.hasSuffix(".") || name.hasSuffix(" ") { name.removeLast() }
            if Self.devices.contains(name.prefix { $0 != "." }.uppercased()) { name = "_" + name }
        }
        // What it ends with says what it is; and " (2)" has to have room.
        if isTooLong(name, spare: 8) {
            var stem = FileNames.stem(name)
            let ending = name.dropFirst(stem.count)
            while !stem.isEmpty, isTooLong(stem + ending, spare: 8) { stem.removeLast() }
            name = stem.trimmingCharacters(in: .whitespaces) + ending
        }
        return name.isEmpty ? "_" : name
    }
}
