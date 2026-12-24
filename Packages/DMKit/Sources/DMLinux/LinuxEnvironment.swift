import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The Linux environment as the app keeps it (plan section 13): the backend's filesystem, the
/// image cache, and each Linux plugin's root.
///
/// Layout under `folder`: `fs/` (the backend's filesystem, a fakefs), `images/` (downloaded
/// images by hash), `tmp/` (host sockets behind the guests' unix sockets). In the guest each
/// plugin has `/c/<key>/root`, its root filesystem: the image, then the plugin's overlay on top.
public final class LinuxEnvironment: @unchecked Sendable {
    public let folder: URL
    public var catalog: LinuxImageCatalog
    public let images: LinuxImageStore
    let backend = LinuxBackend.shared
    private let lock = NSLock()
    private var preparing: [String: Task<String, Error>] = [:]
    /// Containers being closed, by the same key.
    private var closing: [String: Task<Void, Never>] = [:]

    public init(folder: URL, catalog: LinuxImageCatalog = .builtIn, session: URLSession = .shared) {
        self.folder = folder
        self.catalog = catalog
        self.images = LinuxImageStore(folder: folder.appendingPathComponent("images"), session: session)
    }

    func boot() async throws {
        let folder = self.folder
        try await backend.run { [backend] in
            try backend.boot(folder: folder.appendingPathComponent("fs"), temporary: folder.appendingPathComponent("tmp"))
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

    struct Stamp: Codable, Equatable {
        var image: String
        var overlay: String?
    }

    /// Makes the plugin's root match its image and overlay, importing it again when either
    /// changed, and returns its guest path. What a container wrote in its root stays until then
    /// (this document's proposal was a layer thrown away at each stop; the fork has no union
    /// filesystem yet).
    func prepareRoot(key: String, image reference: String, overlay: URL?, stamp: URL) async throws -> String {
        let task: Task<String, Error> = lock.withLock {
            if let running = preparing[key] { return running }
            let task = Task { try await self.makeRoot(key: key, reference: reference, overlay: overlay, stampFile: stamp) }
            preparing[key] = task
            return task
        }
        defer { lock.withLock { preparing[key] = nil } }
        return try await task.value
    }

    /// A plugin's containers follow one another: they share the root, its mounts and the port. The next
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

    private func makeRoot(key: String, reference: String, overlay: URL?, stampFile: URL) async throws -> String {
        try await boot()
        let image = try catalog.image(for: reference)
        let root = "/c/\(key)/root"
        var stamp = Stamp(image: image.sha256, overlay: nil)
        if let overlay {
            guard FileManager.default.fileExists(atPath: overlay.path) else {
                throw UserFacingError(L("The plug-in lacks \(overlay.lastPathComponent)"))
            }
            stamp.overlay = try LinuxImageStore.digest(overlay).1
        }
        let old = (try? Data(contentsOf: stampFile)).flatMap { try? JSONDecoder().decode(Stamp.self, from: $0) }
        if old != stamp {
            let file = try await images.file(for: image)
            try await backend.run { [backend] in
                try backend.removeTree(root)
                try backend.importArchive(file, into: root)
                if let overlay { try backend.importArchive(overlay, into: root) }
            }
            try FileManager.default.createDirectory(at: stampFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(stamp).write(to: stampFile, options: .atomic)
        }
        try await backend.run { [backend] in try backend.prepareRoot(root) }
        return root
    }

    /// Forgets a removed plugin's root.
    public func removeRoot(key: String, stamp: URL) async {
        try? FileManager.default.removeItem(at: stamp)
        guard (try? await boot()) != nil else { return }
        _ = try? await backend.run { [backend] in try backend.removeTree("/c/\(key)") }
    }
}
