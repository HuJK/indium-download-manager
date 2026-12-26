import DMCore
import DMRuntime
import DMWeb
import Foundation
import TorrentKit

/// What a task's page has besides its files (App/UI/TaskDetailView.swift, RecordingSection.swift): above them, and below.
@MainActor
extension Bridge {
    func groups(above task: DownloadTask) -> [Group] {
        var all: [Group] = []
        // The sign-in expired: log in again and the task goes on by itself.
        if let account = task.needsLogin, let plugin = model.plugins.plugin(task.engine.id) ?? task.source.pluginID.flatMap(model.plugins.plugin) {
            let known = plugin.manifest.account(account)
            all.append(Group(note: known == nil ? L("The plug-in doesn't declare a sign-in site. Sign in from the plug-in's own screen, then tap Resume.") : nil) {
                Row.button(L("Sign In to \"\(known?.title ?? plugin.manifest.name)\""), "person.crop.circle.badge.exclamationmark", isEnabled: known != nil) {
                    if let request = self.model.loginRequest(plugin, account: account.isEmpty ? nil : account) { self.signIn(request) }
                }
            })
        }
        // What its program asks; shown by itself while this page is open.
        if let prompt = task.prompts?.first {
            // Not an engine of the app's own.
            let asker = prompt.plugin.hasPrefix("builtin/") ? nil : L("Asked by the plug-in \"\(model.plugins.plugin(prompt.plugin)?.manifest.name ?? prompt.plugin)\"")
            all.append(Group(L("Needs You"), note: [prompt.message, asker].compactMap { $0 }.joined(separator: "\n")) { Row.button(prompt.title, "questionmark.bubble") { self.model.pluginService.desk.present(task.id) } })
        }
        return all
    }

    func groups(below task: DownloadTask, showsDetails: Bool, onDetails: @escaping () -> Void) -> [Group] {
        var all: [Group] = []
        if task.canMove {
            all.append(Group {
                saveRow(SaveSpot(outside: task.outside, directory: task.directory), model.layout) {
                    let page = FolderPicker(self, SaveSpot(outside: task.outside, directory: task.directory)) { spot in
                        do { try self.model.coordinator.edit(task.id, TaskPlacement(directory: spot.directory, outside: spot.outside)) } catch { self.model.showBanner(error.localizedDescription) }
                    }.page!
                    self.places.open(page)
                }
            })
        }
        if task.engine.id == EngineRef.webMSE.id, let recording = recording(task) { all.append(recording) }
        // A daemon's handle: it adds files without asking; the user can take it back.
        if let manager = task.managedBy {
            all.append(Group(note: L("If you take back control, the task stays and the plug-in can't touch it any more.")) {
                Row.fact(L("Control"), L("Managed by \"\(model.plugins.plugin(manager)?.manifest.name ?? manager)\""))
                Row.button(L("Take Back Control"), isDangerous: true) { self.model.releaseHandle(of: task.id) }
            })
        }
        if task.engine.id == EngineRef.libtorrent.id, let torrents = model.torrentEngine { all.append(torrent(task, torrents)) }
        // What the task's engine declares; changes go to it as an update, and are kept for its next start.
        if let plugin = model.plugins.plugin(task.engine.id) {
            all += FieldGroups(fields: plugin.manifest.fields(.taskOptions), values: task.descriptor?.options ?? [:], showsDetails: showsDetails, onDetails: onDetails) { field, value in
                self.model.coordinator.update(task.id, .options([field.name: value]))
            }.groups
        }
        return all
    }

    /// Speeds, peers, share ratio, seeding, the magnet link (App/UI/TorrentSection.swift).
    private func torrent(_ task: DownloadTask, _ engine: TorrentEngine) -> Group {
        let status = engine.torrentStatus(for: task.id), stats = engine.stats[task.id]
        return Group("BitTorrent") {
            if let status {
                Row.fact("libtorrent", Self.describe(status))
                if let error = status.error { Row.note(error, color: "red") }
            }
            if let stats {
                Row.fact(L("Download Speed"), Bytes.rate(stats.downloadRate))
                Row.fact(L("Upload Speed"), Bytes.rate(stats.uploadRate))
                Row.fact(L("Connections"), L("Peers: \(stats.peers) (seeds: \(stats.seeds))"))
                Row.fact(L("Uploaded"), Bytes.string(stats.uploadedBytes))
                Row.fact(L("Share Ratio"), stats.shareRatio.formatted(.number.precision(.fractionLength(2))))
            }
            if task.state == .seeding { Row.button(L("Stop Seeding"), "stop.circle") { self.model.stopSeeding(task.id) } }
            if task.state == .completed { Row.button(L("Resume Seeding"), "arrow.up.circle") { self.model.startSeeding(task.id) } }
            if let magnet = engine.magnetLink(for: task.id) { Row.button(L("Share Magnet Link"), "link") { Kotlin.ask("shareText", ["text": .string(magnet)]) } }
        }
    }

    private static func describe(_ status: TorrentStatus) -> String {
        let state = switch status.state {
        case .checkingFiles, .checkingResumeData: L("Checking files")
        case .downloadingMetadata: L("Getting torrent info")
        case .downloading: L("Downloading")
        case .finished: L("Selected files finished")
        case .seeding: L("Seeding")
        }
        return status.isPaused ? L("\(state) (paused)") : state
    }

    private func recording(_ task: DownloadTask) -> Group? {
        let recordings = model.recordings
        if let session = recordings.session(task.id) {
            return Group(L("Recording")) {
                Row.fact(session.duration > 0 ? L("Progress") : L("Recorded"), session.duration > 0 ? "\(RecordingRange.time(session.recorded)) / \(RecordingRange.time(session.duration))" : RecordingRange.time(session.recorded))
                Row.button(L("Open Page"), "play.rectangle") { self.show(session, task.title) }
                if session.missing.isEmpty { Row.button(L("Stop Here and Save as Video"), "stop.circle") { recordings.finish(task.id) } } else {
                    session.missing.map { Row.fact(L("Missing"), RecordingEngine.time($0)) }
                    Row.button(L("Try Again"), "arrow.clockwise") { self.model.resume(task.id) }
                    Row.button(L("Save Anyway"), "square.and.arrow.down") { recordings.finish(task.id) }
                }
            }
        }
        if recordings.isSaving(task.id) { return Group(L("Recording")) { Row.note(L("Saving as video...")).with { $0.isBusy = true } } }
        guard recordings.hasLeft(task.id) else { return nil }
        return Group(L("Recording"), note: task.entries.first?.error) { Row.button(L("Save What Was Received as Video"), "square.and.arrow.down") { recordings.finish(task.id) } }
    }

    /// The recorded page, as it was in the browser. For debugging: the user is told what can break the task.
    private func show(_ session: RecordingSession, _ title: String) {
        places.open(FormPage(gone: { session.park() }) {
            Form(title, bar: [Action(L("Report a Problem"), "exclamationmark.bubble") { self.model.platform.open(URL(string: "https://github.com/HuJK/indium-download-manager/issues")!) }]).with {
                $0.web = WebPart(page: (session.page.web as? WebViewPage)?.number)
            }
        })
        Task {
            _ = await surroundings.ask(L("This is the player the engine downloads the video with. You can close this screen at any time; the download goes on.\n\nTake care that the web page inside does not change to another one, for example through a link or its previous page: the player would be gone and the download broken.\n\nIf the video has stopped and does not go on by itself, press Play here and the download goes on. Please also report what happened."),
                                       title: L("For Debugging"), buttons: [(L("OK"), true)])
        }
    }
}
