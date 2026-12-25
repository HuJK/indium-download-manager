import DMApple
import DMCore
import DMRuntime
import SwiftUI
import UserNotifications
import WebKit

/// Shows what plugins' programs ask the user (`indium.prompt`, docs/architecture-next.md section 7): a sheet over whatever is
/// on screen, which only its own buttons close. A question whose task the user is not looking at waits with the task;
/// the user is told, once.
@MainActor
final class PromptPresenter: NSObject, ProgramPrompter {
    weak var model: AppModel?
    private var sheets: [ObjectIdentifier: UIViewController] = [:]

    func show(_ question: ProgramQuestion) {
        guard let model else { return }
        let sheet = PromptSheet(rootView: AnyView(PromptView(question: question).environment(model)))
        sheet.isModalInPresentation = true // nothing is answered by a swipe
        let key = ObjectIdentifier(question)
        sheets[key] = sheet
        forget(question)
        let present = { [weak self, weak sheet] in
            guard let sheet else { return }
            Screens.present(sheet) { [weak self, weak sheet] in sheet != nil && self?.sheets[key] === sheet }
        }
        // What was under it closed, and it went along: still a question.
        sheet.onGone = { [weak self, weak sheet] in
            if let sheet, self?.sheets[key] === sheet { present() }
        }
        present()
    }

    func hide(_ question: ProgramQuestion) {
        forget(question)
        if let sheet = sheets.removeValue(forKey: ObjectIdentifier(question)) { Screens.dismiss(sheet) }
    }

    func remind(_ question: ProgramQuestion) {
        guard let model, let id = question.task else { return }
        let task = model.store.task(id)?.title ?? question.plugin?.manifest.name ?? ""
        if model.isInForeground {
            return model.showBanner(L("\"\(task)\" needs you: \(question.prompt.title)"), seconds: 8, onTap: { [weak model] in model?.pluginService.desk.present(id) })
        }
        let content = UNMutableNotificationContent()
        content.title = L("\"\(task)\" needs you")
        content.body = question.prompt.summary
        content.userInfo = ["task": id.uuidString]
        let request = UNNotificationRequest(identifier: Self.notification(id), content: content, trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            // Quiet ones need no question; the user can make them louder, or turn them off.
            guard (try? await center.requestAuthorization(options: [.alert, .sound, .provisional])) == true else { return }
            try? await center.add(request)
        }
    }

    private func forget(_ question: ProgramQuestion) {
        guard let id = question.task else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notification(id)])
    }

    private static func notification(_ task: UUID) -> String { "prompt-\(task.uuidString)" }
}

extension PromptPresenter: UNUserNotificationCenterDelegate {
    /// Tapped: the app comes to the front, and the question with it.
    /// Not the `async` form: UIKit ends the app when it hears "done" outside the main thread.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["task"] as? String).flatMap(UUID.init(uuidString:))
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let id, let model = self.model {
                    model.selectedTab = .downloads
                    model.pluginService.desk.present(id)
                }
            }
            done()
        }
    }
}

private final class PromptSheet: UIHostingController<AnyView> {
    var onGone: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Something over the whole screen covers it, or it is off for good: known once UIKit is through.
        Task { if presentingViewController == nil { onGone?() } }
    }
}

/// One question. The app draws the frame: which plugin asks, for which task, and the way out.
private struct PromptView: View {
    @Environment(AppModel.self) private var model
    let question: ProgramQuestion
    @State private var written: [String: JSONValue] = [:]
    @State private var ticked: Set<Int>?
    @State private var picking = false
    @State private var failure: String?
    private var chosen: Set<Int> { ticked ?? Set((prompt.files ?? []).indices) }

    private var prompt: TaskPrompt { question.prompt }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(prompt.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { question.answer(nil) } }
                    if prompt.kind == .files {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Download") { question.answer(.array(chosen.sorted().map { .number(Double($0)) })) }.disabled(chosen.isEmpty)
                        }
                    }
                    if prompt.kind == .form {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Send") { question.answer(prompt.answer(written)) }.disabled(!prompt.missing(in: written).isEmpty)
                        }
                    }
                }
        }
    }

    /// Who asks: never the plugin's to write.
    private var asker: String {
        let task = question.task.flatMap { model.store.task($0)?.title }
        // An engine of the app's own.
        guard let name = question.plugin?.manifest.name else { return task ?? "" }
        guard let task else { return L("Asked by the plug-in \"\(name)\"") }
        return L("Asked by the plug-in \"\(name)\", for the task \"\(task)\"")
    }

    @ViewBuilder
    private var content: some View {
        switch prompt.kind {
        case .form:
            Form {
                Section { if let message = prompt.message { Text(message) } } footer: { Text(asker) }
                PluginFieldsSection(fields: prompt.fields ?? [], values: [:]) { field, value in
                    written[field.name] = value
                    // A button in a form is an answer by itself.
                    if field.kind == .action { question.answer(prompt.answer(written)) }
                }
            }
        case .files:
            Form {
                Section { FileChoiceRows(files: prompt.files ?? [], chosen: Binding(get: { chosen }, set: { ticked = $0 })) } header: { Text(asker).textCase(nil) }
            }
        case .folder:
            Form {
                Section {
                    if let message = prompt.message { Text(message) }
                    LabeledContent("Access") { FolderAccess(writable: prompt.writes == true) }
                } footer: { Text(asker) }
                Section {
                    Button { picking = true } label: { Label("Choose Folder", systemImage: "folder.badge.questionmark") }
                } footer: {
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { if case .success(let url) = $0 { give(url) } }
        case .web:
            VStack(spacing: 0) {
                note
                if let page = question.page as? ProgramWebPage { PromptWebsite(webView: page.page.webView) } else { Spacer() }
            }
        case .page:
            VStack(spacing: 0) {
                note
                if let plugin = question.plugin { PluginWebView(plugin: plugin, model: model, entry: prompt.entry, question: question).ignoresSafeArea(edges: .bottom) }
            }
        case .open:
            EmptyView()
        }
    }

    private func give(_ url: URL) {
        guard let folders = model.pluginService.desk.folders else { return }
        do {
            let folder = try folders.add(url, plugin: prompt.plugin, task: question.task, question: prompt.id, writing: prompt.writes == true)
            question.answer(.string(folder.id))
        } catch { failure = error.localizedDescription }
    }

    private var note: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let message = prompt.message { Text(message).font(.callout) }
            Text(asker).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal).padding(.vertical, 8)
    }
}

/// What a plug-in may do in a folder of the user's.
struct FolderAccess: View {
    let writable: Bool
    var body: some View { Text(writable ? "Read and Write" : "Read Only") }
}

/// A website the program watches, under a bar of the app's with where it is.
private struct PromptWebsite: View {
    @State private var address: PageAddress

    init(webView: WKWebView) { _address = State(initialValue: PageAddress(webView)) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: address.isSecure ? "lock.fill" : "lock.open.trianglebadge.exclamationmark").foregroundStyle(address.isSecure ? Color.secondary : .orange)
                Text(address.host).lineLimit(1).truncationMode(.head)
                Spacer()
                if address.isLoading { ProgressView().controlSize(.small) }
            }
            .font(.footnote)
            .padding(.horizontal).padding(.vertical, 6)
            .background(.bar)
            WebViewHolder(webView: address.webView).ignoresSafeArea(edges: .bottom)
        }
    }
}

@MainActor
@Observable
private final class PageAddress {
    @ObservationIgnored let webView: WKWebView
    private(set) var host = ""
    private(set) var isSecure = false
    private(set) var isLoading = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init(_ webView: WKWebView) {
        self.webView = webView
        observations = [
            webView.observe(\.url, options: .initial) { [weak self] view, _ in MainActor.assumeIsolated { self?.host = view.url?.host ?? "" } },
            webView.observe(\.hasOnlySecureContent, options: .initial) { [weak self] view, _ in MainActor.assumeIsolated { self?.isSecure = view.hasOnlySecureContent } },
            webView.observe(\.isLoading, options: .initial) { [weak self] view, _ in MainActor.assumeIsolated { self?.isLoading = view.isLoading } },
        ]
    }
}

private struct WebViewHolder: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isUserInteractionEnabled = true
        webView.accessibilityElementsHidden = false
        webView.frame = view.bounds
        view.addSubview(webView)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
