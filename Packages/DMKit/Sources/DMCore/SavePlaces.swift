import Foundation

/// Folders outside the app's own space that the user picked to save in: on an external disk, in another app. The app may
/// use one from then on, by its bookmark; it may be gone for a while (the disk is unplugged).
///
/// Everything of a task that saves there is on that disk, also what is not finished: in `.indium/<the place's id>` beside its files.
public final class SavePlaces: @unchecked Sendable {
    public struct Place: Codable, Hashable, Identifiable, Sendable {
        public var id: UUID
        /// "T7", or "T7 > Movies" for a folder of it.
        public var name: String
        var bookmark: Data
    }

    /// Where unfinished files are, inside the place.
    static let unfinished = ".indium"
    /// A path nothing can be made at: what is asked of a place that is not there fails.
    #if os(Windows)
    static let nowhere = URL(fileURLWithPath: "C:/<not connected>", isDirectory: true)
    #else
    static let nowhere = URL(fileURLWithPath: "/dev/null/not-connected", isDirectory: true)
    #endif
    /// How long a place that was not there is taken not to be, before it is looked for again.
    static let patience: TimeInterval = 2

    private let file: URL?
    private let lock = NSRecursiveLock()
    private var places: [Place]
    /// Those that are open: the app holds the right to use them.
    private var opened: [UUID: URL] = [:]
    private var missed: [UUID: Date] = [:]
    /// Taken for not connected (tests).
    var unplugged: Set<UUID> = []

    /// - Parameter file: where they are remembered; nil: nowhere (tests).
    public init(file: URL?) {
        self.file = file
        places = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Place].self, from: $0) } ?? []
    }

    public var all: [Place] { lock.withLock { places } }
    public func name(_ id: UUID) -> String { lock.withLock { places.first { $0.id == id }?.name } ?? "?" }

    /// Remembers a folder the user just picked. Throws when nothing can be written there.
    /// - Parameter writing: false: it is only to be read.
    @discardableResult
    public func add(_ folder: URL, writing: Bool = true) throws -> Place {
        let isOpen = Self.begin(folder)
        do {
            #if canImport(Darwin)
            // Every unfinished piece would go to the cloud.
            if try folder.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem == true { throw UserFacingError(L("Folders in iCloud Drive can't be used")) }
            #endif
            // A disk another system wrote may be one that can only be read (NTFS).
            if writing {
                let trial = folder.appendingPathComponent(".indium-\(UUID().uuidString)")
                do { try Data().write(to: trial) } catch { throw UserFacingError(L("This folder can't be written to")) }
                try? FileManager.default.removeItem(at: trial)
            }
            return try lock.withLock {
                let path = folder.resolvingSymlinksInPath().path
                if let known = places.first(where: { url($0.id)?.resolvingSymlinksInPath().path == path }) {
                    if isOpen { Self.end(folder) }
                    return known
                }
                let place = Place(id: UUID(), name: Self.name(of: folder), bookmark: try Self.bookmark(folder))
                places.append(place)
                opened[place.id] = folder
                save()
                return place
            }
        } catch {
            if isOpen { Self.end(folder) }
            throw error
        }
    }

    public func remove(_ id: UUID) {
        lock.withLock {
            places.removeAll { $0.id == id }
            if let folder = opened.removeValue(forKey: id) { Self.end(folder) }
            save()
        }
    }

    /// The folder; nil while it is not there.
    public func url(_ id: UUID) -> URL? {
        lock.withLock {
            if unplugged.contains(id) { return nil }
            if let folder = opened[id] {
                if Self.isFolder(folder) { return folder }
                Self.end(folder)
                opened[id] = nil
            }
            guard let index = places.firstIndex(where: { $0.id == id }) else { return nil }
            if let last = missed[id], Date().timeIntervalSince(last) < Self.patience { return nil }
            guard let (folder, isStale) = Self.find(places[index].bookmark) else {
                missed[id] = Date()
                return nil
            }
            let isOpen = Self.begin(folder)
            guard Self.isFolder(folder) else {
                if isOpen { Self.end(folder) }
                missed[id] = Date()
                return nil
            }
            opened[id] = folder
            missed[id] = nil
            if isStale, let bookmark = try? Self.bookmark(folder) {
                places[index].bookmark = bookmark
                save()
            }
            return folder
        }
    }

    private func save() {
        guard let file else { return }
        Records.shared.keep(places, in: file)
    }

    #if canImport(Darwin)
    // On a Mac the right to use a folder has to be asked for with the bookmark; on iOS every one has it.
    #if os(macOS)
    private static let making: URL.BookmarkCreationOptions = [.withSecurityScope], finding: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutMounting, .withoutUI]
    #else
    private static let making: URL.BookmarkCreationOptions = [], finding: URL.BookmarkResolutionOptions = [.withoutMounting, .withoutUI]
    #endif
    private static func bookmark(_ folder: URL) throws -> Data { try folder.bookmarkData(options: making) }
    private static func find(_ bookmark: Data) -> (URL, isStale: Bool)? {
        var isStale = false
        // Looking for a server's folder must not connect to it.
        guard let folder = try? URL(resolvingBookmarkData: bookmark, options: finding, bookmarkDataIsStale: &isStale) else { return nil }
        return (folder, isStale)
    }
    #else
    /// Where they all are, connected or not.
    public var paths: [String] { lock.withLock { places.map { String(decoding: $0.bookmark, as: UTF8.self) } } }

    // There are none: the path has to do.
    private static func bookmark(_ folder: URL) throws -> Data { Data(folder.path.utf8) }
    private static func find(_ bookmark: Data) -> (URL, isStale: Bool)? { (URL(fileURLWithPath: String(decoding: bookmark, as: UTF8.self), isDirectory: true), false) }
    #endif

    private static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private static func name(of folder: URL) -> String {
        #if canImport(Darwin)
        let values = try? folder.resourceValues(forKeys: [.localizedNameKey, .volumeLocalizedNameKey, .volumeIsInternalKey, .isVolumeKey])
        let own = values?.localizedName ?? folder.lastPathComponent
        if values?.isVolume != true, values?.volumeIsInternal == false, let disk = values?.volumeLocalizedName { return disk + " \u{203A} " + own }
        return own
        #else
        return folder.lastPathComponent
        #endif
    }

    private static func begin(_ url: URL) -> Bool {
        #if canImport(Darwin)
        url.startAccessingSecurityScopedResource()
        #else
        false
        #endif
    }

    private static func end(_ url: URL) {
        #if canImport(Darwin)
        url.stopAccessingSecurityScopedResource()
        #endif
    }
}

/// Where to save: a folder under the downloads root, or under a place elsewhere.
public struct SaveSpot: Hashable, Sendable {
    /// Of `SavePlaces`; nil: the downloads root.
    public var outside: UUID?
    /// Relative to that; nil: right there.
    public var directory: String?

    public init(outside: UUID? = nil, directory: String? = nil) {
        self.outside = outside
        self.directory = directory
    }

    /// As it is remembered: "Movies/2026", or "<place>:Movies/2026".
    public init(text: String) {
        let colon = text.firstIndex(of: ":")
        outside = colon.flatMap { UUID(uuidString: String(text[..<$0])) }
        let path = outside == nil ? text[...] : text[text.index(after: colon!)...]
        directory = path.isEmpty ? nil : String(path)
    }

    public var text: String { (outside.map { $0.uuidString + ":" } ?? "") + (directory ?? "") }
}

extension StorageLayout {
    /// Why nothing more of a task can be written now; nil: it can.
    public func obstacle(_ task: DownloadTask) -> DiskObstacle? {
        if let place = task.outside, places.url(place) == nil { return .gone(places.name(place)) }
        let folder = root(for: task), left = task.entries.filter { $0.savedPath == nil && $0.state != .completed }
        if let most = FolderAbilities(of: folder).maxFile, let big = left.first(where: { ($0.knownBytes ?? 0) > most }) { return .tooLarge(big.name, most) }
        let needed = left.reduce(Int64(0)) { $0 + max(0, ($1.knownBytes ?? 0) - $1.receivedBytes) }
        if needed > 0, let room = Self.room(at: folder), needed > room { return .full(needed: needed, room: room) }
        return nil
    }

    /// What can still be written to the disk a folder is on.
    static func room(at folder: URL) -> Int64? {
        let place = folder.nearestThere
        #if canImport(Darwin)
        // The system makes room on its own disk for what matters; for others this is 0.
        let values = try? place.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let room = values?.volumeAvailableCapacityForImportantUsage, room > 0 { return room }
        return values?.volumeAvailableCapacity.map(Int64.init)
        #else
        return (try? FileManager.default.attributesOfFileSystem(forPath: place.path)[.systemFreeSize] as? NSNumber)?.int64Value
        #endif
    }
}

/// Why a task cannot go on for its disk's sake.
public enum DiskObstacle: Equatable {
    /// The place's name.
    case gone(String)
    /// The file, and the most its disk takes.
    case tooLarge(String, Int64)
    case full(needed: Int64, room: Int64)

    public var message: String {
        func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        return switch self {
        case .gone(let name): L("\"\(name)\" isn't connected")
        case .tooLarge(let name, let most): L("\"\(name)\" is too large for this disk, which takes files up to \(size(most))")
        case .full(let needed, let room): L("Not enough space: \(size(needed)) needed, \(size(room)) left")
        }
    }
}
