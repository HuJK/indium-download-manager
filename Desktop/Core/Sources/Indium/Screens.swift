import DMCore
import DMMarket
import DMRuntime
import Foundation

// What the screens show, as values: Kotlin draws them (../../../App), and sends back what the user does (Commands.swift). One type for
// each, in the order and the words of the Mac's (App/Mac, App/UI).

struct TaskLine: Encodable {
    var id, title, state, stateText, size, created, engine: String
    /// What the list is sorted by.
    var bytes: Int64
    var time: Double
    var isFolder, background: Bool
    /// While it downloads, where that is known.
    var fraction: Double?
    /// What stands beside the bar.
    var rate, trouble: String?
    /// The finished file or folder.
    var path: String?
    var isActive, hasLink: Bool

    @MainActor
    init(_ task: DownloadTask, _ model: AppModel) {
        id = task.id.uuidString
        title = task.title
        state = task.state.rawValue
        stateText = task.state.label
        // How large it is, or how much of it is there while nobody knows.
        bytes = task.expectedBytes ?? task.receivedBytes
        size = Bytes.string(bytes)
        time = task.createdAt.timeIntervalSince1970
        created = task.createdAt.shown(.abbreviated, .shortened)
        (engine, background) = (task.engine.displayName, task.engine.backgroundCapable)
        isFolder = task.kind == .folder
        fraction = task.state == .completed ? nil : task.fractionCompleted
        rate = task.state == .downloading ? model.rateText([task]) ?? fraction?.formatted(.percent.precision(.fractionLength(0))) : nil
        trouble = [.failed, .needsUser].contains(task.state) ? task.trouble : nil
        path = task.openURL(in: model.layout)?.nativePath
        (isActive, hasLink) = (task.isActive, task.source.originURL != nil)
    }
}

extension TaskState {
    var label: String {
        switch self {
        case .queued: L("Queued")
        case .downloading: L("Downloading")
        case .paused: L("Paused")
        case .needsForeground: L("Paused - Needs the App Open")
        case .seeding: L("Seeding")
        case .completed: L("Done")
        case .failed: L("Failed")
        case .needsUser: L("Needs You")
        }
    }
}

/// The main window: what there is on the left, the list, and what lies over them.
struct HomeScreen: Encodable {
    struct Filter: Encodable { var id, title, icon: String, count: Int }
    struct Notice: Encodable {
        var title, text: String
        var action: String?
    }
    struct Remove: Encodable { var title, button: String }

    /// A filter's, or "plugins".
    var page: String
    var filters: [Filter]
    var pluginUpdates: Int
    /// Nil: they are not on screen.
    var tasks: [TaskLine]?
    var picked: [String]
    var showsDetails: Bool
    /// Beside the title: how fast it all goes.
    var rate: String?
    /// The endings some engine takes.
    var fileEndings: [String]
    var canPauseAll, canResumeAll: Bool
    var banner: String?
    var bannerTappable: Bool
    var notice: Notice?
    /// What the user is about to remove.
    var deletion: Remove?
    /// Downloads that quitting would stop.
    var running: Int
    /// How often a window was asked to come to the front.
    var mainCalls: Int

    @MainActor
    init(_ model: AppModel, _ shell: DesktopShell, _ windows: DesktopWindowList) {
        filters = TaskFilter.allCases.map { filter in Filter(id: "\(filter)", title: filter.title, icon: filter.icon, count: model.store.tasks.count { filter.has($0) }) }
        pluginUpdates = model.markets.updates.count
        switch shell.page {
        case .downloads(let filter):
            let shown = model.store.tasks.filter(filter.has)
            (page, tasks, rate) = ("\(filter)", shown.map { TaskLine($0, model) }, model.rateText(shown))
        case .plugins: page = "plugins"
        }
        picked = shell.picked.map(\.uuidString).sorted()
        showsDetails = shell.showsDetails
        fileEndings = model.fileEndings
        canPauseAll = model.store.tasks.contains(where: \.isActive)
        canResumeAll = model.store.tasks.contains { $0.state == .paused }
        (banner, bannerTappable) = (shell.overlay.banner, shell.overlay.bannerTappable)
        notice = model.crashNotice.map { notice in
            switch notice.what {
            case .plugin(let plugin): Notice(title: L("\"\(plugin.manifest.name)\" Was Turned Off"), text: L("The app closed unexpectedly while it was running."), action: L("Turn On"))
            case .engine(let name): Notice(title: L("Downloads Were Paused"), text: L("The app closed unexpectedly while \(name) was running."))
            case .repeated: Notice(title: L("Downloads Were Paused"), text: L("The app closed unexpectedly twice in a row."))
            }
        }
        deletion = shell.deletion.map { Remove(title: $0.title, button: $0.button) }
        running = shell.stopsByQuitting
        mainCalls = windows.mainCalls
    }
}

extension Date {
    /// As the user writes it.
    func shown(_ date: FormatStyle.DateStyle, _ time: FormatStyle.TimeStyle) -> String {
        #if os(Linux)
        // Foundation knows no user there: the first language with its region ("zh-TW").
        formatted(FormatStyle(date: date, time: time, locale: Locale(identifier: Locale.appLanguages.dropFirst().first ?? "en")))
        #else
        formatted(date: date, time: time)
        #endif
    }
}

/// A row "name: value".
struct Fact: Encodable {
    var title, value: String
    init(_ title: String, _ value: String) { (self.title, self.value) = (title, value) }
}

struct FileLine: Encodable {
    /// Its place in the task, too.
    var id, name, path: String
    var isFolder: Bool
    var symbol: String
    var size, stateText, state, error: String?
    var fraction: Double?
    /// Where it is, once there is something.
    var place: String?
    var canChange, canPlay, isAll: Bool
    /// What there is to know of it.
    var facts: [Fact]

    @MainActor
    init(_ item: TaskFiles.Item, of owner: UUID, _ model: AppModel) {
        (id, name, path, isFolder) = (item.id, item.name, item.path, item.isFolder)
        place = model.place(of: item, in: owner)?.nativePath
        canChange = model.canChange(item, in: owner)
        #if HAS_WEB
        canPlay = model.canPlay(item)
        #else
        // Only what is whole: another app plays it.
        canPlay = place != nil && item.file != nil && model.canPlay(item)
        #endif
        isAll = model.isAll(item, of: owner)
        symbol = item.isFolder ? "folder.fill" : MediaKind(item.name)?.symbol ?? "doc.fill"
        facts = [Fact(L("Name"), item.name)]
        let above = item.path.split(separator: "/").dropLast().joined(separator: " \u{203A} ")
        if !above.isEmpty { facts.append(Fact(L("Folder"), above)) }
        guard let entry = item.file?.entry else {
            let files = model.files(of: owner)?.all(in: item.path) ?? []
            facts += [Fact(L("Files"), files.count.formatted()), Fact(L("Size"), Bytes.string(files.reduce(0) { $0 + ($1.file?.entry.receivedBytes ?? 0) }))]
            return
        }
        // All of it is there, also while the task goes on with others.
        let isWhole = entry.state == .completed || entry.savedPath != nil || entry.error == nil && entry.knownBytes.map { entry.receivedBytes >= $0 } == true
        size = Bytes.string(entry.receivedBytes)
        error = entry.error
        if !isWhole {
            (state, stateText) = (entry.state.rawValue, entry.state.label)
            if let total = entry.expectedBytes, total > 0 { fraction = min(1, Double(entry.receivedBytes) / Double(total)) }
        }
        facts.append(Fact(L("Status"), entry.state.label))
        if let error = entry.error { facts.append(Fact(L("Failed"), error)) }
        facts += [Fact(L("Size"), entry.expectedBytes.map { entry.receivedBytes == $0 ? Bytes.string($0) : "\(Bytes.string(entry.receivedBytes)) / \(Bytes.string($0))" } ?? Bytes.string(entry.receivedBytes)),
                  Fact(L("Address"), LinkText.text(of: entry.request.url))]
    }
}

/// Where files go: the Downloads folder, or a folder picked before.
struct SavePlace: Encodable {
    struct Known: Encodable {
        var id: String?
        var name: String
        var isThere: Bool
    }
    /// What is chosen, in words.
    var name: String
    /// The folder, for the system's window to begin with.
    var path: String
    var places: [Known]

    @MainActor
    init(_ spot: SaveSpot, _ model: AppModel) {
        let layout = model.layout
        name = spot.name(in: layout)
        path = layout.directory(spot.directory, in: spot.outside).nativePath
        places = [Known(id: nil, name: SaveSpot.root(layout), isThere: true)]
            + layout.places.all.map { Known(id: $0.id.uuidString, name: $0.name, isThere: layout.places.url($0.id) != nil) }
    }
}

extension SaveSpot {
    @MainActor
    static func root(_ layout: StorageLayout) -> String { layout.downloadsRoot.lastPathComponent }

    /// "Downloads > Movies", "T7 > Movies".
    @MainActor
    func name(in layout: StorageLayout) -> String {
        ([outside.map(layout.places.name) ?? Self.root(layout)] + (directory ?? "").split(separator: "/").map(String.init)).joined(separator: " \u{203A} ")
    }

    /// The folder the user picked: one of the app's own, or a place that it may use from now on.
    init(_ folder: URL, in layout: StorageLayout) throws {
        let own = layout.downloadsRoot.resolvingSymlinksInPath(), folder = folder.resolvingSymlinksInPath()
        guard folder.isInside(own) || folder.path == own.path else {
            self.init(outside: try layout.places.add(folder).id)
            return
        }
        let inside = String(folder.path.dropFirst(own.path.count).drop { $0 == "/" })
        self.init(directory: inside.isEmpty ? nil : inside)
    }
}

/// What there is to know of the picked task, beside the list.
struct DetailsScreen: Encodable {
    var task, title: String
    /// Of its files: "" is the top.
    var folder: String
    var folderTitle: String?
    var files: [FileLine]
    var status: String
    var phase, rate: String?
    var engine: String
    var background: Bool
    var facts: [Fact]
    /// Nil: its files are placed already.
    var saveIn: SavePlace?
    var manager: String?
    var subtasks: [TaskLine]
    /// Rows above the files, and below all (Pages/TaskPage.swift).
    var above, below: JSONValue

    @MainActor
    init?(_ bridge: Bridge, _ writer: inout FormWriter) {
        let model = bridge.model, shell = bridge.shell, place = bridge.details
        guard shell.showsDetails, shell.picked.count == 1, let id = shell.picked.first, let it = model.store.task(id) else { return nil }
        (task, title) = (id.uuidString, it.title)
        folder = place.task == id ? place.folder : ""
        folderTitle = folder.split(separator: "/").last.map(String.init)
        files = (model.files(of: id)?.items(in: folder) ?? []).map { FileLine($0, of: id, model) }
        status = it.state.label
        phase = it.state == .downloading ? model.store.liveProgress[id]?.phase.flatMap { $0.isEmpty ? nil : $0 } : nil
        rate = model.rateText([it])
        (engine, background) = (it.engine.displayName, it.engine.backgroundCapable)
        facts = [Fact(L("Type"), it.kind == .file ? L("File") : it.kind == .folder ? L("Folder") : L("Decided when done"))]
        if let plugin = it.source.pluginID { facts.append(Fact(L("From Plug-in"), model.plugins.plugin(plugin)?.manifest.name ?? plugin)) }
        if let origin = it.source.originURL { facts.append(Fact(L("From Address"), LinkText.text(of: origin))) }
        facts.append(Fact(L("Created"), it.createdAt.shown(.abbreviated, .shortened)))
        saveIn = it.canMove ? SavePlace(SaveSpot(outside: it.outside, directory: it.directory), model) : nil
        manager = it.managedBy.map { model.plugins.plugin($0)?.manifest.name ?? $0 }
        subtasks = model.store.subtasks(of: id).map { TaskLine($0, model) }
        above = writer.write(bridge.groups(above: it))
        below = writer.write(bridge.groups(below: it, showsDetails: place.showsFields) { place.showsFields.toggle() })
    }
}

/// The settings' window.
struct SettingsScreen: Encodable {
    struct Page: Encodable {
        var id, title: String
        var symbol: String?
    }
    var pages, plugins: [Page]
    var page: String
    var calls: Int

    @MainActor
    init(_ model: AppModel, _ shell: DesktopShell) {
        pages = [Page(id: "general", title: L("General"), symbol: "gearshape"), Page(id: "firewall", title: L("Firewall"), symbol: "flame")]
            + (BuildFlavor.current.canManageSources ? [Page(id: "sources", title: L("Sources"), symbol: "shippingbox")] : [])
            + [Page(id: "log", title: L("Log"), symbol: "doc.text"), Page(id: "about", title: L("About"), symbol: "info.circle")]
        plugins = model.plugins.plugins.filter(\.hasSettingsPage).map { Page(id: "plugin/" + $0.id, title: $0.manifest.name, symbol: nil) }
        page = shell.settingsPage?.id ?? "general"
        calls = Bridge.shared.windows.settingsCalls
    }
}

extension SettingsPage {
    /// For Kotlin.
    var id: String { if case .plugin(let id) = self { "plugin/" + id } else { "\(self)" } }

    init(id: String) {
        self = [.firewall, .sources, .log, .about].first { $0.id == id } ?? (id.hasPrefix("plugin/") ? .plugin(String(id.dropFirst("plugin/".count))) : .general)
    }
}

/// Something the user is asked, over the windows.
struct QuestionScreen: Encodable {
    struct Button: Encodable { var text: String, isYes: Bool }
    var id, message: String
    var title: String?
    var buttons: [Button]
    /// The plug-in whose window it is asked in.
    var window: String?

    init(_ question: DesktopWindowList.Question) {
        (id, message, title) = (question.id.uuidString, question.message, question.title)
        buttons = question.buttons.map { Button(text: $0.0, isYes: $0.1) }
        window = question.window
    }
}
