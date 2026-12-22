import DMCore
@testable import DMApple
import DMRuntime
import Foundation

/// The app's plugin path for end-to-end tests: install (the Gopeed conversion runs here), resolve
/// with the operation logic, a task per file on the engine the plugin names (or the best one), and
/// the real engines: URLSession for plain links, the plugin's own engine with delegated transfers.
@MainActor
final class PluginPipeline {
    let layout: StorageLayout
    let store: TaskStore
    let coordinator: TaskCoordinator
    let registry: PluginRegistry
    let blobs: GopeedBlobRegistry
    let pages = PluginWebPages()
    private let urlEngine: URLSessionEngine
    private let transfers: BackgroundTransferService
    private(set) var usedProfiles: [UUID] = []
    private var operations: PluginOperations!

    init(root: URL, name: String) {
        layout = StorageLayout(downloadsRoot: root.appendingPathComponent("Docs"), supportRoot: root.appendingPathComponent("Support"))
        store = TaskStore(fileURL: layout.tasksFile)
        coordinator = TaskCoordinator(store: store, layout: layout)
        registry = PluginRegistry(layout: layout, builtinDirectory: nil)
        blobs = GopeedBlobRegistry(directory: root.appendingPathComponent("blobs"))
        urlEngine = URLSessionEngine(store: store, layout: layout, identifier: name, background: false)
        transfers = BackgroundTransferService(ledger: TransferLedger(fileURL: nil), identifier: name + ".transfers",
                                              stagingDir: layout.stagingDir, background: false)
        coordinator.register(urlEngine)
        coordinator.transfers = transfers
        operations = PluginOperations(registry: registry, gopeedHost: { [unowned self] in self.host($0) },
                                      context: { [unowned self] plugin in
            PluginScriptContext(plugin: plugin, settings: self.registry.settingValues(for: plugin.id),
                                storage: self.registry.storage(for: plugin.id),
                                logger: { level, message in print("[\(plugin.id)] \(level.rawValue): \(message.prefix(400))") })
        })
    }

    /// Installs an extension folder as the app does, with these setting values, and registers its engine.
    func install(_ directory: URL, settings: [String: JSONValue] = [:]) throws -> InstalledPlugin {
        let plugin = try registry.install(from: directory, namespace: "local")
        for (name, value) in settings { registry.setSetting(name, value: value, for: plugin.id) }
        if let declaration = EngineDeclaration.plugin(plugin), let ref = plugin.engineRef {
            let engine = GopeedEngine(ref: ref, store: store, blobs: blobs) { [unowned self] in self.host(plugin) }
            engine.coordinator = coordinator
            coordinator.register(engine, declaration: declaration)
        }
        return plugin
    }

    func host(_ plugin: InstalledPlugin) -> GopeedExtensionHost? {
        guard let manifest = GopeedManifest(converted: plugin.manifest) else { return nil }
        let profile = registry.webDataStoreID(for: plugin.id)
        if !usedProfiles.contains(profile) { usedProfiles.append(profile) }
        return GopeedExtensionHost(
            directory: plugin.directory, manifest: manifest,
            settingOverrides: registry.settingValues(for: plugin.id).mapValues(\.any),
            storage: registry.storage(for: plugin.id), network: plugin.networkPolicy,
            logger: { level, message in print("[\(plugin.id)] \(level.rawValue): \(message.prefix(600))") },
            hostVersion: "0.4.0", blobs: blobs, muxer: AVFoundationMuxer(), webViews: pages, webProfile: profile)
    }

    /// As `AppModel.addURL`. Returns the new tasks, the first `limit` files only.
    func add(_ url: URL, limit: Int = .max) async throws -> (resolution: PluginResolution, tasks: [UUID]) {
        let request = TaskRequest(url: url)
        guard var resolution = try await operations.resolve(request) else {
            throw UserFacingError("no plugin resolved \(url)")
        }
        resolution.resource.files = Array(resolution.resource.files.prefix(limit))
        let files = resolution.resource.files
        let batch = try TaskBatch.from(resolution.resource, source: TaskSource(originURL: url), fallbackTitle: "download") { file in
            let index = files.firstIndex(of: file) ?? 0
            let choice: EngineChoice = resolution.engine(for: index).map { .named($0) } ?? .auto
            guard case .chosen(let ref) = try self.coordinator.select(choice, for: [file.request]) else {
                throw EngineSelectionError.noEngine
            }
            return ref
        }
        coordinator.add(batch)
        return (resolution, batch.tasks.map(\.id))
    }

    /// Waits until every task completed or failed.
    func wait(_ ids: [UUID], seconds: TimeInterval = 600) async throws -> [DownloadTask] {
        let deadline = Date().addingTimeInterval(seconds)
        while ids.compactMap({ store.task($0) }).contains(where: { t in
            !t.entries.allSatisfy { [.completed, .failed].contains($0.state) } }) {
            guard Date() < deadline else { throw UserFacingError("timed out") }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        return ids.compactMap { store.task($0) }
    }

    func file(_ entry: TaskEntry) -> URL? {
        entry.savedPath.map { layout.downloadsRoot.appendingPathComponent($0) }
    }
}
