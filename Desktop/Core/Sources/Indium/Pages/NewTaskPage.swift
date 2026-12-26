import DMCore
import DMRuntime
import Foundation
import Observation

/// The new-task window (App/UI/NewTaskView.swift): every task goes through it, and it shows all that its engine is given.
@MainActor
@Observable
final class NewTaskPage {
    @ObservationIgnored let form: NewTaskForm
    @ObservationIgnored private let bridge: Bridge
    @ObservationIgnored private var page: FormPage!
    /// The user picked the folder here: the engine's last one no longer replaces it.
    @ObservationIgnored private var pickedDirectory = false
    @ObservationIgnored private var lead: String?
    /// Parameters with something unreadable in them: "Download" waits for them. By request and name.
    private var unreadable: Set<String> = []
    /// What was written there, as it was.
    private var drafts: [String: String] = [:]
    /// The requests of which every parameter is shown, and the files whose parameters are.
    private var opened: Set<String> = []
    private var showsDetails = false
    private var model: AppModel { bridge.model }

    init(_ request: NewTaskRequest, _ bridge: Bridge) {
        self.bridge = bridge
        form = NewTaskForm(request, model: bridge.model)
        page = FormPage { [unowned self] in content }
        followLead()
        Task { form.begin() }
    }

    var id: String { page.id }
    var formPage: FormPage { page }

    /// The folder is the one the engine saved in last, as long as the user says nothing else.
    private func followLead() {
        let id = withObservationTracking { form.lead?.id ?? EngineRef.http.id } onChange: { Task { @MainActor [weak self] in self?.followLead() } }
        guard id != lead else { return }
        lead = id
        if !pickedDirectory { form.spot = model.lastSpot(for: id) }
    }

    private func push(_ other: FormPage) { bridge.places.push(other, over: page.id) }
    private func name(ofPlugin id: String?) -> String? { id.flatMap { model.plugins.plugin($0)?.manifest.name } }

    static func name(of ref: EngineRef) -> String {
        switch ref.id {
        case EngineRef.http.id: L("HTTP (background download)")
        case EngineRef.libtorrent.id: "BitTorrent"
        default: ref.displayName
        }
    }

    private var content: Form {
        let make = Action(L("Download"), isEnabled: form.canMake && unreadable.isEmpty && !form.isWorking, isBold: true) {
            Task { if await self.form.make() { self.bridge.closeNewTask(self) } }
        }
        return Form(L("New Download||window"), leading: Action(L("Cancel")) { self.bridge.closeNewTask(self) }, bar: [make]) {
            about
            open
            merges
            task
            files
            engine
            parameters
        }
    }

    // MARK: What it is about

    private var about: Group {
        if form.isLinks {
            let bad = form.badLines, count = form.units.count
            return Group(L("Links (One per Line)"), note: !bad.isEmpty ? L("Links that can't be downloaded: \(bad.joinedAsList())") : count > 1 ? L("\(count: count) downloads") : nil, isBad: !bad.isEmpty) {
                Row.field(nil, form.text, hint: "https://", key: "links", lines: 2, keyboard: "url", buttons: [paste]) { self.write($0) }
            }
        }
        if let file = form.file { return Group { Row.fact(L("File"), file.name) } }
        let manager = name(ofPlugin: form.request.managedBy)
        let note = manager.map { L("\"\($0)\" can add files to this task, pause it and resume it without asking you again. You can take this back on the task's page.") }
            ?? form.givenPlan?.handle?.note ?? form.held?.note ?? (form.held == nil ? nil : L("Tap \"Cancel\" to give it back to the page."))
        return Group(note: note) {
            name(ofPlugin: form.source?.pluginID).map { Row.fact(L("Suggested By"), $0) }
            form.source?.originURL?.host.map { Row.fact(L("Page"), $0) }
            if form.request.managedBy != nil { Row.fact(L("Afterwards"), L("Managed by this plug-in")) }
        }
    }

    private func write(_ text: String) {
        form.text = text
        form.changed()
    }

    private var paste: Action {
        var paste = Action(L("Paste"), "clipboard") {}
        paste.pastes = true
        paste.run = { value in
            guard let new = value.stringValue, !new.isEmpty else { return }
            self.write(self.form.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? new : self.form.text + "\n" + new)
        }
        return paste
    }

    /// What is still being asked, or got no answer.
    private var open: Group {
        let isSlow = form.lines.contains(where: \.isSlow)
        return Group {
            form.lines.filter { $0.isFailed || $0.problem != nil }.flatMap { line -> [Row] in
                var words: [String] = []
                if case .failed(let why) = line.state { words.append(why) }
                if let problem = line.problem { words.append(problem) }
                let row = Row.card(form.lines.count > 1 ? line.id : "", key: "stuck/" + line.id).with { $0.more = words }
                if let need = line.needs {
                    return [row, Row.button(need.kind == .settings ? L("Open \"\(need.pluginName)\" Settings") : L("Sign In to \"\(need.pluginName)\"")) { self.open(need) }.with { $0.key = "need/" + line.id }]
                }
                return line.isFailed ? [row, Row.button(L("Try Again")) { self.form.retry(line) }.with { $0.key = "retry/" + line.id }] : [row]
            }
            if isSlow {
                Row.note(L("Getting the list of files...")).with { $0.isBusy = true }
                Row.toggle(L("Let Me Choose When Listed"), form.choose) { self.form.choose = $0 }
            }
        }
    }

    private func open(_ need: PluginNeedsUser) {
        guard let plugin = model.plugins.plugin(need.pluginID) else { return }
        switch need.kind {
        case .settings:
            bridge.openSettings(of: plugin) { [self] in
                guard let need = form.lines.lazy.compactMap(\.needs).first(where: { $0.kind == .settings }), model.plugins.missingSettings(for: need.pluginID).isEmpty else { return }
                form.retry(plugin: need.pluginID)
            }
        case .login(let account):
            if let request = model.loginRequest(plugin, account: account, onSignedIn: { [form] in form.retry(plugin: need.pluginID) }) { bridge.signIn(request) } else {
                // It asked for a login but declared no site: its own screen has to do it.
                model.showBanner(L("\"\(need.pluginName)\" needs you to sign in but doesn't declare a sign-in site. Sign in from the plug-in's own screen."), about: form.source?.pluginID)
            }
        }
    }

    // MARK: Several addresses, one task

    private var merges: [Group] {
        let groups = form.groups, isOnly = form.units.count == 1
        return groups.compactMap { group in
            guard let engine = group.engine else { return nil }
            return Group(groups.count > 1 ? "\(Self.name(of: engine)): \(group.lines.count)" : nil) {
                Row.toggle(L("Merge into One Task"), form.merges(engine)) { self.form.merge(engine, $0) }.with { $0.key = "merge/" + engine.id }
                // The only task's folder is named with the rest of it.
                if form.merges(engine), !isOnly { Row.field(L("Folder Name"), form.folders[engine.id] ?? "", hint: form.defaultName(group), key: "folder/" + engine.id) { self.form.folders[engine.id] = $0 } }
            }
        }
    }

    // MARK: The task

    private var task: Group {
        let units = form.units, one = units.count == 1 ? units.first : nil
        let name = one.map(form.defaultName) ?? "", isFolder = one.map(form.isFolder) == true
        let shown = TaskPlacement(name: form.fileName.isEmpty ? name : form.fileName).cleanName ?? name
        return Group(L("Task"), note: form.folderError ?? (one == nil ? nil : L("Saved to: \(form.spot.name(in: model.layout) + " \u{203A} " + shown)")), isBad: form.folderError != nil) {
            if one != nil {
                Row.field(L("Task Name"), form.taskTitle, hint: form.fileName.isEmpty ? name : form.fileName) { self.form.taskTitle = $0 }
                // A list still on its way: nobody knows yet whether it is a file or a folder.
                if !form.lines.contains(where: \.isSlow) { Row.field(isFolder ? L("Folder Name") : L("File Name"), form.fileName, hint: name, key: "name") { self.form.fileName = $0 } }
            }
            saveRow(form.spot, model, failed: { self.form.folderError = $0 }) {
                (self.form.spot, self.form.folderError) = ($0, nil)
                self.pickedDirectory = true
            }
            Row.link(L("Firewall"), value: form.firewall.summary) { self.push(FirewallPages(self.bridge, .task, get: { self.form.firewall }, set: { self.form.firewall = $0 }).page) }
        }
    }

    // MARK: Its files

    private var files: [Group] {
        form.lines.compactMap { line in
            // One file with nothing to say of it (what a plug-in makes by itself) needs no heading either.
            guard let plan = line.plan, let files = plan.answer.files, files.count != 1 || files[0].size != nil || hasOwnParameters(line, 0) else { return nil }
            return Group(form.lines.count > 1 ? line.id : files.count == 1 ? L("Parameters for the Engine") : L("Files")) {
                if files.count == 1 {
                    files[0].size.map { Row.fact(L("Size"), Bytes.string($0)) }
                    parameters(line, 0)
                } else {
                    fileRows(files.map(OfferedFile.init), line.keep ?? Set(files.indices), more: { index in
                        guard hasOwnParameters(line, index) else { return [] }
                        let key = "file/\(line.id)/\(index)", isOpen = opened.contains(key)
                        return [Row.button(L("Parameters"), isOpen ? "chevron.down" : "chevron.forward") { if isOpen { self.opened.remove(key) } else { self.opened.insert(key) } }.with { $0.key = key }] + (isOpen ? parameters(line, index) : [])
                    }) { line.keep = $0 }
                }
            }
        }
    }

    /// A file inside of what the user wrote has nothing of its own to say.
    private func hasOwnParameters(_ line: NewTaskForm.Line, _ index: Int) -> Bool {
        guard let plan = line.plan, let files = plan.answer.files else { return false }
        return plan.answer.handles[index] != nil || form.givenPlan != nil || files[index].request.url != plan.offer.request.url
    }

    private func parameters(_ line: NewTaskForm.Line, _ index: Int) -> [Row] {
        guard hasOwnParameters(line, index), let request = line.plan?.answer.files?[index].request else { return [] }
        if let handle = line.plan?.answer.handles[index] { return [fixed(title(of: handle), handle.stringify())] }
        return parameters(form.form(request), request, login: name(ofPlugin: form.source?.pluginID ?? line.engine?.id), key: "\(line.id)/\(index)") { line.plan?.answer.files?[index].request = $0 }
    }

    // MARK: The engine, and what it is given

    private var engine: Group {
        if let plan = form.givenPlan { return Group { Row.fact(L("Engine"), Self.name(of: plan.engine)) } }
        let held = form.held
        let note = held.map { !$0.replayable ? L("Only the copy the page gave can be downloaded.") : form.takesHeld ? L("To change the address, headers or cookies, choose an engine to request it again.")
            : L("It will be requested again, and the current download is dropped.") }
        var automatic = L("Automatic")
        if held != nil { automatic = L("Take over the current download") } else if form.engine == nil, Set(form.lines.compactMap { $0.engine?.id }).count == 1, let lead = form.lead {
            automatic = L("Automatic - \(Self.name(of: model.coordinator.engine(lead, outside: form.spot.outside)))")
        }
        return Group(note: note) {
            Row.pick(L("Engine"), [.init(id: nil, title: automatic)] + form.choices.map { .init(id: $0.id, title: Self.name(of: $0)) }, form.engine, isEnabled: held?.replayable != false) {
                self.form.pick($0)
                (self.unreadable, self.drafts) = ([], [:])
            }
        }
    }

    private var parameters: [Group] {
        var all: [Group] = []
        if let handle = form.givenPlan?.handle ?? (form.takesHeld ? form.held : nil) {
            // It goes on meanwhile.
            tick()
            all.append(Group(L("Parameters for the Engine")) { fixed(title(of: handle), handle.stringify()) })
        } else if let draft = form.draft {
            all.append(Group(L("Parameters for the Engine")) {
                parameters(form.form(draft.request), draft.request, login: name(ofPlugin: form.source?.pluginID), key: "request") {
                    self.form.draft?.request = $0
                    self.form.changed()
                }
            })
        }
        if !form.fields.isEmpty {
            all += FieldGroups(fields: form.fields, values: form.fieldValues, showsDetails: showsDetails, onDetails: { self.showsDetails.toggle() }) { self.form.set($0, $1) }.groups
        }
        if !form.otherOptions.isEmpty {
            all.append(Group { fixed(L("Options"), form.otherOptions.sorted { $0.key < $1.key }.map { L("\($0.key): \($0.value.displayString)") }.joined(separator: "\n")) })
        }
        if let written = form.writtenForm {
            all.append(Group(L("Parameters for the Engine"), note: form.lines.count > 1 ? L("Used for every line.") : nil) {
                parameters(written, form.written, login: nil, key: "written") {
                    self.form.written = $0
                    self.form.changed()
                }
            })
        }
        return all
    }

    /// Looks again in a second.
    private var beat = 0
    @ObservationIgnored private var isTicking = false
    private func tick() {
        _ = beat
        guard !isTicking else { return }
        isTicking = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.isTicking = false
            self?.beat += 1
        }
    }

    /// What the engine calls its handle.
    private func title(of handle: any TaskHandle) -> String {
        model.coordinator.selector.declaration(for: handle.engine.id)?.form(with: handle.kind)?.parameters.first?.title ?? L("What's there now")
    }

    /// What the user can look at and not change.
    private func fixed(_ title: String, _ text: String) -> Row { Row.card(title, detail: text).with { $0.symbol = "lock.fill"; $0.color = "gray" } }

    /// What an engine gets of one request, all of it (App/UI/RequestParameters.swift): what is text can be changed.
    private func parameters(_ form: EngineForm, _ request: TaskRequest, login: String?, key: String, _ change: @escaping (TaskRequest) -> Void) -> [Row] {
        // The app owns the cookies then, and never shows them.
        let texts = form.parameters.filter { $0.isWritten && !($0 == .cookie && request.usesCookieJar) }
        let shown = texts.filter { opened.contains(key) || $0.required || drafts[key + "/" + $0.name] != nil || request.fills($0) }
        func row(_ parameter: EngineParameter) -> [Row] {
            let id = key + "/" + parameter.name, value = request.text(of: parameter)
            if case .choice(let options) = parameter.kind {
                // A plug-in may ask for something the list does not have, a certain version of a browser.
                let all = options.contains { $0.value == value } ? options : options + [.init(value, value)]
                return [Row.pick(parameter.title, all.map { .init(id: $0.value, title: $0.title) }, value) {
                    var new = request
                    _ = new.set(parameter, to: $0 ?? "")
                    change(new)
                }.with { $0.key = id }]
            }
            let hint = switch parameter {
            case .cookie: "a=1; b=2"
            case .headers: "Referer: https://example.com/"
            case .proxy: "socks5://127.0.0.1:9050"
            default: ""
            }
            let field = Row.field(nil, drafts[id] ?? value, hint: hint, key: id, lines: 0, keyboard: [.url, .proxy].contains(parameter) ? "url" : "text") { text in
                self.drafts[id] = text
                var new = request
                if new.set(parameter, to: text) { self.unreadable.remove(id) } else { self.unreadable.insert(id) }
                change(new)
            }.with { $0.detail = parameter.title }
            guard unreadable.contains(id) else { return [field] }
            let problem = switch parameter {
            case .url: L("This link can't be downloaded")
            case .headers: L("One per line, written as \"Name: value\". Cookies have their own field")
            case .proxy: L("Written as \"socks5://host:port\" or \"http://host:port\"; \"none\" means no proxy")
            default: L("Can't be read")
            }
            return [field, Row.note(problem, color: "red").with { $0.key = "bad/" + id }]
        }
        var rows = shown.flatMap(row)
        if request.usesCookieJar { rows.append(fixed(L("Logins"), login.map { L("The app attaches the login of \"\($0)\"") } ?? L("The app attaches the plug-in's login"))) }
        if let raw = request.rawURL, raw != request.url { rows.append(fixed(L("Original Link"), raw.absoluteString)) }
        if !request.labels.isEmpty { rows.append(fixed(L("Tags"), request.labels.sorted { $0.key < $1.key }.map { L("\($0.key): \($0.value)") }.joined(separator: "\n"))) }
        if shown.count < texts.count { rows.append(Row.button(L("Fill In Other Parameters (\(count: texts.count - shown.count))")) { self.opened.insert(key) }.with { $0.key = "more/" + key }) }
        return rows
    }
}

/// The row that says where to save: the Downloads folder, a folder picked before, or another, picked with the system's window
/// (App/Mac/SaveInRow.swift).
@MainActor
func saveRow(_ spot: SaveSpot, _ model: AppModel, failed: @escaping (String) -> Void, _ chosen: @escaping (SaveSpot) -> Void) -> Row {
    let layout = model.layout
    func choose(_ spot: SaveSpot) {
        // The folder of a task goes with it.
        if let task = model.store.ownedFolders.owner(of: spot.directory, in: spot.outside) { return failed(L("This is the folder of the task \"\(task)\"; other downloads can't go in it")) }
        chosen(spot)
    }
    return .menu(L("Save In"), spot.name(in: layout), [Action(SaveSpot.root(layout)) { choose(SaveSpot()) }]
        + layout.places.all.map { place in Action(place.name, isEnabled: layout.places.url(place.id) != nil) { choose(SaveSpot(outside: place.id)) } }
        + [.line, Action(L("Choose Another Folder")) {
            Task {
                guard let folder = await Bridge.shared.platform.pick(nil, from: layout.directory(spot.directory, in: spot.outside)).first else { return }
                do { choose(try SaveSpot(folder, in: layout)) } catch { failed(error.localizedDescription) }
            }
        }])
}
