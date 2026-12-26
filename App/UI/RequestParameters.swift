import DMCore
import SwiftUI

/// What an engine gets of one request, all of it (user decision 2026-12-23): what is text can be changed
/// here before the task is made. For use inside a form's section.
struct RequestParameters: View {
    let form: EngineForm
    @Binding var request: TaskRequest
    /// Whose login goes along (`cookies: "jar"`).
    let login: String?
    /// The parameters the user wrote something unreadable in; "Downloads" waits for them. `key` tells requests apart.
    @Binding var unreadable: Set<String>
    let key: String
    @State private var drafts: [String: String] = [:]
    @State private var showsAll = false

    var body: some View {
        // The app owns the cookies then, and never shows them.
        let texts = form.parameters.filter { $0.isWritten && !($0 == .cookie && request.usesCookieJar) }
        let shown = texts.filter { showsAll || $0.required || drafts[$0.name] != nil || request.fills($0) }
        ForEach(shown) { row($0) }
        if request.usesCookieJar {
            ReadOnlyParameter(title: L("Logins"), text: login.map { L("The app attaches the login of \"\($0)\"") } ?? L("The app attaches the plug-in's login"))
        }
        if let raw = request.rawURL, raw != request.url { ReadOnlyParameter(title: L("Original Link"), text: raw.absoluteString) }
        if !request.labels.isEmpty {
            ReadOnlyParameter(title: L("Tags"), text: request.labels.sorted { $0.key < $1.key }.map { L("\($0.key): \($0.value)") }.joined(separator: "\n"))
        }
        if shown.count < texts.count {
            Button("Fill In Other Parameters (\(texts.count - shown.count))") { withAnimation { showsAll = true } }
        }
    }

    private func id(_ parameter: EngineParameter) -> String { key + "/" + parameter.name }

    private func row(_ parameter: EngineParameter) -> some View {
        let bad = unreadable.contains(id(parameter))
        return VStack(alignment: .leading, spacing: 3) {
            Text(parameter.title).font(.caption).foregroundStyle(.secondary)
            if case .choice(let options) = parameter.kind { choice(parameter, options) } else { field(parameter) }
            if bad {
                Text(problem(parameter)).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func choice(_ parameter: EngineParameter, _ options: [EngineParameter.Option]) -> some View {
        let value = request.text(of: parameter)
        // A plugin may ask for something the list does not have, a certain version of a browser.
        let all = options.contains { $0.value == value } ? options : options + [.init(value, value)]
        return Picker(parameter.title, selection: Binding(get: { value }, set: { request.set(parameter, to: $0) })) {
            ForEach(all, id: \.value) { Text($0.title).tag($0.value) }
        }
        .labelsHidden()
        // A menu keeps room beside its text; the text stands under the title.
        .padding(.leading, -12)
    }

    private func field(_ parameter: EngineParameter) -> some View {
        TextField(parameter.title, text: Binding(get: { drafts[parameter.name] ?? request.text(of: parameter) }, set: { text in
            drafts[parameter.name] = text
            if request.set(parameter, to: text) { unreadable.remove(id(parameter)) } else { unreadable.insert(id(parameter)) }
        }), prompt: Text(prompt(parameter)), axis: .vertical)
            .labelsHidden()
            .lineLimit(1...8)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType([.url, .proxy].contains(parameter) ? .URL : .default)
    }

    private func problem(_ parameter: EngineParameter) -> String {
        switch parameter {
        case .url: L("This link can't be downloaded")
        case .headers: L("One per line, written as \"Name: value\". Cookies have their own field")
        case .proxy: L("Written as \"socks5://host:port\" or \"http://host:port\"; \"none\" means no proxy")
        default: L("Can't be read")
        }
    }

    private func prompt(_ parameter: EngineParameter) -> String {
        switch parameter {
        case .cookie: "a=1; b=2"
        case .headers: "Referer: https://example.com/"
        case .proxy: "socks5://127.0.0.1:9050"
        default: ""
        }
    }
}

/// A parameter the user can look at and not change.
struct ReadOnlyParameter: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "lock.fill").imageScale(.small).accessibilityLabel("Can't be changed")
            }
            .font(.caption).foregroundStyle(.secondary)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A handle, in words (`TaskHandle.stringify`), as things go on.
struct HandleParameter: View {
    let title: String
    let handle: any TaskHandle

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in ReadOnlyParameter(title: title, text: handle.stringify()) }
    }
}
