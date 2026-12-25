import DMCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The Linux environment as the app keeps it (plan section 13, "how the Linux root is stored"). Under `folder`:
///
/// - `images/<sha256>.erofs`, `plugins/<sha256>.erofs`: the read-only layers, named after the archive each was made of; one
///   for all plugins that use it.
/// - `storage/<key>/`: a plugin's own. `root/` holds what its programs wrote over the layers, `volumes/<name>/` its volumes
///   (`runtime.volumes`), `root.json` says which layers `root/` belongs to.
/// - `tmp/`: host sockets behind the guests' unix sockets.
///
/// Everything written stays until the image or the plugin's overlay changes: then `root/` starts anew, as in Docker, and only
/// the volumes and `/indium/data` stay.
public final class LinuxEnvironment: @unchecked Sendable {
    public let folder: URL
    public var catalog: LinuxImageCatalog
    public let images: LinuxImageStore
    let backend = LinuxBackend.shared
    private let lock = NSLock()
    /// Containers being closed, by their plugin's key.
    private var closing: [String: Task<Void, Never>] = [:]
    /// Layers a root is being made of right now.
    private var held: [Layers] = []

    public init(folder: URL, catalog: LinuxImageCatalog = .builtIn, session: URLSession = .shared) {
        self.folder = folder
        self.catalog = catalog
        self.images = LinuxImageStore(folder: folder.appendingPathComponent("images"), session: session)
    }

    func boot() async throws {
        let temporary = folder.appendingPathComponent("tmp")
        try await backend.run { [backend] in
            try backend.boot(temporary: temporary)
            backend.watchNetwork()
        }
    }

    /// The app is in front again: running containers need their name server back, and, if the app was suspended,
    /// the sockets iOS may have taken back.
    public func resume(afterSuspension: Bool = false) {
        Task {
            try? await backend.run { [backend] in
                if afterSuspension { backend.socketsMayBeTakenBack() }
                backend.watchNetwork()
            }
        }
    }

    /// The app may be suspended soon, and ended without a word.
    public func save() { Task { try? await backend.run { [backend] in backend.save() } } }

    // MARK: Roots

    private struct Layers: Codable, Equatable {
        /// The archives' hashes.
        var image: String
        var overlay: String?
    }

    private var plugins: URL { folder.appendingPathComponent("plugins") }
    private func storage(_ key: String) -> URL { folder.appendingPathComponent("storage").appendingPathComponent(key) }

    /// Opens a plugin's root and returns where it is in the backend. `close` it when its processes are gone.
    /// - volumes: folders that outlive an update of the image or the overlay.
    func open(key: String, image reference: String, overlay: URL? = nil, volumes: [String] = [], log: PluginLogger? = nil) async throws -> String {
        try await boot()
        let image = try catalog.image(for: reference)
        var layers = Layers(image: image.sha256)
        if let overlay {
            guard FileManager.default.fileExists(atPath: overlay.path) else {
                throw UserFacingError(L("The plug-in lacks \(overlay.lastPathComponent)"))
            }
            layers.overlay = try LinuxImageStore.digest(overlay).1
        }
        let wanted = layers
        lock.withLock { held.append(wanted) }
        defer { lock.withLock { if let i = held.firstIndex(of: wanted) { held.remove(at: i) } } }

        let base = try await images.layer(for: image)
        var files = [base]
        if let overlay, let hash = layers.overlay {
            let layer = plugins.appendingPathComponent(hash + ".erofs")
            try LinuxImageStore.make(layer, of: overlay)
            files.insert(layer, at: 0)
        }
        let storage = storage(key), store = storage.appendingPathComponent("root"), stamp = storage.appendingPathComponent("root.json")
        let fm = FileManager.default
        if (try? Data(contentsOf: stamp)).flatMap({ try? JSONDecoder().decode(Layers.self, from: $0) }) != layers {
            if files.count > 1 { try LinuxBackend.checkLayers(files[0], over: base) }
            tell(log, "the plug-in or its image changed", LinuxBackend.files(in: store, isRoot: true, limit: Self.told + 1))
            // In this order: a stamp must never be there for another's files.
            if fm.fileExists(atPath: store.path) { try fm.removeItem(at: store) }
            try fm.createDirectory(at: storage, withIntermediateDirectories: true)
            try JSONEncoder().encode(layers).write(to: stamp, options: .atomic)
        }
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        let root = "/c/\(key)", places = try volumeStores(volumes, in: storage.appendingPathComponent("volumes"), log)
        try await backend.run { [backend, files] in
            let fm = FileManager.default
            try backend.openRoot(root, store: store, layers: files)
            do {
                for (path, place) in places {
                    if !fm.fileExists(atPath: place.path) {
                        let part = place.appendingPathExtension("part")
                        if fm.fileExists(atPath: part.path) { try fm.removeItem(at: part) }
                        try fm.createDirectory(at: part, withIntermediateDirectories: true)
                        try backend.fillVolume(path, in: root, store: part)
                        try fm.moveItem(at: part, to: place)
                    }
                    try backend.openVolume(path, in: root, store: place)
                }
            } catch {
                try? backend.closeRoot(root)
                throw error
            }
        }
        return root
    }

    /// Where each volume is, the outer ones first; those no longer declared go.
    private func volumeStores(_ volumes: [String], in folder: URL, _ log: PluginLogger?) throws -> [(String, URL)] {
        let fm = FileManager.default
        let places = Set(volumes).sorted { ($0.count, $0) < ($1.count, $1) }.map { path in
            (path, folder.appendingPathComponent(SHA256.hash(data: Data(path.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()))
        }
        let names = Set(places.map(\.1.lastPathComponent))
        for old in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where !names.contains(old.lastPathComponent) {
            if old.pathExtension.isEmpty { tell(log, "a volume is not declared any more", LinuxBackend.files(in: old, isRoot: false, limit: Self.told + 1)) }
            try fm.removeItem(at: old)
        }
        return places
    }

    /// How many of the files that went the log names.
    private static let told = 20

    private func tell(_ log: PluginLogger?, _ why: String, _ files: [String]) {
        // The app makes these at each start.
        let files = files.filter { $0 != "/etc/resolv.conf" && !$0.hasPrefix("/dev/") && !$0.hasPrefix("/tmp/") }.sorted()
        guard !files.isEmpty else { return }
        log?(.info, "\(why); cleared: " + files.prefix(Self.told).joined(separator: ", ") + (files.count > Self.told ? ", ..." : ""))
    }

    /// Unmounts a root whose processes are gone. The last of them may need a moment to let go of it.
    func close(root: String) async -> Bool {
        for _ in 0..<50 {
            if (try? await backend.run({ [backend] in try backend.closeRoot(root) })) != nil { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// A plugin's containers follow one another: they share the root and its mounts. The next
    /// one starts after the last one is gone.
    func close(key: String, _ work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            let before = closing[key]
            closing[key] = Task.detached {
                await before?.value
                await work()
            }
        }
    }

    func waitUntilClosed(key: String) async {
        await lock.withLock { closing[key] }?.value
    }

    /// Removes the storage of plugins that are gone, and layers no root is made of.
    /// - states: the folder of all plugins' states; a plugin without one there is gone.
    public func clean(states: URL) async {
        let fm = FileManager.default
        func names(_ folder: URL) -> [String] { (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] }
        for key in names(folder.appendingPathComponent("storage")) where !fm.fileExists(atPath: states.appendingPathComponent(key).path) {
            await waitUntilClosed(key: key)
            try? fm.removeItem(at: storage(key))
        }
        let used = lock.withLock { held } + names(folder.appendingPathComponent("storage")).compactMap { key in
            (try? Data(contentsOf: storage(key).appendingPathComponent("root.json"))).flatMap { try? JSONDecoder().decode(Layers.self, from: $0) }
        }
        let layers = Set(used.map(\.image) + used.compactMap(\.overlay))
        for place in [images.folder, plugins] {
            for name in names(place) where !layers.contains(String(name.prefix { $0 != "." })) { try? fm.removeItem(at: place.appendingPathComponent(name)) }
        }
        for name in names(folder) where !["images", "plugins", "storage", "tmp"].contains(name) { try? fm.removeItem(at: folder.appendingPathComponent(name)) }
    }
}
