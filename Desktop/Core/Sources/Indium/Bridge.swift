import CIndiumDesktop
import DMCore
import Foundation
import Observation

/// The app as the screens see it: values that are sent whenever they change, and commands that come back. The same as on Android, but
/// that the screens have a thread of their own here: nothing they ask has an answer, and what they show may be a moment old.
@MainActor
final class Bridge {
    private(set) static var shared: Bridge!

    let platform: DesktopPlatform
    let model: AppModel
    let shell: DesktopShell
    let windows = DesktopWindowList()
    let places = Places()
    private let surroundings: Surroundings
    private let questions: Questions
    private let visitors: Visitors
    /// The new-task windows, while they are open: over the main window, and over those of plug-ins.
    private var newTasks: [ObjectIdentifier: NewTaskPage] = [:]
    /// What the rows about the picked task do.
    private var taskDeeds: [String: (JSONValue) -> Void] = [:]
    /// The folder that is open in the picked task's files; "" is the top.
    let details = DetailsPlace()
    private var topics: [Topic] = []
    private var isEnding = false

    private init(_ places: DesktopPlatform.Places) {
        Locale.appLanguages = DesktopPlatform.languages(places)
        if let files = Bundle(path: places.texts(in: Locale.appLanguages[0]).path) { Bundle.app = files }
        platform = DesktopPlatform(places)
        model = AppModel(platform)
        shell = DesktopShell(model, windows)
        surroundings = Surroundings(model, shell)
        model.shell = shell
        (windows.model, windows.shell) = (model, shell)
        // What asks the user, and the pages of plug-ins' programs, have windows of their own.
        questions = Questions(model, self.places)
        visitors = Visitors(self.places)
        model.pluginService.desk.prompter = questions
        model.webPages.presenter = visitors
    }

    static func begin(_ places: DesktopPlatform.Places, opening: [String]) {
        shared = Bridge(places)
        shared.shell.begin()
        shared.surroundings.begin()
        shared.places.push(shared.pluginsTab(), on: .plugins)
        opening.forEach(shared.open)
        Task { [model = shared.model] in
            await model.refreshAllAccounts()
            await model.markets.refreshIfOld()
        }
    }

    /// The screens are there from now on.
    func screensBegan() {
        #if os(Windows)
        CrashRecorder.again()
        #endif
        guard topics.isEmpty else { return }
        topics = [
            // First: the screens are drawn with it.
            Topic("kept") { UserDefaults.standard.dictionary(forKey: "desktopKept") as? [String: String] ?? [:] },
            Topic("home") { [model, shell, windows] in HomeScreen(model, shell, windows) },
            Topic("details") { [weak self] in
                guard let self else { return nil }
                var writer = FormWriter()
                let screen = DetailsScreen(self, &writer)
                taskDeeds = writer.actions
                return screen
            },
            Topic("windows") { [model, windows] in
                windows.plugins.compactMap { pages in
                    pages.settle()
                    return PluginWindowScreen(pages, model)
                }
            },
            Topic("places") { [places] in PlacesScreen(places) },
            Topic("settings") { [model, shell, windows] in windows.showsSettings ? SettingsScreen(model, shell) : nil },
            Topic("player") { [platform] in
                #if HAS_WEB
                PlayerScreen(platform.player)
                #else
                nil
                #endif
            },
            Topic("asked") { [weak self] () -> String? in
                self?.follow()
                return nil
            },
            Topic("question") { [windows] in windows.question.map(QuestionScreen.init) },
        ]
        #if HAS_WEB && os(Windows)
        Pointer.shared.begin()
        topics.append(Topic("pointer") { PointerScreen(.shared) })
        #endif
        topics.forEach { $0.look() }
        places.sendAll()
    }

    /// An address or a file: a link clicked elsewhere, or a file that belongs to the app.
    func open(_ what: String) {
        // "C:\..." is no scheme.
        if let url = URL(string: what), let scheme = url.scheme, scheme.count > 1 {
            if url.isFileURL { model.openFile(url) } else if ["http", "https"].contains(scheme.lowercased()) {
                shell.overlayInFront(for: nil).present(NewTaskRequest(subject: .links(what)))
            } else { model.handleOpenURL(url) }
        } else if FileManager.default.fileExists(atPath: what) { model.openFile(URL(fileURLWithPath: what)) }
    }

    /// The user quits: what runs is written down, and goes on when the app starts again.
    func end(_ failure: String?) {
        guard !isEnding else { return }
        isEnding = true
        if let failure { DesktopPlatform.complain(failure) }
        shell.quits()
        Task {
            // Where the downloads are is written a moment later.
            try? await Task.sleep(for: .milliseconds(300))
            model.store.saveNow()
            #if os(Linux)
            // At once: with threads of Java, of WebKit and of the Linux environment about, the libraries' own clearing up ends in a crash.
            UserDefaults.standard.synchronize()
            _exit(failure == nil ? 0 : 1)
            #else
            exit(failure == nil ? 0 : 1)
            #endif
        }
    }

    // MARK: What the shared code wants to be shown

    /// Pages and windows for it. What is read here is looked at again when it changes.
    private func follow() {
        let overlays = [(shell.overlay, Places.Window.main)] + shell.running.map { ($0.overlay, .plugin($0.pluginID)) }
        let asked = overlays.map { ($0.0, $0.1, $0.0.newTask, $0.0.userscriptInstall) }
        let (focus, source, settings) = (shell.pages.marketFocus, shell.pages.addingSource, windows.showsSettings ? shell.settingsPage : nil)
        // What its program asks is shown by itself.
        let viewed = shell.showsDetails && shell.picked.count == 1 ? shell.picked.first : nil
        Task {
            let known = Set(asked.map { ObjectIdentifier($0.0) })
            for (place, page) in newTasks where !known.contains(place) { drop(page, place) }
            for (overlay, window, request, script) in asked {
                show(request, over: window, overlay)
                if let script, followed.insert(script.id).inserted { askToInstall(script, over: window) }
            }
            if focus != nil, places.plugins.count == 1 { managePlugins() }
            if settings != shownSettings {
                shownSettings = settings
                places.show(settings: settings.map(settingsPage))
                if settings == nil { places.closeAll(in: .settings) }
            }
            if let source, followed.insert(source.id).inserted { addSource(source) }
            if model.pluginService.desk.viewed != viewed { model.pluginService.desk.viewed = viewed }
        }
    }
    /// What a window was opened for already.
    private var followed: Set<UUID> = []
    private var shownSettings: SettingsPage?

    /// One new-task window for one request.
    private func show(_ request: NewTaskRequest?, over window: Places.Window, _ overlay: Overlay) {
        let place = ObjectIdentifier(overlay), old = newTasks[place]
        guard request?.id != old?.form.request.id else { return }
        if let old { drop(old, place) }
        guard let request else { return overlay.openQueuedNewTask() }
        let page = NewTaskPage(request, self)
        newTasks[place] = page
        places.open(page.formPage, .sheet(window))
    }

    private func drop(_ page: NewTaskPage, _ place: ObjectIdentifier) {
        newTasks[place] = nil
        places.close(page.id)
        page.form.close()
    }

    /// The window goes, with or without tasks.
    func closeNewTask(_ page: NewTaskPage) {
        for overlay in [shell.overlay] + shell.running.map(\.overlay) where newTasks[ObjectIdentifier(overlay)] === page { overlay.newTaskClosed() }
    }

    /// The user closes a page, or a sheet with it.
    func close(_ id: String) { if let page = newTasks.values.first(where: { $0.id == id }) { closeNewTask(page) } else { places.close(id) } }

    /// What a row or a button of a page does.
    func act(_ page: String, _ name: String, _ value: JSONValue) {
        if page == "task" {
            places.came(to: .main)
            taskDeeds[name]?(value)
        } else {
            places.came(to: page)
            places.page(page)?.act(name, value)
        }
    }
}

@MainActor @Observable
final class DetailsPlace {
    var task: UUID?
    var folder = ""
    /// All of the engine's fields are shown.
    var showsFields = false
}

/// Something a screen shows. It is made again when what it read has changed, and sent when it is different then.
@MainActor
final class Topic {
    private let name: String
    private let make: @MainActor () -> (any Encodable)?
    private var sent: Data?
    private var last = ContinuousClock.now - .seconds(1)
    /// Downloads change many times a second; nobody reads that fast.
    private static let pause = Duration.milliseconds(80)
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    init(_ name: String, _ make: @escaping @MainActor () -> (any Encodable)?) { (self.name, self.make) = (name, make) }

    private var hasEnded = false
    /// Nobody shows it any more.
    func end() {
        hasEnded = true
        Kotlin.show(name, Data("null".utf8))
    }

    /// The screens were not there when it was sent.
    func sendAgain() { if let sent { Kotlin.show(name, sent) } }

    func look() {
        guard !hasEnded else { return }
        last = .now
        let value = withObservationTracking(make) { [weak self] in
            // It is told before the change, and only once: look again when all of it has happened.
            Task { @MainActor [weak self] in
                guard let self else { return }
                let due = last + Self.pause
                if due > .now { try? await Task.sleep(until: due, clock: .continuous) }
                look()
            }
        }
        let data = value.flatMap { try? Self.encoder.encode($0) } ?? Data("null".utf8)
        guard data != sent else { return }
        sent = data
        Kotlin.show(name, data)
    }
}

/// What the screens' side does for this one (`Core.call` in Kotlin).
enum Kotlin {
    static func show(_ screen: String, _ data: Data) { free(indium_call("show/" + screen, String(decoding: data, as: UTF8.self))) }

    static func tell(_ name: String, _ values: [String: JSONValue] = [:]) {
        guard let json = try? JSONEncoder().encode(values) else { return }
        free(indium_call(name, String(decoding: json, as: UTF8.self)))
    }

    static func log(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
}

/// What the user did (`Core.send`), on the screens' thread.
@_cdecl("indium_receive")
func receive(_ name: UnsafePointer<CChar>, _ json: UnsafePointer<CChar>) {
    let name = String(cString: name), data = Data(String(cString: json).utf8)
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            guard let bridge = Bridge.shared else { return }
            if name == "began" { return bridge.screensBegan() }
            bridge.perform(name, (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue ?? [:])
        }
    }
}

/// A text in the app's language (`Core.text`), on whatever thread asks.
@_cdecl("indium_text")
func text(_ key: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? { strdup(L(LocalText(stringLiteral: String(cString: key)))) }
