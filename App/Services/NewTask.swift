import Foundation
import UniformTypeIdentifiers
import DMCore
import DMRuntime

/// Opens the new-task window: every task is made there (user decision 2026-12-23).
struct NewTaskRequest: Identifiable {
    enum Subject {
        /// Links, one per line, which the user goes on writing.
        case links(String)
        /// One request of a page's or a plug-in's, filled in. The user may change it; or the task takes over what the page
        /// has of it already.
        case request(EngineOffer, held: HeldResponse?)
        /// A file the user picked.
        case file(PickedFile)
        /// What a plug-in made up itself, on the engine it named: its files, or a handle.
        case plan(EnginePlan)
    }

    let id = UUID()
    var subject = Subject.links("")
    var source: TaskSource?
    /// The engine it starts with; nil: "Automatic".
    var engine: String?
    /// The task's name it starts with; nil: the file's.
    var title: String?
    /// One file is all there will be.
    var oneFile = false
    /// The plug-in that goes on with the task afterwards (a daemon's folder task).
    var managedBy: String?
    /// Runs once, when the window closes, with the tasks it made.
    var onClose: (@MainActor ([UUID]) -> Void)?

    private var handle: (any TaskHandle)? {
        switch subject {
        case .links, .file: nil
        case .request(_, let held): held
        case .plan(let plan): plan.handle
        }
    }
    /// What it is about is no more.
    @MainActor var isGone: Bool { handle?.gone != nil }

    /// It never came on screen.
    @MainActor func cancel() {
        handle?.release()
        if case .file(let file) = subject { file.release() }
        onClose?([])
    }
}

extension AppModel {
    /// The lines of a text: each is one address; nil for a line that is none the app can take (http, https, magnet, ed2k,
    /// or a scheme an enabled plug-in accepts).
    static func parseLines(_ text: String, schemes: Set<String> = []) -> [(line: String, url: URL?)] {
        LinkText.lines(text).map { ($0, downloadableURL($0, schemes: schemes)) }
    }

    static func downloadableURL(_ text: String, schemes: Set<String> = []) -> URL? {
        guard let url = LinkText.url(text), let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == Ed2kLink.scheme { return url }
        if scheme == "magnet" { return text.lowercased().hasPrefix("magnet:?") ? url : nil }
        if schemes.contains(scheme) { return url }
        guard scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }

    /// Link schemes enabled plug-ins take besides http, https, magnet and ed2k (`accepts.schemes`).
    var pluginSchemes: Set<String> {
        Set(plugins.enabledPlugins.flatMap { $0.manifest.accepts?.schemes ?? [] }.map { $0.lowercased() })
            .subtracting(["http", "https", "magnet", Ed2kLink.scheme, "blob", "data", "file", "javascript", "about"])
    }

    /// Why this edition has nobody for an address, or for a file; nil: nothing speaks against it.
    func refusal(of request: TaskRequest, engines: [EngineDeclaration]) -> UserFacingError? {
        guard engines.first?.ref.id.hasPrefix("builtin/") != false else { return nil }
        if let refusal = BuildFlavor.refusal(of: request.url) { return refusal }
        let url = request.url
        guard url.scheme?.lowercased() == "magnet" || url.pathExtension.lowercased() == "torrent" || (request.pickedFile as NSString?)?.pathExtension.lowercased() == "torrent",
              !coordinator.isRegistered(.libtorrent) else { return nil }
        // Not the web page's file instead, which nobody could open.
        return BuildFlavor.hasBitTorrent ? UserFacingError(L("The BitTorrent engine couldn't start")) : BuildFlavor.bitTorrentUnavailable
    }

    // MARK: Files

    /// The endings some engine takes: with none there is no button to pick a file.
    var fileEndings: [String] {
        Array(Set(coordinator.selector.declarations.filter { coordinator.isRegistered($0.ref) }.flatMap(\.extensions))).sorted()
    }

    private nonisolated static var pickedFolder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Picked", isDirectory: true) }

    /// What an earlier run of the app left.
    static func removePickedFiles() { try? FileManager.default.removeItem(at: pickedFolder) }

    /// The new-task window with a file: one the user picked, or opened with the app. It is copied first; the original is
    /// left alone.
    func openFile(_ url: URL) {
        let name = FileNames.sanitize(url.lastPathComponent, fallback: "file")
        let engines = coordinator.engines(for: .picked(name), file: name)
        guard let engine = engines.first else {
            let refusal = refusal(of: .picked(name), engines: []) ?? UserFacingError(L("No plug-in takes files like \"\(name)\""))
            return showBanner(refusal.localizedDescription)
        }
        Task {
            do {
                let copy = try await Task.detached(priority: .userInitiated) { try Self.copy(url, named: name) }.value
                selectedTab = .downloads
                runningPlugin = nil
                presentNewTask(NewTaskRequest(subject: .file(try PickedFile(copy, engine: engine.ref, type: UTType(filenameExtension: copy.pathExtension)?.preferredMIMEType))))
            } catch {
                showBanner(error.localizedDescription)
            }
        }
    }

    private nonisolated static func copy(_ url: URL, named name: String) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let folder = pickedFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(name)
        // Another app may be writing it, or it is not on the device yet.
        var failure: NSError?, result = Result<Void, Error>.success(())
        NSFileCoordinator().coordinate(readingItemAt: url, error: &failure) { place in
            result = Result { try FileManager.default.copyItem(at: place, to: copy) }
        }
        if let failure { throw failure }
        try result.get()
        return copy
    }

    // MARK: Tasks of a plug-in (`indium.tasks.create` is in TaskHandles.swift)

    /// `indium.tasks.mine()`: the tasks this plug-in made, or that run on its engine.
    func tasksSummary(of plugin: InstalledPlugin) -> [PluginTaskSummary] {
        store.tasks.filter { $0.source.pluginID == plugin.id || $0.engine.id == plugin.id }.map(PluginTaskSummary.init)
    }
}
