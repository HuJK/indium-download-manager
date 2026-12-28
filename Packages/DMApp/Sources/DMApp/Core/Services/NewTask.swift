import Foundation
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
    /// The lines of a text: each is one address; nil for a line that is none. Whether anybody takes it is not looked at here.
    func parseLines(_ text: String) -> [(line: String, url: URL?)] { LinkText.lines(text).map { ($0, address($0)) } }

    private func address(_ text: String) -> URL? {
        guard let url = LinkText.url(text), let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "http" || scheme == "https" { return url.host == nil ? nil : url }
        // "example.com:80/a" begins like an address, too.
        return LinkText.scheme(of: text) != nil || coordinator.takesLinks(like: url) ? url : nil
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
            return showBanner((coordinator.refusal(of: .picked(name), file: name) ?? EngineSelectionError.noEngine).localizedDescription)
        }
        Task {
            do {
                let folder = Self.pickedFolder.appendingPathComponent(UUID().uuidString, isDirectory: true), copy = folder.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try await platform.copy(picked: url, to: copy)
                shell.showDownloads()
                presentNewTask(NewTaskRequest(subject: .file(try PickedFile(copy, engine: engine.ref, type: platform.mediaType(of: copy.pathExtension)))))
            } catch {
                showBanner(error.localizedDescription)
            }
        }
    }

    // MARK: Tasks of a plug-in (`indium.tasks.create` is in TaskHandles.swift)

    /// `indium.tasks.mine()`: the tasks this plug-in made, or that run on its engine.
    func tasksSummary(of plugin: InstalledPlugin) -> [PluginTaskSummary] {
        store.tasks.filter { $0.source.pluginID == plugin.id || $0.engine.id == plugin.id }.map(PluginTaskSummary.init)
    }
}
