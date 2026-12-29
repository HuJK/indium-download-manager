import DMCore
import DMWeb
import Foundation

/// What the shared pages (DMApp/Rows) ask of this program: a computer, with many windows.
extension Bridge: RowsProgram {
    var pageState: PageState { shell.pages }
    var overlays: [Overlay] { [shell.overlay] + shell.running.map(\.overlay) }
    func viewID(of page: any BrowserPage) -> String? { page.viewID }

    // MARK: What the system does

    func pick(_ what: Picked) async throws -> URL? {
        switch what {
        case .folder, .contents: await platform.pick(nil).first
        case .file(let endings): await platform.pick(endings).first
        }
    }
    func release(_ picked: URL) {}

    func ask(_ message: String, title: String?, buttons: [(String, Bool)], over page: (any BrowserPage)?) async -> Bool {
        await windows.ask(message, title: title, buttons: buttons, over: page)
    }

    /// The banner is in the window; who looks at something else sees the system's.
    func remind(_ task: UUID, title: String, text: String) -> Bool {
        Surroundings.say(title, text, task)
        return false
    }
    func forgetReminder(of task: UUID) {}

    // MARK: What it shows in a way of its own

    var rootName: String { model.layout.downloadsRoot.lastPathComponent }

    /// The Downloads folder, a folder picked before, or another, picked with the system's window (App/Mac/SaveInRow.swift).
    func saveRow(_ spot: SaveSpot, on page: FormPage, failed: @escaping (String) -> Void, _ chosen: @escaping (SaveSpot) -> Void) -> Row {
        let layout = model.layout
        func choose(_ spot: SaveSpot) {
            // The folder of a task goes with it.
            if let task = model.store.ownedFolders.owner(of: spot.directory, in: spot.outside) { return failed(L("This is the folder of the task \"\(task)\"; other downloads can't go in it")) }
            chosen(spot)
        }
        return .menu(L("Save In"), spot.name(in: layout, root: rootName), [Action(rootName) { choose(SaveSpot()) }]
            + layout.places.all.map { place in Action(place.name, isEnabled: layout.places.url(place.id) != nil) { choose(SaveSpot(outside: place.id)) } }
            + [.line, Action(L("Choose Another Folder")) {
                Task {
                    guard let folder = await self.platform.pick(nil, from: layout.directory(spot.directory, in: spot.outside)).first else { return }
                    do { choose(try SaveSpot(folder, in: layout)) } catch { failed(error.localizedDescription) }
                }
            }])
    }

    func linkRow(_ title: String, _ link: String) -> Row { .button(L("Copy \(title)"), "link") { self.platform.copy(link, html: false) } }
    func text(of date: Date) -> String { date.shown(.abbreviated, .shortened) }

    /// The newest first.
    func log(of plugin: String?) -> JSONValue {
        .array((plugin.map(model.plugins.logLines) ?? model.log.lines).reversed().map {
            .object(["time": .string($0.time.shown(.omitted, .standard)), "by": .string($0.by == .app ? L("App") : L("Plug-in")), "bad": .bool($0.level == .error), "text": .string($0.text)])
        })
    }
}
