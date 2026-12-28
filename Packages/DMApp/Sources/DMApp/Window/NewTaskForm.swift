import Foundation
import Observation
import DMCore
import DMRuntime

/// The new-task window's contents: the engines are asked about every line while the user looks at it, and "Download" makes
/// the tasks. A line whose engine is still at it becomes a task too, whose files are listed there.
@MainActor @Observable
final class NewTaskForm {
    /// One address, or one file. A changed question makes a new line.
    @MainActor @Observable
    final class Line: Identifiable {
        enum State: Equatable {
            /// The user may still be writing.
            case waiting
            case asking
            /// `plan` says what there is.
            case ready
            case failed(String)
        }

        nonisolated let id: String
        /// Nil: the text is no address the app can take.
        let offer: EngineOffer?
        /// The engines that take it by hand, best first.
        let engines: [EngineDeclaration]
        fileprivate(set) var state = State.waiting
        var plan: EnginePlan?
        /// The places of the ticked files; nil: all.
        var keep: Set<Int>?
        /// Why no task could be made of it.
        fileprivate(set) var problem: String?
        /// It needs the user before it can say more.
        fileprivate(set) var needs: PluginNeedsUser?
        /// Asking again may help: not where nobody was asked.
        fileprivate(set) var mayRetry = false
        /// Asking takes long enough to say so.
        fileprivate(set) var isSlow = false
        fileprivate let question: Question?
        /// Who is being asked, or is about to be.
        fileprivate(set) var asked: EngineRef?
        @ObservationIgnored fileprivate var work: Task<EnginePlan, Error>?
        /// The task that was made of it has the answer now.
        @ObservationIgnored fileprivate var isTaken = false

        fileprivate init(_ id: String, _ offer: EngineOffer?, engines: [EngineDeclaration] = [], question: Question? = nil) {
            self.question = question
            self.id = id
            self.offer = offer
            self.engines = engines
        }

        var engine: EngineRef? { plan?.engine ?? asked }
        var files: [ResolvedFile]? { state == .ready ? plan?.answer.files : nil }
        var isFailed: Bool { if case .failed = state { true } else { false } }
        fileprivate var isOpen: Bool { state == .waiting || state == .asking }
    }

    fileprivate struct Question: Equatable {
        var request: TaskRequest
        var engine: String?
        var values: [String: JSONValue]
    }

    /// What becomes one task.
    struct Unit: Identifiable {
        var engine: EngineRef?
        var lines: [Line]
        var id: String { lines[0].id }
        var isMerged: Bool { lines.count > 1 }
    }

    let request: NewTaskRequest
    let source: TaskSource?
    private let model: AppModel
    private var coordinator: TaskCoordinator { model.coordinator }

    /// The links the user writes.
    var text = ""
    /// The one request of a page's or a plug-in's.
    var draft: EngineOffer?
    /// What the user filled in for the engine besides the links they wrote, every line's: its address stands for nothing.
    var written = NewTaskForm.blank
    private static let blank = TaskRequest(url: URL(string: "about:blank")!)
    /// The engine the user chose; nil: whichever takes it.
    private(set) var engine: String?
    /// The engine's own fields: what the user set.
    private var values: [String: JSONValue] = [:]
    /// ... and what the plug-in that asks for the task gave the engine it named.
    private var given: [String: JSONValue] = [:]
    /// The user chooses from a list that comes only after "Download".
    var choose = true
    /// The engines whose lines the user wants apart.
    private var apart: Set<String> = []
    /// What the user calls the folder of merged lines, by engine.
    var folders: [String: String] = [:]
    private(set) var lines: [Line] = []

    var taskTitle: String
    var fileName: String
    /// What the request filled in: left alone, it stays the request's.
    private(set) var defaults: TaskNames
    var spot = SaveSpot()
    /// The task's own rules, besides the app's and its plug-in's.
    var firewall = FirewallRules()

    private(set) var isWorking = false
    private(set) var isClosed = false
    var folderError: String?
    @ObservationIgnored private var made: [UUID] = []
    @ObservationIgnored private var delay: Task<Void, Never>?
    @ObservationIgnored private var running = 0
    /// So many questions at once: each may have a program of its own.
    private static let atOnce = 4

    init(_ request: NewTaskRequest, model: AppModel) {
        self.request = request
        self.model = model
        source = request.source
        engine = request.engine
        var known: String?, title = request.title
        switch request.subject {
        case .links(let links): text = links
        case .request(let offer, let held):
            draft = offer
            given = offer.options
            known = offer.name ?? held.flatMap { $0.knowsName ? $0.name : nil }
        case .file: break
        case .plan(let plan):
            // What the window shows is what the engine gets, also where the user changed nothing.
            var plan = plan
            if let handle = plan.handle as? MediaSourceHandle {
                for field in RecordingRange.fields(handle) where plan.offer.options[field.name] == nil { plan.offer.options[field.name] = field.value }
            }
            let line = Line("plan", plan.offer)
            line.plan = plan
            line.state = .ready
            lines = [line]
            if let names = plan.handle?.names { (title, known) = (names.title ?? title, names.file) }
            known = known ?? (plan.isFolder ? nil : plan.files.first.flatMap { $0.name.isEmpty ? nil : $0.name })
        }
        defaults = TaskNames(title: title, file: known)
        taskTitle = title ?? ""
        fileName = known ?? ""
    }

    /// The window is on screen. (SwiftUI makes more of these than it shows.)
    func begin() { if lines.isEmpty { changed(after: 0) } }

    // MARK: What it is about

    var held: HeldResponse? { if case .request(_, let held) = request.subject { held } else { nil } }
    /// The task gets what the page has already: no address goes along (`EngineForm`).
    var takesHeld: Bool { held != nil && engine == nil }
    var file: PickedFile? { if case .file(let file) = request.subject { file } else { nil } }
    var isLinks: Bool { if case .links = request.subject { true } else { false } }
    /// A plug-in's own list, or its handle.
    var givenPlan: EnginePlan? { if case .plan = request.subject { lines.first?.plan } else { nil } }
    /// Under "Automatic", what a page or a plug-in asks for goes to the app's own engines, never to another plug-in.
    private var builtInOnly: Bool { !isLinks && file == nil && source?.pluginID != nil }

    var badLines: [String] { lines.filter { $0.offer == nil }.map(\.id) }

    /// The engine most of the window is about: the first line's.
    var lead: EngineRef? { lines.first { $0.offer != nil }?.engine }

    /// The engines that take every line.
    var choices: [EngineRef] {
        // A line nobody takes says so itself.
        let all = lines.filter { !$0.engines.isEmpty }.map { $0.engines.map(\.ref) }
        guard var common = all.first else { return [] }
        for refs in all.dropFirst() { common.removeAll { !refs.contains($0) } }
        // One that takes it only when it is named.
        if let engine, !common.contains(where: { $0.id == engine }), let named = coordinator.selector.declaration(for: engine) { common.append(named.ref) }
        return common
    }

    func pick(_ engine: String?) {
        guard engine != self.engine else { return }
        self.engine = engine
        (values, given, written) = ([:], [:], Self.blank)
        changed(after: 0)
    }

    // MARK: The engine's own fields

    var fields: [PluginField] { fields(of: lead) }
    private func fields(of engine: EngineRef?) -> [PluginField] {
        if engine?.id == EngineRef.webMSE.id { return RecordingRange.fields(lines.lazy.compactMap { $0.plan?.handle as? MediaSourceHandle }.first) }
        return engine.flatMap { model.plugins.plugin($0.id) }?.manifest.fields(.newTask) ?? []
    }

    var fieldValues: [String: JSONValue] { givenPlan?.offer.options ?? given.merging(values) { $1 } }

    func set(_ field: PluginField, _ value: JSONValue) {
        if givenPlan != nil { return lines[0].plan!.offer.options[field.name] = value }
        values[field.name] = value
        changed()
    }

    private func options(for engine: EngineRef?) -> [String: JSONValue] {
        var all = given
        for field in fields(of: engine) { all[field.name] = values[field.name] ?? given[field.name] ?? field.value }
        return all
    }

    /// Values a plug-in gave that no field shows.
    var otherOptions: [String: JSONValue] {
        let shown = Set(fields.map(\.name))
        return (givenPlan?.offer.options ?? given).filter { !shown.contains($0.key) }
    }

    // MARK: Lines

    private static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }

    /// What can be filled in for the links the user wrote, for all of them; nil: nothing.
    var writtenForm: EngineForm? {
        let requests = lines.compactMap(\.offer?.request)
        guard isLinks, let first = requests.first, requests.allSatisfy({ Self.isWeb($0.url) }) else { return nil }
        let rest = form(first).parameters.filter { $0 != .url }
        return rest.isEmpty ? nil : EngineForm(rest)
    }

    /// What the engine can be given of a request.
    func form(_ request: TaskRequest) -> EngineForm {
        guard let lead, let declaration = coordinator.selector.declaration(for: lead.id) else { return .link }
        // The app's own engines have a use for more than the link only where it is a web address.
        guard Self.isWeb(request.url) || !lead.id.hasPrefix("builtin/") else { return .link }
        // The automatic choice goes by what is asked for: with a proxy it is libcurl.
        if engine == nil, lead == .http { return .connection }
        return declaration.form(with: nil) ?? .request
    }

    private func wantedLines() -> [(id: String, offer: EngineOffer?)] {
        switch request.subject {
        case .links:
            var seen: Set<String> = []
            return model.parseLines(text).filter { seen.insert($0.line).inserted }.map { line, url in
                (line, url.map { url in
                    // Only web addresses have more to them.
                    var request = Self.isWeb(url) ? written : TaskRequest(url: url)
                    request.url = url
                    return EngineOffer(request)
                })
            }
        case .request: return [("request", draft)]
        case .file(let file): return [("file", EngineOffer(file))]
        case .plan: return []
        }
    }

    /// Something the engines are told is different: they are asked again, once the user has stopped writing.
    func changed(after seconds: Double = 0.8) {
        guard givenPlan == nil, !isClosed else { return }
        let old = Dictionary(lines.map { ($0.id, $0) }) { first, _ in first }
        lines = wantedLines().map { id, offer in
            guard var offer else { return old[id].flatMap { $0.offer == nil ? $0 : nil } ?? Line(id, nil) }
            let question = Question(request: offer.request, engine: engine, values: values)
            if let line = old[id], line.question == question { return line }
            @MainActor func engines(_ builtInOnly: Bool) -> [EngineDeclaration] { coordinator.engines(for: offer.request, file: offer.file?.name, builtInOnly: builtInOnly) }
            let asked = engine.map { coordinator.selector.declaration(for: $0)?.ref } ?? engines(builtInOnly).first?.ref
            offer.options = options(for: asked)
            let line = Line(id, offer, engines: engines(false), question: question)
            line.asked = asked
            if let held, takesHeld {
                line.plan = EnginePlan(held.engine, EngineOffer(held.request, name: offer.name ?? held.name, size: held.size), handle: held)
                line.state = .ready
            }
            return line
        }
        for line in old.values where !lines.contains(where: { $0 === line }) { drop(line) }
        delay?.cancel()
        delay = nil
        if seconds == 0 { return pump() }
        delay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.delay = nil
            self.pump()
        }
    }

    /// The next lines are asked about.
    private func pump() {
        guard !isClosed, delay == nil else { return }
        for line in lines where line.state == .waiting && line.offer != nil && running < Self.atOnce { ask(line) }
    }

    private func ask(_ line: Line) {
        guard let offer = line.offer else { return }
        line.state = .asking
        running += 1
        let open = open, coordinator = coordinator, isPicked = offer.file != nil
        let work = Task { @MainActor [weak line] in
            try await coordinator.workOut(offer, with: open) { line?.asked = $0 }
        }
        line.work = work
        Task { [weak line] in
            try? await Task.sleep(for: .milliseconds(300))
            if line?.state == .asking { line?.isSlow = true }
        }
        Task { [weak self] in
            let result = await work.result
            if let self {
                self.running -= 1
                self.heard(result, of: line)
                self.pump()
            } else if !line.isTaken, case .success(let plan) = result {
                Self.drop(plan)
                if isPicked { plan.offer.file?.release() }
            }
        }
    }

    private func heard(_ result: Result<EnginePlan, Error>, of line: Line) {
        guard !line.isTaken else { return }
        guard line.work != nil else {
            // Nobody wants to know any more.
            if case .success(let plan) = result { Self.drop(plan) }
            return
        }
        line.work = nil
        line.isSlow = false
        switch result {
        case .success(var plan):
            if request.oneFile, plan.answer.files == nil { plan.answer.oneFile = true }
            // The fields were another engine's.
            if engine == nil, plan.engine != line.asked { plan.offer.options = [:] }
            line.plan = plan
            line.state = .ready
        case .failure(let error):
            line.needs = error as? PluginNeedsUser
            line.mayRetry = !(error is EngineSelectionError)
            line.state = .failed(error.localizedDescription)
        }
    }

    private var open: OpenOffer { OpenOffer(engine: engine, builtInOnly: engine == nil && builtInOnly, choose: choose) }

    /// Asks once more about what failed; with a plug-in given, about what waited for it.
    func retry(plugin: String? = nil) {
        for line in lines where line.isFailed && (plugin == nil || line.needs?.pluginID == plugin) { retry(line) }
    }

    func retry(_ line: Line) {
        guard line.isFailed else { return }
        (line.needs, line.plan) = (nil, nil)
        line.state = .waiting
        pump()
    }

    /// What a plug-in made ready for a line nobody wants goes. The file, and what the page has, stay with the window.
    private func drop(_ line: Line) {
        line.work?.cancel()
        line.work = nil
        if let plan = line.plan { Self.drop(plan) }
    }

    private static func drop(_ plan: EnginePlan) { plan.answer.handles.values.forEach { $0.release() } }

    // MARK: Tasks

    /// Lines of one engine that takes several addresses.
    var groups: [Unit] {
        guard isLinks else { return [] }
        var all: [Unit] = []
        for line in lines where line.offer != nil && !line.isFailed {
            guard let engine = line.engine, coordinator.selector.declaration(for: engine.id)?.takesSeveral == true else { continue }
            if let i = all.firstIndex(where: { $0.engine == engine }) { all[i].lines.append(line) } else { all.append(Unit(engine: engine, lines: [line])) }
        }
        return all.filter(\.isMerged)
    }

    func merges(_ engine: EngineRef) -> Bool { !apart.contains(engine.id) }
    func merge(_ engine: EngineRef, _ on: Bool) { if on { apart.remove(engine.id) } else { apart.insert(engine.id) } }

    /// The tasks "Download" makes.
    var units: [Unit] {
        let merged = groups.filter { $0.engine.map(merges) == true }
        var units: [Unit] = []
        for line in lines where line.offer != nil && !line.isFailed {
            if let group = merged.first(where: { $0.engine == line.engine }) {
                if group.lines[0] === line { units.append(group) }
            } else {
                units.append(Unit(engine: line.engine, lines: [line]))
            }
        }
        return units
    }

    /// What a task is called when the user says nothing.
    func defaultName(_ unit: Unit) -> String {
        if unit.isMerged { return EnginePlan.folderName(of: unit.lines.compactMap(\.offer?.request.url)) }
        return plan(unit.lines[0])?.name(taskSource(unit)) ?? "download"
    }

    func isFolder(_ unit: Unit) -> Bool { unit.isMerged || plan(unit.lines[0])?.isFolder == true }

    /// As far as it is known.
    private func plan(_ line: Line) -> EnginePlan? {
        if let plan = line.plan { return plan }
        guard let offer = line.offer, let engine = line.engine else { return nil }
        return EnginePlan(engine, offer)
    }

    private func taskSource(_ unit: Unit) -> TaskSource {
        var source = source ?? TaskSource()
        if source.originURL == nil, !unit.isMerged, let offer = unit.lines[0].offer, offer.file == nil { source.originURL = offer.request.url }
        return source
    }

    /// The names only where there is one task to have them.
    private func placement(_ isOnly: Bool) -> TaskPlacement {
        guard isOnly else { return TaskPlacement(directory: spot.directory, outside: spot.outside, firewall: firewall) }
        return TaskPlacement(title: taskTitle == defaults.title ? nil : taskTitle, name: fileName == defaults.file ? nil : fileName,
                             directory: spot.directory, outside: spot.outside, defaults: defaults, firewall: firewall)
    }

    /// The page got its title only now: what the user did not touch follows.
    func rename(_ names: TaskNames) {
        if taskTitle == defaults.title ?? "" { taskTitle = names.title ?? "" }
        if fileName == defaults.file ?? "" { fileName = names.file ?? "" }
        defaults = names
    }

    var canMake: Bool { badLines.isEmpty && !units.isEmpty && units.allSatisfy { $0.lines.allSatisfy { $0.keep?.isEmpty != true } } }

    /// Makes the tasks. What fails stays in the window. Whether there is nothing left to do.
    /// - Parameter mayMake: asked once it is known how many tasks there will be.
    func make(_ mayMake: () -> Bool = { true }) async -> Bool {
        guard !isWorking, !isClosed else { return false }
        isWorking = true
        defer { isWorking = false }
        do {
            try coordinator.checkFolder(spot.directory, in: spot.outside)
        } catch {
            folderError = error.localizedDescription
            return false
        }
        let unseen = lines.filter(\.isOpen)
        delay?.cancel()
        delay = nil
        pump()
        await settle()
        guard !isClosed, canMake, mayMake() else { return false }
        // A list that came this moment: the user has not seen it yet.
        if choose, unseen.contains(where: { ($0.files?.count ?? 0) > 1 }) { return false }
        let units = units
        if let engine = units[0].engine { model.remember(spot, for: engine.id) }
        var titles: [String] = []
        for unit in units {
            unit.lines.forEach { $0.problem = nil }
            do {
                titles.append(try make(unit, isOnly: units.count == 1))
            } catch {
                for line in unit.lines where !line.isTaken { line.problem = error.localizedDescription }
            }
        }
        // Filled in with an address after all: the engine asks the server again, and what the page has is not needed.
        if !titles.isEmpty { held?.discard() }
        lines.removeAll(where: \.isTaken)
        if isLinks { text = lines.map(\.id).joined(separator: "\n") }
        if let title = titles.first { model.showBanner(titles.count == 1 ? L("Download added: \(title)") : L("Downloads added: \(titles.count)"), about: source?.pluginID) }
        return lines.isEmpty
    }

    private func make(_ unit: Unit, isOnly: Bool) throws -> String {
        let line = unit.lines[0], placement = placement(isOnly), source = taskSource(unit)
        var new: NewTask
        if !unit.isMerged, line.isOpen, let offer = line.offer, let engine = line.engine {
            new = try NewTask(unlisted: offer, engine: engine, open, source: source, placement: placement, answer: line.work)
        } else {
            let folder = unit.engine.flatMap { folders[$0.id] }.flatMap { $0.isEmpty ? nil : $0 } ?? defaultName(unit)
            new = try NewTask(unit.lines.compactMap { line in line.plan.map { ($0, line.keep) } }, folder: folder, source: source, placement: placement)
        }
        new.task.managedBy = request.managedBy
        try coordinator.add(new)
        made.append(new.task.id)
        for line in unit.lines {
            line.isTaken = true
            // What was left out is not needed any more.
            for (index, handle) in line.plan?.answer.handles ?? [:] where line.keep?.contains(index) == false { handle.release() }
        }
        return new.task.title
    }

    /// Most engines answer at once. The files of a merged task are needed however long they take.
    private func settle() async {
        let end = Date().addingTimeInterval(0.5)
        while !isClosed {
            let merged = units.filter(\.isMerged).flatMap(\.lines)
            guard lines.contains(where: { line in line.offer != nil && line.isOpen && (Date() < end || merged.contains { $0 === line }) }) else { return }
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    /// The window is gone. What no task took goes back to where it came from.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        delay?.cancel()
        lines.forEach(drop)
        givenPlan?.release()
        held?.release()
        file?.release()
        request.onClose?(made)
    }
}
