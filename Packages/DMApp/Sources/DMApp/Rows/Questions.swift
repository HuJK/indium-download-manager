import DMCore
import DMRuntime
import DMWeb
import Foundation
import Observation

/// Where a page is, for a bar over it. Its owner is the page's delegate, so it is looked at now and then.
@MainActor
@Observable
final class PageAddress {
    @ObservationIgnored private let page: any BrowserPage
    @ObservationIgnored private let view: String?
    private(set) var host = ""
    private(set) var isSecure = false
    private(set) var isLoading = false

    init(_ page: any BrowserPage, in program: any RowsProgram) {
        (self.page, view) = (page, program.viewID(of: page))
        Task { [weak self] in
            while let self {
                look()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        look()
    }

    private func look() {
        let now = (host: page.url?.host ?? "", isSecure: page.isSecure, isLoading: page.isLoading)
        if now.host != host { host = now.host }
        if now.isSecure != isSecure { isSecure = now.isSecure }
        if now.isLoading != isLoading { isLoading = now.isLoading }
    }

    var part: WebPart { WebPart(page: view, host: host, isSecure: isSecure, isLoading: isLoading) }
}

/// What plug-ins' programs ask the user (`indium.prompt`; App/UI/PromptPresenter.swift): a window over whatever is on screen,
/// which only its own buttons close. A question whose task the user is not looking at waits with the task.
@MainActor
final class Questions: ProgramPrompter {
    private unowned let program: any RowsProgram
    private var open: [ObjectIdentifier: FormPage] = [:]

    init(_ program: any RowsProgram) { self.program = program }

    func show(_ question: ProgramQuestion) {
        question.task.map(program.forgetReminder)
        guard open[ObjectIdentifier(question)] == nil else { return }
        open[ObjectIdentifier(question)] = program.places.open(QuestionPage(question, program).page, .front(isHeld: true))
    }

    func hide(_ question: ProgramQuestion) {
        question.task.map(program.forgetReminder)
        if let page = open.removeValue(forKey: ObjectIdentifier(question)) { program.places.close(page.id) }
    }

    func remind(_ question: ProgramQuestion) {
        guard let id = question.task else { return }
        let model = program.model, task = model.store.task(id)?.title ?? question.plugin?.manifest.name ?? ""
        if program.remind(id, title: L("\"\(task)\" needs you"), text: question.prompt.summary) { return }
        model.showBanner(L("\"\(task)\" needs you: \(question.prompt.title)"), about: question.plugin?.id, seconds: 8, onTap: { [weak model] in model?.pluginService.desk.present(id) })
    }
}

@MainActor
@Observable
private final class QuestionPage {
    @ObservationIgnored private let question: ProgramQuestion
    @ObservationIgnored private let program: any RowsProgram
    @ObservationIgnored private var address: PageAddress?
    @ObservationIgnored private var own: PluginPage?
    private var written: [String: JSONValue] = [:]
    private var chosen: Set<Int>
    private var failure: String?
    private var model: AppModel { program.model }

    init(_ question: ProgramQuestion, _ program: any RowsProgram) {
        (self.question, self.program) = (question, program)
        chosen = Set((question.prompt.files ?? []).indices)
        if question.prompt.kind == .page, let plugin = question.plugin { own = PluginPage(plugin, model: model, entry: question.prompt.entry, question: question) }
        if let page = question.page as? ProgramWebPage { address = PageAddress(page.page.web, in: program) }
    }

    var page: FormPage { FormPage(gone: { self.own?.close() }) { self.form } }

    /// Who asks: never the plug-in's to write.
    private var asker: String {
        let task = question.task.flatMap { model.store.task($0)?.title }
        // An engine of the app's own.
        guard let name = question.plugin?.manifest.name else { return task ?? "" }
        guard let task else { return L("Asked by the plug-in \"\(name)\"") }
        return L("Asked by the plug-in \"\(name)\", for the task \"\(task)\"")
    }

    private var form: Form {
        let prompt = question.prompt
        var form = Form(prompt.title, leading: Action(L("Cancel")) { self.question.answer(nil) })
        switch prompt.kind {
        case .form:
            form.bar = [Action(L("Send"), isEnabled: prompt.missing(in: written).isEmpty, isBold: true) { self.question.answer(prompt.answer(self.written)) }]
            form.groups = [Group(note: asker) { prompt.message.map { Row.note($0) } }] + fieldGroups(prompt.fields ?? [], written) { field, value in
                self.written[field.name] = value
                // A button in a form is an answer by itself.
                if field.kind == .action { self.question.answer(prompt.answer(self.written)) }
            }
        case .files:
            form.bar = [Action(L("Download"), isEnabled: !chosen.isEmpty, isBold: true) { self.question.answer(.array(self.chosen.sorted().map { .number(Double($0)) })) }]
            form.groups = [Group(asker) { fileRows(prompt.files ?? [], chosen) { self.chosen = $0 } }]
        case .folder:
            form.groups = [
                Group(note: asker) {
                    prompt.message.map { Row.note($0) }
                    Row.fact(L("Access"), prompt.writes == true ? L("Read and Write") : L("Read Only"))
                },
                Group(note: failure, isBad: true) { Row.action(Action(L("Choose Folder"), "folder.badge.questionmark") { self.pick() }) },
            ]
        case .web:
            var part = address?.part ?? WebPart()
            (part.note, part.detail) = (prompt.message, asker)
            form.web = part
        case .page: form.web = WebPart(page: own.flatMap { program.viewID(of: $0.page) }, note: prompt.message, detail: asker)
        case .open: break
        }
        return form
    }

    private func pick() {
        guard let folders = model.pluginService.desk.folders else { return }
        Task {
            do {
                guard let url = try await program.pick(.folder) else { return }
                let folder = try folders.add(url, plugin: question.prompt.plugin, task: question.task, question: question.prompt.id, writing: question.prompt.writes == true)
                question.answer(.string(folder.id))
            } catch { failure = error.localizedDescription }
        }
    }
}

/// The files of something, each to have or not (App/UI/NewTaskView.swift, `FileChoiceRows`). `more` comes under each.
@MainActor
func fileRows(_ files: [OfferedFile], _ chosen: Set<Int>, more: (Int) -> [Row] = { _ in [] }, _ change: @escaping (Set<Int>) -> Void) -> [Row] {
    // Files whose size nobody knows yet: nothing to add up.
    let size = chosen.allSatisfy { files[$0].size != nil } ? L("\(Bytes.string(chosen.reduce(0) { $0 + (files[$1].size ?? 0) })) selected") : nil
    return [Row.toggle(L("All Files"), chosen.count == files.count, detail: size) { change($0 ? Set(files.indices) : []) }] + files.indices.flatMap { index in
        [Row.toggle(files[index].innerPath, chosen.contains(index), detail: files[index].size.map(Bytes.string)) { change($0 ? chosen.union([index]) : chosen.subtracting([index])) }.with { $0.key = "file\(index)" }] + more(index)
    }
}

/// The pages plug-ins open (`runtime.webview`; App/iOS/WebPagePresenter.swift), so that the user can sign in or pass a check.
@MainActor
final class Visitors: PluginWebPagePresenter {
    private unowned let program: any RowsProgram
    private var open: [ObjectIdentifier: FormPage] = [:]
    init(_ program: any RowsProgram) { self.program = program }

    func show(_ page: PluginWebPage) {
        let address = PageAddress(page.web, in: program)
        open[ObjectIdentifier(page)] = program.places.open(FormPage(gone: { [weak page] in page?.close(byUser: true) }) {
            var form = Form(page.options.title.isEmpty ? L("Page") : page.options.title)
            form.web = address.part
            form.web?.detail = L("Page opened by a plug-in")
            return form
        }, .front(isHeld: false))
    }

    func remove(_ page: PluginWebPage) {
        guard let form = open.removeValue(forKey: ObjectIdentifier(page)) else { return }
        program.places.close(form.id)
    }
}
