import DMCore
import DMRuntime
import DMMarket
import Foundation

// What the screens show, as values: Kotlin draws them, and sends back what the user does (Commands.swift). One type for each
// screen, in the order and the words of the iPhone's (App/iOS, App/UI).

struct TaskLine: Encodable {
    var id, title, state, stateText, detail: String
    var isFolder: Bool
    var fraction: Double?
    var rate, trouble: String?
    var engine: EngineLine
    var actions: [String]
    /// The finished file or folder.
    var path: String?

    @MainActor
    init(_ task: DownloadTask, _ model: AppModel) {
        id = task.id.uuidString
        title = task.title
        state = task.state.rawValue
        stateText = task.state.label
        isFolder = task.kind == .folder
        fraction = task.state == .completed ? nil : task.fractionCompleted
        let isStarting = task.state == .downloading && task.receivedBytes == 0 && task.expectedBytes == nil
        let phase = isStarting ? model.store.liveProgress[task.id]?.phase.flatMap { $0.isEmpty ? nil : $0 } : nil
        let received = Bytes.string(task.receivedBytes)
        var words = [phase ?? task.expectedBytes.map { task.state == .completed ? Bytes.string($0) : "\(received) / \(Bytes.string($0))" } ?? received]
        if isFolder { words.append(L("\(count: task.entries.count) files")) }
        detail = words.joined(separator: " \u{00B7} ")
        rate = phase == nil ? model.rateText([task]) : nil
        trouble = [.failed, .needsUser].contains(task.state) ? task.trouble : nil
        engine = EngineLine(task.engine)
        actions = task.state == .seeding ? ["stopSeeding"] : task.isActive ? ["pause"]
            : [.paused, .failed, .needsForeground].contains(task.state) ? ["resume"] : []
        path = task.openURL(in: model.layout)?.path
    }
}

struct EngineLine: Encodable {
    var name: String
    /// It goes on in the background.
    var background: Bool
    init(_ engine: EngineRef) { (name, background) = (engine.displayName, engine.backgroundCapable) }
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

/// The three pages, and what lies over them.
struct HomeScreen: Encodable {
    struct Notice: Encodable {
        var title, text: String
        var action: String?
    }
    /// What the list can be narrowed to, on a wide screen.
    struct Filter: Encodable {
        var id, title, symbol: String
        var count: Int
    }
    var tab: String
    var tasks: [TaskLine]
    var filters: [Filter]
    var filter: String
    /// Those the filter lets through.
    var listed: [String]
    /// Some engine takes files.
    var opensFiles: Bool
    var banner: String?
    var bannerTappable: Bool
    var notice: Notice?

    @MainActor
    init(_ model: AppModel, _ shell: MobileShell) {
        tab = "\(shell.selectedTab)"
        let all = model.store.tasks
        tasks = all.map { TaskLine($0, model) }
        filters = TaskFilter.allCases.map { filter in Filter(id: "\(filter)", title: filter.title, symbol: filter.icon, count: all.count { filter.has($0) }) }
        filter = "\(shell.taskFilter)"
        listed = all.filter(shell.taskFilter.has).map(\.id.uuidString)
        opensFiles = !model.fileEndings.isEmpty
        (banner, bannerTappable) = (shell.overlay.banner, shell.overlay.bannerTappable)
        notice = model.crashNotice.map { notice in
            switch notice.what {
            case .plugin(let plugin): Notice(title: L("\"\(plugin.manifest.name)\" Was Turned Off"), text: L("The app closed unexpectedly while it was running."), action: L("Turn On"))
            case .engine(let name): Notice(title: L("Downloads Were Paused"), text: L("The app closed unexpectedly while \(name) was running."))
            case .repeated: Notice(title: L("Downloads Were Paused"), text: L("The app closed unexpectedly twice in a row."))
            }
        }
    }
}

/// A row "name: value".
struct Fact: Encodable {
    var title, value: String
    init(_ title: String, _ value: String) { (self.title, self.value) = (title, value) }
}

struct FileLine: Encodable {
    var id, name, path, task: String
    var isFolder: Bool
    var symbol: String?
    var size, stateText, error: String?
    var state: String?
    var fraction: Double?
    /// Where it is, once there is something.
    var place: String?
    var canChange, canPlay, isAll: Bool
    var facts: [Fact]

    @MainActor
    init(_ item: TaskFiles.Item, of owner: UUID, _ model: AppModel) {
        (id, name, path, task, isFolder) = (item.id, item.name, item.path, owner.uuidString, item.isFolder)
        place = model.place(of: item, in: owner)?.path
        canChange = model.canChange(item, in: owner)
        canPlay = model.canPlay(item)
        isAll = model.isAll(item, of: owner)
        facts = [Fact(L("Name"), item.name)]
        let above = item.path.split(separator: "/").dropLast().joined(separator: " \u{203A} ")
        if !above.isEmpty { facts.append(Fact(L("Folder"), above)) }
        guard let entry = item.file?.entry else {
            let files = model.files(of: owner)?.all(in: item.path) ?? []
            facts += [Fact(L("Files"), files.count.formatted()), Fact(L("Size"), Bytes.string(files.reduce(0) { $0 + ($1.file?.entry.receivedBytes ?? 0) }))]
            return
        }
        let isWhole = entry.state == .completed || entry.savedPath != nil || entry.error == nil && entry.knownBytes.map { entry.receivedBytes >= $0 } == true
        symbol = MediaKind(item.name)?.symbol
        size = Bytes.string(entry.receivedBytes)
        error = entry.error
        if !isWhole {
            (state, stateText) = (entry.state.rawValue, entry.state.label)
            if let total = entry.expectedBytes, total > 0 { fraction = min(1, Double(entry.receivedBytes) / Double(total)) }
        }
        facts += [Fact(L("Status"), entry.state.label)]
        if let error = entry.error { facts.append(Fact(L("Failed"), error)) }
        facts += [Fact(L("Size"), entry.expectedBytes.map { entry.receivedBytes == $0 ? Bytes.string($0) : "\(Bytes.string(entry.receivedBytes)) / \(Bytes.string($0))" } ?? Bytes.string(entry.receivedBytes)),
                  Fact(L("Address"), LinkText.text(of: entry.request.url))]
    }
}

/// The pages open over the list: a task, and folders in it.
struct TaskScreen: Encodable {
    var task: String
    var folder: String
    var title: String
    var files: [FileLine]
    /// Nil: a folder, or the task is gone.
    var line: TaskLine?
    var facts: [Fact]
    /// Rows above the files, and below the details (`FormWriter`).
    var top: JSONValue = .array([])
    var bottom: JSONValue = .array([])
    var subtasks: [TaskLine]
    var isGone = false

    @MainActor
    init?(_ bridge: Bridge, _ writer: inout FormWriter) {
        let model = bridge.model, shell = bridge.shell
        guard let route = shell.downloadsPath.last else { return nil }
        let id: UUID
        switch route {
        case .task(let task): (id, folder) = (task, "")
        case .folder(let task, let path): (id, folder) = (task, path)
        }
        task = id.uuidString
        (facts, subtasks) = ([], [])
        guard let it = model.store.task(id) else {
            (title, files, isGone) = ("", [], true)
            return
        }
        files = (model.files(of: id)?.items(in: folder) ?? []).map { FileLine($0, of: id, model) }
        guard folder.isEmpty else {
            title = folder.split(separator: "/").last.map(String.init) ?? ""
            return
        }
        title = it.title
        line = TaskLine(it, model)
        facts = [Fact(L("Status"), it.state.label)]
        if let phase = model.store.liveProgress[id]?.phase, !phase.isEmpty, it.state == .downloading { facts.append(Fact(L("Stage"), phase)) }
        if let rate = model.rateText([it]) { facts.append(Fact(L("Speed"), rate)) }
        if it.engine == .ed2k, it.isActive, let connection = model.ed2kConnection { facts.append(Fact(L("Connections"), connection)) }
        facts += [Fact(L("Engine"), it.engine.displayName), Fact(L("Type"), it.kind == .file ? L("File") : it.kind == .folder ? L("Folder") : L("Decided when done"))]
        if let plugin = it.source.pluginID { facts.append(Fact(L("From Plug-in"), model.plugins.plugin(plugin)?.manifest.name ?? plugin)) }
        if let origin = it.source.originURL { facts.append(Fact(L("From Address"), LinkText.text(of: origin))) }
        facts.append(Fact(L("Created"), Kotlin.ask("date", ["time": .number(it.createdAt.timeIntervalSince1970)])?.stringValue ?? ""))
        subtasks = model.store.subtasks(of: id).map { TaskLine($0, model) }
        top = writer.write(bridge.groups(above: it))
        bottom = writer.write(bridge.groups(below: it, showsDetails: bridge.showsTaskDetails) { bridge.showsTaskDetails.toggle() })
    }
}

struct LogScreen: Encodable {
    struct Line: Encodable { var time: Double, by, level, text, shared: String }
    var lines: [Line]
    init(_ all: [LogLine]) {
        lines = all.reversed().map { Line(time: $0.time.timeIntervalSince1970, by: $0.by == .app ? L("App") : L("Plug-in"), level: $0.level.rawValue, text: $0.text, shared: $0.shared) }
    }
}
