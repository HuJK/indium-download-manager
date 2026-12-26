import DMCore
import DMWeb
import Foundation

/// What the shared pages (DMApp/Rows) ask of this program: a phone, with one window.
extension Bridge: RowsProgram {
    var pageState: PageState { shell.pages }
    var overlays: [Overlay] { [shell.overlay] }
    func viewID(of page: any BrowserPage) -> String? { (page as? WebViewPage).map { "\($0.number)" } }

    // MARK: What the system does

    private struct Failure: LocalizedError { var errorDescription: String? }

    /// Another app's file or folder has no path here: what is only read is a copy (`Picking.kt`).
    func pick(_ what: Picked) async throws -> URL? {
        let kind = switch what {
        case .folder: "folder"
        case .contents: "contents"
        case .file: "file"
        }
        let answer = await Kotlin.wait("pick", ["what": .string(kind)])
        if let why = answer?["failed"]?.stringValue { throw Failure(errorDescription: why) }
        return answer?["path"]?.stringValue.map { URL(fileURLWithPath: $0) }
    }
    func release(_ picked: URL) { try? FileManager.default.removeItem(at: picked.deletingLastPathComponent()) }

    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: (any BrowserPage)?) async -> Bool {
        await surroundings.ask(message, title: title, buttons: buttons)
    }

    func remind(_ task: UUID, title: String, text: String) -> Bool {
        guard !model.isInForeground else { return false }
        Kotlin.ask("remind", ["task": .string(task.uuidString), "title": .string(title), "text": .string(text)])
        return true
    }
    func forgetReminder(of task: UUID) { Kotlin.ask("remind", ["task": .string(task.uuidString), "title": .null]) }

    // MARK: What it shows in a way of its own

    var rootName: String { BuildFlavor.appName }

    func saveRow(_ spot: SaveSpot, on page: FormPage, failed: @escaping (String) -> Void, _ chosen: @escaping (SaveSpot) -> Void) -> Row {
        saveRow(spot, chosen) { self.places.push($0, over: page.id) }
    }
    private func saveRow(_ spot: SaveSpot, _ chosen: @escaping (SaveSpot) -> Void, _ open: @escaping (FormPage) -> Void) -> Row {
        Row.link(L("Save In"), value: spot.name(in: model.layout, root: rootName)) { open(FolderPicker(self, spot, chosen).page) }
    }

    func magnetRow(_ magnet: String) -> Row { .button(L("Share Magnet Link"), "link") { Kotlin.ask("shareText", ["text": .string(magnet)]) } }
    func text(of date: Date) -> String { Kotlin.ask("date", ["time": .number(date.timeIntervalSince1970)])?.stringValue ?? "" }
    /// `LogPage` asks for the lines by this name ("log" in Commands.swift); "": the app's.
    func log(of plugin: String?) -> JSONValue { .string(plugin ?? "") }

    // MARK: A task's page

    /// Under what is said of the task.
    func groups(below task: DownloadTask) -> [Group] {
        var all: [Group] = []
        if task.canMove {
            all.append(Group {
                saveRow(SaveSpot(outside: task.outside, directory: task.directory), { spot in
                    do { try self.model.coordinator.edit(task.id, TaskPlacement(directory: spot.directory, outside: spot.outside)) } catch { self.model.showBanner(error.localizedDescription) }
                }) { self.places.open($0, .here) }
            })
        }
        recording(task).map { all.append($0) }
        // A daemon's handle: it adds files without asking; the user can take it back.
        if let manager = task.managedBy {
            all.append(Group(note: L("If you take back control, the task stays and the plug-in can't touch it any more.")) {
                Row.fact(L("Control"), L("Managed by \"\(model.plugins.plugin(manager)?.manifest.name ?? manager)\""))
                Row.button(L("Take Back Control"), isDangerous: true) { self.model.releaseHandle(of: task.id) }
            })
        }
        torrent(task).map { all.append($0) }
        return all + options(of: task, showsDetails: showsTaskDetails) { self.showsTaskDetails.toggle() }
    }
}
