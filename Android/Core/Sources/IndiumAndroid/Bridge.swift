import CIndiumAndroid
import DMCore
import Foundation
import Observation

/// The app as Android's screens see it: values that are sent whenever they change, and commands that come back.
@MainActor
final class Bridge {
    static private(set) var shared: Bridge?

    let model: AppModel
    let web: WebViewEngine
    let shell: MobileShell
    let surroundings: Surroundings
    let places = Places()
    let runner: Runner
    private var questions: Questions?
    private var visitors: Visitors?
    /// The new-task window, while it is open.
    private(set) var newTask: NewTaskPage?
    /// What the rows on a task's page do, and whether all of its engine's fields are shown.
    var taskDeeds: [String: (JSONValue) -> Void] = [:]
    var showsTaskDetails: Bool { get { opened.showsTaskDetails } set { opened.showsTaskDetails = newValue } }
    @Observable @MainActor final class Opened { var showsTaskDetails = false }
    private let opened = Opened()
    private var topics: [Topic] = []
    fileprivate let settings: SavedSettings

    /// - Parameter places: where the app's files are (`AndroidPlatform.Places`).
    init(_ files: AndroidPlatform.Places) {
        Locale.appLanguages = [files.language]
        if let bundle = Bundle(path: files.resources) { Bundle.app = bundle }
        settings = SavedSettings(URL(fileURLWithPath: files.support, isDirectory: true).appendingPathComponent("settings.plist"))
        let platform = AndroidPlatform(files)
        web = platform.webViews
        model = AppModel(platform)
        web.isTooOld = { [weak model] in model?.showBanner(L("\("Android System WebView \($0)") (update to \("133") or later)")) }
        surroundings = Surroundings(model)
        shell = MobileShell(model, surroundings)
        model.shell = shell
        runner = Runner(model, shell)
        // What asks the user, and the pages of plug-ins' programs, come over whatever is on screen.
        (questions, visitors) = (Questions(self), Visitors(self))
        model.pluginService.desk.prompter = questions
        model.webPages.presenter = visitors
        // The folders of the user that nothing uses any more: the system need not keep them for the app.
        let used = (model.coordinator.layout?.places.paths ?? []) + (model.pluginService.desk.folders?.paths ?? [])
        Kotlin.ask("keepFolders", ["paths": .array(used.map(JSONValue.string))])
        topics = [
            Topic("home") { [model, shell] in HomeScreen(model, shell) },
            Topic("task") { [weak self] in
                guard let self else { return nil }
                var writer = FormWriter()
                let screen = TaskScreen(self, &writer)
                taskDeeds = writer.actions
                return screen
            },
            Topic("places") { [places] in PlacesScreen(places) },
            Topic("runner") { [runner, shell] () -> RunnerScreen? in
                let plugin = shell.runningPlugin
                Task { runner.follow(plugin) }
                return RunnerScreen(runner)
            },
            Topic("browser") { [runner, model] () -> BrowserScreen? in runner.browser.map { BrowserScreen($0, runner, model) } },
            Topic("asked") { [weak self, shell] () -> String? in
                // What the shared code wants to be shown: a page of a tab, or a window.
                let (focus, source, script, new) = (shell.pages.marketFocus, shell.pages.addingSource, shell.overlay.userscriptInstall, shell.overlay.newTask)
                let task: UUID? = if case .task(let id)? = shell.downloadsPath.last { id } else { nil }
                Task {
                    self?.follow(focus, source, script)
                    self?.follow(new)
                    // What its program asks is shown by itself.
                    self?.model.pluginService.desk.viewed = task
                }
                return nil
            },
            Topic("background") { [model, surroundings] () -> String? in
                _ = model.store.tasks.map(\.state)
                Task { surroundings.check() }
                return nil
            },
        ]
        topics.forEach { $0.look() }
        places.push(pluginsTab(), on: .plugins)
        places.push(settingsTab(), on: .settings)
        Task { [model] in
            await model.refreshAllAccounts()
            await model.markets.refreshIfOld()
        }
    }

    private func follow(_ focus: MarketFocus?, _ source: AddSourceRequest?, _ script: UserscriptInstallRequest?) {
        if focus != nil, places.plugins.count == 1 { managePlugins() }
        if let source, followed.insert(source.id).inserted { places.open(pageToAdd(source), .here) }
        if let script, followed.insert(script.id).inserted { askToInstall(script) }
    }
    /// The windows that were opened for something already.
    private var followed: Set<UUID> = []

    static func begin(_ places: AndroidPlatform.Places) { if shared == nil { shared = Bridge(places) } }

    /// One window for one request.
    private func follow(_ request: NewTaskRequest?) {
        guard request?.id != newTask?.form.request.id else { return }
        let old = newTask
        newTask = request.map { NewTaskPage($0, self) }
        places.newTask = newTask.map { Places.Sheet($0.formPage) }
        old?.form.close()
        if request == nil { shell.overlay.openQueuedNewTask() }
    }

    /// The window goes, with or without tasks.
    func closeNewTask(_ page: NewTaskPage) { if newTask === page { shell.overlay.newTaskClosed() } }
}

/// Keeps what is in `UserDefaults`: Foundation writes it to `/Apple/Library/Preferences` on Android, where nobody can
/// (swift-corelibs-foundation 6.4.4, CFKnownLocations.c).
@MainActor
private final class SavedSettings {
    private let file: URL
    private var saved: NSDictionary = [:]

    init(_ file: URL) {
        self.file = file
        guard let data = try? Data(contentsOf: file), let all = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }
        for (key, value) in all { UserDefaults.standard.set(value, forKey: key) }
        saved = now
    }

    private var now: NSDictionary {
        UserDefaults.standard.dictionaryRepresentation().filter { !$0.key.hasPrefix("Apple") && !$0.key.hasPrefix("NS") } as NSDictionary
    }

    func save() {
        let now = now
        guard now != saved else { return }
        do {
            Records.shared.keep(data: try PropertyListSerialization.data(fromPropertyList: now, format: .xml, options: 0), in: file)
            saved = now
        } catch { Kotlin.log("the settings cannot be saved: \(error)", error: true) }
    }
}

extension Topic {
    convenience init(_ name: String, _ make: @escaping @MainActor () -> (any Encodable)?) { self.init(name, on: Kotlin.self, make) }
}

/// What Kotlin asks (`Core.send`), on the main thread.
@_cdecl("indium_receive")
func receive(_ name: UnsafePointer<CChar>, _ json: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    let name = String(cString: name), data = Data(String(cString: json).utf8)
    let answer = MainActor.assumeIsolated { () -> String? in
        if name == "begin" {
            do { Bridge.begin(try JSONDecoder().decode(AndroidPlatform.Places.self, from: data)) } catch { Kotlin.log("cannot begin: \(error)", error: true) }
            return nil
        }
        if name.hasPrefix("message/") {
            Bridge.shared?.web.message(name.dropFirst("message/".count), data)
            return nil
        }
        let values = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue ?? [:]
        #if INDIUM_TESTS
        if name == "testWeb" {
            Bridge.shared?.testWeb(values["only"]?.stringValue)
            return nil
        }
        if name == "testFiles", let folder = values["folder"]?.stringValue {
            Bridge.shared?.testFiles(folder, only: values["only"]?.stringValue)
            return nil
        }
        #endif
        if name.hasPrefix("web/") { return Bridge.shared?.web.heard(String(name.dropFirst("web/".count)), values) }
        defer { Bridge.shared?.settings.save() }
        return Bridge.shared?.perform(name, values)
    }
    return answer.flatMap { strdup($0) }
}
