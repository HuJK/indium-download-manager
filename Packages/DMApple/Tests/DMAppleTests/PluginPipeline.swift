import DMCore
import DMMedia
@testable import DMApple
import DMRuntime
import DMWeb
import DMTestSupport
import Foundation

/// The app's plugin path for end-to-end tests: install (the Gopeed conversion runs here), ask the engines what an address
/// is, one task of it, and the real engines: URLSession for plain links, the Task the Gopeed extensions share with subtasks.
@MainActor
final class PluginPipeline {
    let layout: StorageLayout
    let store: TaskStore
    let coordinator: TaskCoordinator
    let registry: PluginRegistry
    let blobs: GopeedBlobRegistry
    let web = WebKitEngine()
    private(set) lazy var pages = PluginWebPages(web)
    private let urlEngine: URLSessionEngine
    private let transfers: BackgroundTransferService
    private(set) var usedProfiles: [UUID] = []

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
        let gopeed = GopeedEngine(store: store, blobs: blobs) { [unowned self] in self.registry.gopeedExtensions.compactMap(self.host) }
        gopeed.coordinator = coordinator
        coordinator.register(gopeed)
        coordinator.register(ContentEngine(store: store, layout: layout))
        let streams = StreamEngine(store: store, tools: AppleStreamTools(media: FFmpeg()))
        streams.coordinator = coordinator
        coordinator.register(streams)
        coordinator.pluginRules = { [unowned self] _ in [.shared(self.registry.gopeedExtensions.map(\.firewall))] }
    }

    /// Installs an extension folder as the app does, with these setting values, and registers its engine.
    func install(_ directory: URL, settings: [String: JSONValue] = [:]) throws -> InstalledPlugin {
        let plugin = try registry.install(from: directory, namespace: "local")
        for (name, value) in settings { try! registry.setSetting(name, value: value, for: plugin.id) }
        coordinator.declare(.gopeed(registry.gopeedExtensions))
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
            logger: PluginLogger { print("[\(plugin.id)] \($0.level.rawValue): \($0.text.prefix(600))") },
            hostVersion: "0.4.0", blobs: blobs, media: FFmpeg(), webViews: pages, webProfile: profile)
    }

    /// As the new-task window does it, with the first `limit` files ticked.
    func add(_ url: URL, limit: Int = .max) async throws -> (plan: EnginePlan, task: UUID) {
        let plan = try await coordinator.workOut(EngineOffer(TaskRequest(url: url)))
        let new = try NewTask([(plan, Set(plan.files.indices.prefix(limit)))], source: TaskSource(originURL: url))
        try coordinator.add(new)
        return (plan, new.task.id)
    }

    /// Waits until every file is there, or failed.
    func wait(_ id: UUID, seconds: TimeInterval = 600) async throws -> DownloadTask {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            guard let task = store.task(id) else { throw UserFacingError("the task is gone") }
            if task.entries.allSatisfy({ [.completed, .failed].contains($0.state) }) { return task }
            guard Date() < deadline else { throw UserFacingError("timed out") }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    func file(_ entry: TaskEntry) -> URL? {
        entry.savedPath.map { layout.downloadsRoot.appendingPathComponent($0) }
    }
}
