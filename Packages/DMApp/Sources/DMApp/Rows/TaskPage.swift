import DMCore
import DMRuntime
import DMWeb
import Foundation
import Observation

/// What a task's page has besides its files (App/UI/TaskDetailView.swift).
@MainActor
extension RowsProgram {
    /// Above the files: what the user has to do.
    func groups(above task: DownloadTask) -> [Group] {
        var all: [Group] = []
        // The sign-in expired: log in again and the task goes on by itself.
        if let account = task.needsLogin, let plugin = model.plugins.plugin(task.engine.id) ?? task.source.pluginID.flatMap(model.plugins.plugin) {
            let known = plugin.manifest.account(account)
            all.append(Group(note: known == nil ? L("The plug-in doesn't declare a sign-in site. Sign in from the plug-in's own screen, then tap Resume.") : nil) {
                Row.button(L("Sign In to \"\(known?.title ?? plugin.manifest.name)\""), "person.crop.circle.badge.exclamationmark", isEnabled: known != nil) {
                    if let request = self.model.loginRequest(plugin, account: account.isEmpty ? nil : account) { self.signIn(request) }
                }
            })
        }
        // What its program asks; shown by itself while this page is open.
        if let prompt = task.prompts?.first {
            all.append(Group(L("Needs You"), note: [prompt.message, model.asker(of: prompt)].compactMap { $0 }.joined(separator: "\n")) { Row.button(prompt.title, "questionmark.bubble") { self.model.pluginService.desk.present(task.id) } })
        }
        return all
    }

    /// How far it is, with a button for the task's own fields: the engine declares them, and what the user does goes to it at once.
    func progress(of task: DownloadTask) -> Group {
        Group {
            Row.card(model.stateText(of: task), key: "progress", detail: [model.amountText(of: task), model.rateText([task])].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " \u{00B7} "),
                     buttons: model.options(of: task).isEmpty ? [] : [Action(L("Task Options"), "gearshape") { self.openOptions(of: task.id) }]).with { $0.fraction = task.state == .completed ? nil : task.fractionCompleted }
        }
    }

    private func openOptions(of id: UUID) {
        let folds = Folds()
        places.open(FormPage { [unowned self] in
            guard let task = model.store.task(id) else { return Form(L("Task Options")) }
            let all = model.options(of: task), off = Set(all.filter { !$0.isEnabled }.map(\.field.name))
            return Form(L("Task Options")).with { form in
                form.groups = FieldGroups(fields: all.map(\.field), values: task.descriptor?.options ?? [:], disabled: off, showsDetails: folds.isOpen, onDetails: { folds.isOpen.toggle() }) { field, value in
                    self.model.use(field, value, of: id)
                }.groups
            }
        }, .here)
    }

    /// What its engine gives to copy or to share.
    func links(of task: DownloadTask) -> Group? {
        let links = model.links(of: task)
        return links.isEmpty ? nil : Group { links.map { linkRow($0.title, $0.link) } }
    }

    /// The page an engine works with. For debugging: the user is told what can break the task.
    func show(_ shown: EnginePage) {
        places.open(FormPage(gone: shown.gone) {
            Form(shown.title, bar: [Action(L("Report a Problem"), "exclamationmark.bubble") { self.model.platform.open(URL(string: "https://github.com/HuJK/indium-download-manager/issues")!) }]).with {
                $0.web = WebPart(page: shown.page.web.flatMap(self.viewID))
            }
        }, .window)
        Task { _ = await ask(shown.note, title: shown.about, buttons: [(L("OK"), true)], over: shown.page.web) }
    }
}

/// Whether all of the fields are shown.
@MainActor @Observable
private final class Folds { var isOpen = false }
