import DMCore
import Foundation

// What plugins' programs have of the app's besides files, network and settings: web pages, what those pages
// found, and answers from the user. One desk for the app; a program has a seat at it while it runs.

/// Shows questions. The app implements it.
@MainActor
public protocol ProgramPrompter: AnyObject {
    /// Puts it over whatever is on screen; `question.answer` when the user is done.
    func show(_ question: ProgramQuestion)
    func hide(_ question: ProgramQuestion)
    /// It waits until the user turns to its task.
    func remind(_ question: ProgramQuestion)
}

/// A question that is open.
@MainActor
public final class ProgramQuestion: Identifiable {
    enum Outcome {
        case shown, answered(JSONValue), cancelled, failed(Error)
        /// The program that waited is no more; the question may still be on screen.
        case left
    }

    public let prompt: TaskPrompt
    /// Nil: an engine of the app's own asks.
    public let plugin: InstalledPlugin?
    /// The task it is for; nil: an interface asks.
    public var task: UUID? { owner.task }
    /// The website of a `web` question, once it is on screen.
    public internal(set) var page: (any ProgramPage)?
    public internal(set) var isShown = false
    let owner: ProgramSeat.Owner
    var waiter: ((Outcome) -> Void)?
    private weak var desk: ProgramDesk?

    init(_ prompt: TaskPrompt, plugin: InstalledPlugin?, owner: ProgramSeat.Owner, desk: ProgramDesk) {
        self.prompt = prompt
        self.plugin = plugin
        self.owner = owner
        self.desk = desk
    }

    /// The user's answer; nil: they closed it. The first one counts.
    public func answer(_ value: JSONValue?) { desk?.answered(self, value) }

    func tell(_ outcome: Outcome) {
        let waiter = waiter
        self.waiter = nil
        waiter?(outcome)
    }
}

@MainActor
public final class ProgramDesk {
    /// Makes a page (WebKit's, in the app).
    public var openPage: (@MainActor (ProgramPageOrder) throws -> any ProgramPage)?
    public weak var prompter: (any ProgramPrompter)?
    /// Folders the user picks for plug-ins; nil: there are none here.
    public var folders: PickedFolders? {
        didSet { folders?.takenBack = { [weak self] id in self?.seats.values.forEach { $0.seat?.lose(id) } } }
    }
    public var isForeground: @MainActor () -> Bool = { true }
    /// An installed plugin, for a question kept from before the app was ended.
    public var plugin: @MainActor (String) -> InstalledPlugin? = { _ in nil }
    /// The task whose details are on screen.
    public var viewed: UUID?
    /// A question is shown by itself this long after the user added or resumed its task.
    public var patience: TimeInterval = 15

    private weak var coordinator: TaskCoordinator?
    private struct Seat { weak var seat: ProgramSeat? }
    private var seats: [ProgramSeat.Owner: Seat] = [:]
    private var pages: [ProgramSeat.Owner: [any ProgramPage]] = [:]
    /// The pages tasks were given, once they are gone.
    private var lost: [ProgramSeat.Owner: LostPage] = [:]
    private var questions: [ProgramQuestion] = []
    private var answers: [UUID: [String: Answer]] = [:]
    private var touched: [UUID: Date] = [:]
    private var passing: UUID?

    private struct Answer {
        /// Nil: the user closed it.
        var value: JSONValue?
        var isDelivered: Bool
    }

    public init(coordinator: TaskCoordinator) {
        self.coordinator = coordinator
        coordinator.answering = { [weak self] in self?.answering($0) ?? false }
        coordinator.chooseFiles = { [weak self] in try await self?.chooseFiles($0, $1, $2) }
    }

    private var store: TaskStore? { coordinator?.store }

    // MARK: Seats

    /// - Parameter tell: gives the program an event, and calls back once it is through with it.
    /// - files: the table of the program's files and folders.
    package func seat(_ owner: ProgramSeat.Owner, plugin: InstalledPlugin, area: PluginArea, files: HandleFiles = HandleFiles(),
                      tell: @escaping @MainActor (JSHostValue, @escaping @MainActor () -> Void) -> Void) -> ProgramSeat {
        seats[owner]?.seat?.end()
        let seat = ProgramSeat(owner, plugin: plugin, web: area.permissions.web, files: files, desk: self, tell: tell)
        seats[owner] = Seat(seat: seat)
        // Asked again, or not needed any more.
        questions.removeAll { $0.owner == owner && $0.waiter == nil && !$0.isShown }
        if case .task(let id) = owner, store?.task(id)?.prompts != nil { store?.update(id) { $0.prompts = nil } }
        return seat
    }

    /// The user moves a page into a task that is starting. It may be gone by now: then its program hears of that.
    package func receive(_ message: EngineStart) {
        guard let handle = message.handle, handle.kind == .webview else { return }
        let owner = ProgramSeat.Owner.task(message.taskID)
        guard let page = (handle as? any WebPageHandle)?.take(rules(owner)) else { return lost[owner] = LostPage(handle) }
        keep(page, for: owner)
    }

    func lostPage(of owner: ProgramSeat.Owner) -> LostPage? { lost[owner] }

    func ended(_ seat: ProgramSeat) {
        guard seats[seat.owner]?.seat === seat else { return }
        seats[seat.owner] = nil
        for page in pages[seat.owner] ?? [] where !page.isGiven && !page.isMoved && !isAsked(page) { page.end() }
        // An answer from now on is for the next run.
        for question in questions where question.owner == seat.owner { question.tell(.left) }
        guard case .interface = seat.owner else { return }
        for question in questions where question.owner == seat.owner { close(question) }
        (pages.removeValue(forKey: seat.owner) ?? []).forEach { $0.end() }
    }

    func rules(_ owner: ProgramSeat.Owner) -> [FirewallRules] {
        owner.task.flatMap { store?.task($0)?.descriptor?.firewall } ?? []
    }

    /// After a task changed (`TaskCoordinator.onTaskChange`): what was for it goes with it.
    public func taskChanged(_ id: UUID) {
        let owner = ProgramSeat.Owner.task(id)
        guard touched[id] != nil || pages[owner] != nil || lost[owner] != nil || answers[id] != nil || questions.contains(where: { $0.task == id }) else { return }
        switch store?.task(id)?.state {
        case nil, .completed?, .failed?:
            // A failed one the user goes on with is still "failed" for a moment: that they did stays known.
            if store?.task(id)?.state != .failed { touched[id] = nil }
            answers[id] = nil
            dropQuestions(of: id)
            for page in pages.removeValue(forKey: owner) ?? [] where !page.isMoved {
                page.end()
            }
            // The user may start a failed one again.
            if store?.task(id)?.state != .failed { lost[owner] = nil }
        case .paused?:
            dropQuestions(of: id)
        default: break
        }
    }

    // MARK: Pages

    func open(_ seat: ProgramSeat, userAgent: String?, shown: Bool = false) throws -> any ProgramPage {
        guard let web = seat.web else { throw JSHostError.typeError("this plugin did not declare permissions.web here") }
        guard let openPage else { throw JSHostError("NotSupportedError", "there are no web pages on this platform") }
        let page = try openPage(ProgramPageOrder(plugin: seat.plugin, web: web, rules: rules(seat.owner), userAgent: userAgent, isShown: shown))
        keep(page, for: seat.owner)
        return page
    }

    private func keep(_ page: any ProgramPage, for owner: ProgramSeat.Owner) {
        pages[owner, default: []].append(page)
        page.onEvent = { [weak self, weak page] event in
            guard let self, let page else { return }
            if case .closed = event {
                if page.isGiven { self.lost[owner] = LostPage(page) }
                self.pages[owner]?.removeAll { $0 === page }
                if self.pages[owner]?.isEmpty == true { self.pages[owner] = nil }
                if let question = self.questions.first(where: { $0.page === page }) { self.answered(question, nil) }
            }
            if let seat = self.seats[owner]?.seat { return seat.happened(event, on: page) }
            // Nobody hears it: the page goes on as if there were no task.
            if case .found(_, let ref, _) = event { ref.handle?.release() }
        }
    }

    func pages(of owner: ProgramSeat.Owner) -> [any ProgramPage] { pages[owner] ?? [] }
    /// The user has it on screen.
    func isAsked(_ page: any ProgramPage) -> Bool { questions.contains { $0.page === page } }

    // MARK: Questions

    /// Asks, and waits until the user answered (`form`, `page`) or has it before them (`web`, `open`).
    func ask(_ prompt: TaskPrompt, _ seat: ProgramSeat) async throws -> ProgramQuestion.Outcome {
        if let id = seat.owner.task {
            // One run hears an answer from before it once: asking again means it was no good.
            if seat.asked.insert(prompt.id).inserted, var known = answers[id]?[prompt.id] {
                known.isDelivered = true
                answers[id]?[prompt.id] = known.value == nil ? nil : known
                return known.value.map { .answered($0) } ?? .cancelled
            }
        }
        let question = open(prompt, plugin: seat.plugin, for: seat.owner)
        if question.isShown, prompt.kind == .web { return .shown }
        return await wait(question)
    }

    /// The question, which may still be there from the program's last run.
    private func open(_ prompt: TaskPrompt, plugin: InstalledPlugin?, for owner: ProgramSeat.Owner) -> ProgramQuestion {
        let question: ProgramQuestion
        if let open = questions.first(where: { $0.owner == owner && $0.prompt.id == prompt.id && $0.prompt.kind == prompt.kind }) {
            question = open
            open.tell(.left)
        } else {
            question = ProgramQuestion(prompt, plugin: plugin, owner: owner, desk: self)
            questions.append(question)
        }
        if let id = owner.task {
            store?.update(id) { task in
                task.prompts = (task.prompts ?? []).filter { $0.id != prompt.id } + [prompt]
            }
            report(.needsUser(prompt.summary), for: owner)
        }
        return question
    }

    /// The whole task waits, or one of its files.
    private func report(_ state: EngineReportedState, for owner: ProgramSeat.Owner) {
        switch owner {
        case .task(let id): coordinator?.engine(id, state: state)
        case .file(let file, let id):
            store?.updateEntry(task: id, entry: file) { entry in
                if case .needsUser(let message) = state { (entry.state, entry.error) = (.needsUser, message) } else { (entry.state, entry.error) = (.downloading, nil) }
            }
        case .interface: break
        }
    }

    // MARK: Which files

    /// What needs no question: there is only one, or the user chose before (the program started again).
    func known(_ prompt: TaskPrompt, for task: UUID?) -> [Int]? {
        let files = prompt.files ?? []
        if files.count < 2 { return Array(files.indices) }
        guard let chosen = task.flatMap({ store?.task($0)?.chosenFiles }).map(Set.init) else { return nil }
        let found = files.indices.filter { chosen.contains(files[$0].innerPath) }
        return found.isEmpty ? nil : found
    }

    /// `prompt.files` for an engine of the app's own, or for the app itself (`TaskCoordinator.chooseFiles`).
    private func chooseFiles(_ id: UUID, _ asking: String, _ files: [OfferedFile]) async throws -> [Int]? {
        let prompt = TaskPrompt.files(files, plugin: asking)
        if let known = known(prompt, for: id) { return known }
        switch await wait(open(prompt, plugin: plugin(asking), for: .task(id))) {
        case .answered(let value): return value.arrayValue?.compactMap { $0.numberValue.map { Int($0) } }
        case .left: throw CancellationError()
        default: return nil
        }
    }

    /// Until the user closed a `web` question.
    func waitForClose(_ id: String, _ seat: ProgramSeat) async {
        guard let question = questions.first(where: { $0.owner == seat.owner && $0.prompt.id == id }) else { return }
        _ = await wait(question)
    }

    private func wait(_ question: ProgramQuestion) async -> ProgramQuestion.Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { return continuation.resume(returning: .left) }
                question.waiter = { continuation.resume(returning: $0) }
                showNext()
                if question.waiter != nil, !question.isShown { prompter?.remind(question) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                question.tell(.left)
                // An interface that no longer wants to know has no task to answer later.
                if question.task == nil { self?.close(question) }
            }
        }
    }

    /// The program has what it wanted of a `web` question.
    func finish(_ id: String, _ value: JSONValue?, _ seat: ProgramSeat) {
        guard let question = questions.first(where: { $0.owner == seat.owner && $0.prompt.id == id }) else { return }
        if let task = seat.owner.task, let value, value != .null { answers[task, default: [:]][id] = Answer(value: value, isDelivered: true) }
        settle(question)
        question.tell(.cancelled)
    }

    func answered(_ question: ProgramQuestion, _ value: JSONValue?) {
        guard questions.contains(where: { $0 === question }) else { return }
        let isHeard = question.waiter != nil
        if question.prompt.kind == .files {
            // Kept with the task: whoever asks next, and whenever, knows.
            if let id = question.task, let files = question.prompt.files, let chosen = value?.arrayValue?.compactMap({ $0.numberValue.map { Int($0) } }) {
                store?.update(id) { $0.chosenFiles = chosen.filter(files.indices.contains).map { files[$0].innerPath } }
            }
        } else if let id = question.task, value != nil || !isHeard {
            answers[id, default: [:]][question.prompt.id] = Answer(value: value, isDelivered: isHeard)
        }
        settle(question)
        question.tell(value.map { .answered($0) } ?? .cancelled)
        // Its program ended meanwhile: it starts again, and finds the answer.
        if !isHeard, let id = question.task, seats[question.owner]?.seat == nil, store?.task(id) != nil { startAgain(id) }
    }

    /// Takes a question away; its task goes on when it was the last.
    private func settle(_ question: ProgramQuestion) {
        close(question)
        guard let id = question.task, store?.task(id)?.prompts != nil else { return }
        store?.update(id) { task in
            task.prompts?.removeAll { $0.id == question.prompt.id }
            if task.prompts?.isEmpty == true { task.prompts = nil }
        }
        if case .file = question.owner { return report(.running, for: question.owner) }
        if store?.task(id)?.prompts == nil, seats[question.owner]?.seat != nil || question.prompt.kind == .files && question.waiter != nil { report(.running, for: question.owner) }
    }

    private func close(_ question: ProgramQuestion) {
        guard let index = questions.firstIndex(where: { $0 === question }) else { return }
        questions.remove(at: index)
        if question.isShown { prompter?.hide(question) }
        question.isShown = false
        if question.page?.isMoved == false { question.page?.end() }
        showNext()
    }

    private func dropQuestions(of id: UUID) {
        for question in questions where question.task == id {
            close(question)
            question.tell(.left)
        }
        if store?.task(id)?.prompts != nil { store?.update(id) { $0.prompts = nil } }
    }

    // MARK: On screen

    private func mayShow(_ question: ProgramQuestion) -> Bool {
        guard isForeground() else { return false }
        guard let id = question.task, viewed != id else { return true }
        let last = max(touched[id] ?? .distantPast, store?.task(id)?.createdAt ?? .distantPast)
        return Date().timeIntervalSince(last) < patience
    }

    /// One at a time.
    private func showNext() {
        guard !questions.contains(where: \.isShown), let next = questions.first(where: { $0.waiter != nil && mayShow($0) }) else { return }
        show(next)
    }

    private func show(_ question: ProgramQuestion) {
        guard !question.isShown, let prompter else { return }
        if question.prompt.kind == .open {
            // The program shows its own page: here it only waited for its turn.
            settle(question)
            return question.tell(.shown)
        }
        if question.prompt.kind == .web {
            guard let seat = seats[question.owner]?.seat, let url = question.prompt.url else { return }
            do {
                let page = try open(seat, userAgent: nil, shown: true)
                question.page = page
                Task { try? await page.navigate(url, timeout: 60, until: .load) }
            } catch {
                settle(question)
                return question.tell(.failed(error))
            }
        }
        question.isShown = true
        prompter.show(question)
        if question.prompt.kind == .web { question.tell(.shown) }
    }

    /// The user turns to a task ("Respond", or going on with it). True: they are being asked, nothing is to start.
    private func answering(_ id: UUID) -> Bool {
        touched[id] = Date()
        guard passing != id, let prompt = store?.task(id)?.prompts?.first else { return false }
        if let open = questions.first(where: { $0.task == id }) {
            if open.waiter != nil || open.isShown {
                // The one on screen is somebody else's: this one is next.
                if !questions.contains(where: \.isShown) { show(open) }
                return true
            }
            questions.removeAll { $0 === open }
        }
        // Its program is no more. What the app can ask without it is asked now; it starts with the answer.
        let plugin = plugin(prompt.plugin)
        guard prompt.kind == .files || [.form, .page].contains(prompt.kind) && plugin != nil else { return false }
        let question = ProgramQuestion(prompt, plugin: plugin, owner: .task(id), desk: self)
        questions.append(question)
        if !questions.contains(where: \.isShown) { show(question) }
        return true
    }

    /// "Respond".
    public func present(_ id: UUID) { coordinator?.resume(id) }

    /// The app is in front again: a question on screen whose program ended meanwhile gets it back.
    public func enterForeground() {
        for question in questions where question.isShown && question.waiter == nil {
            if let id = question.task, seats[question.owner]?.seat == nil { startAgain(id) }
        }
        showNext()
    }

    private func startAgain(_ id: UUID) {
        store?.update(id) { task in
            for i in task.entries.indices where task.entries[i].state == .needsUser { task.entries[i].state = .queued; task.entries[i].error = nil }
        }
        passing = id
        coordinator?.resume(id)
        passing = nil
    }
}
