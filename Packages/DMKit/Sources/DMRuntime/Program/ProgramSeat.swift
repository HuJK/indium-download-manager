import DMCore
import Foundation

/// One run of a plugin's program at the desk: `web`, `prompt`, `page` and `file` of the interface (Wasm/wit/indium.wit), and what
/// the app has for it and it works with by a code: web pages, a file the user picked. For a task's engine, for a daemon,
/// or for an interface.
@MainActor
public final class ProgramSeat {
    package enum Owner: Hashable {
        case task(UUID)
        /// One file of a task whose files have programs of their own (`builtin/gopeed`).
        case file(UUID, of: UUID)
        /// An interface's runtime, a daemon's own, or an engine that is asked about an address.
        case interface(UUID)

        var task: UUID? {
            switch self {
            case .task(let id), .file(_, let id): id
            case .interface: nil
            }
        }
    }

    let owner: Owner
    let plugin: InstalledPlugin
    let web: WebPermissions?
    /// The questions this run has asked.
    var asked: Set<String> = []
    private let tellProgram: @MainActor (JSHostValue, @escaping @MainActor () -> Void) -> Void
    private weak var desk: ProgramDesk?
    /// What its pages found, while the program has not answered.
    private var refs: [String: PluginRequestRef] = [:]
    /// The files it was given, by code.
    private var files: [String: PickedFile] = [:]
    /// Those, and the folders it was given: for the functions of both.
    private let handles: HandleFiles
    private var folders: Set<String> = []
    /// Where `file.save` puts them; nil: there is no task yet.
    package var folder: (@MainActor () -> URL?)?
    private var isOver = false

    init(_ owner: Owner, plugin: InstalledPlugin, web: WebPermissions?, files: HandleFiles, desk: ProgramDesk,
         tell: @escaping @MainActor (JSHostValue, @escaping @MainActor () -> Void) -> Void) {
        self.owner = owner
        self.plugin = plugin
        self.web = web
        handles = files
        self.desk = desk
        tellProgram = tell
    }

    /// The run is over: its own pages close. A given page and an open question stay with the task.
    package func end() {
        guard !isOver else { return }
        isOver = true
        refs.values.forEach { $0.handle?.release() }
        refs = [:]
        files.keys.forEach(handles.take)
        folders.forEach(handles.take)
        desk?.ended(self)
    }

    /// For `start`: the pages the task already has. The website of a question is not one of them: it comes back
    /// from `prompt.web`. One that was given and is gone is there, too, and says why.
    package var pages: JSHostValue {
        .array((desk?.pages(of: owner) ?? []).filter { desk?.isAsked($0) != true }.map(value) + [desk?.lostPage(of: owner)?.value].compactMap { $0 })
    }

    package func call(_ method: String, _ args: JSHostValue) async throws -> JSHostValue {
        guard !isOver else { throw Self.over }
        let parts = method.split(separator: ".", maxSplits: 1).map(String.init), name = parts.last ?? ""
        return try await parts.first == "prompt" ? prompt(name, args) : web(name, args)
    }

    /// An operation of a page it has.
    package func use(_ id: String, _ operation: String, _ args: JSHostValue) async throws -> JSHostValue {
        guard !isOver, let desk else { throw Self.over }
        guard let page = desk.pages(of: owner).first(where: { $0.id == id }) else {
            let lost = desk.lostPage(of: owner)
            throw HandleKind.page.gone(lost?.id == id ? lost!.why : "the page is closed")
        }
        return try await use(page, operation, args)
    }

    // MARK: Handles

    /// Lets the program work with a file; what it is told of it.
    package func give(_ file: PickedFile) -> JSHostValue {
        let code = files.first { $0.value === file || $0.value.file == file.file }?.key ?? "f_" + UUID().uuidString.prefix(8).lowercased()
        files[code] = file
        let own = file.file.deletingLastPathComponent()
        handles.give(code, .init(kind: .file, name: file.name) { own })
        return HandleKind.file.handle(code, ["name": .string(file.name), "size": .number(Double(file.size)), "type": file.type.map { .string($0) } ?? .null, "gone": .null])
    }

    /// The app's copy is no more.
    package static func lostFile(_ name: String) -> JSHostValue {
        HandleKind.file.handle("f_" + UUID().uuidString.prefix(8).lowercased(),
                               ["name": .string(name), "size": .number(0), "type": .null, "gone": .string(L("The file is no longer there. Pick it again"))])
    }

    /// The answer it was for is given.
    package func takeBack(_ file: PickedFile) {
        for (code, one) in files where one === file {
            files[code] = nil
            handles.take(code)
        }
    }

    /// Lets it work with a folder of the user's.
    private func give(_ folder: PickedFolders.Folder, _ all: PickedFolders) -> JSHostValue {
        folders.insert(folder.id)
        handles.give(folder.id, .init(kind: .folder, writable: folder.writable) { [weak all] in all?.url(folder.id) })
        return HandleKind.folder.handle(folder.id, ["name": .string(all.name(folder)), "writable": .bool(folder.writable)])
    }

    /// The user took the folder back.
    func lose(_ folder: String) { if folders.remove(folder) != nil { handles.take(folder) } }

    package func holds(_ kind: HandleKind, _ id: String) -> Bool {
        kind == .file ? files[id] != nil : desk?.pages(of: owner).contains { $0.id == id } == true || desk?.lostPage(of: owner)?.id == id
    }

    /// `file.save`.
    package func save(_ id: String, _ args: JSHostValue) throws -> JSHostValue {
        guard let file = files[id] else { throw HandleKind.file.gone() }
        guard let folder = folder?() else { throw JSHostError("InvalidStateError", "there is no task yet to save it for") }
        do { try file.save(args["path"]?.stringValue ?? "", in: folder) } catch { throw JSHostError.typeError(error.localizedDescription) }
        return .null
    }

    // MARK: Pages

    private func web(_ method: String, _ args: JSHostValue) async throws -> JSHostValue {
        guard let desk else { throw Self.over }
        if method == "pages" { return pages }
        let options = args["options"] ?? .null
        let page = try desk.open(self, userAgent: options["userAgent"]?.stringValue)
        do {
            if options["record"]?.stringValue == "mse" { try record(page, true) }
            if let url = options["url"], !url.isNull { try await navigate(page, options) }
        } catch {
            page.end()
            throw error
        }
        return value(page)
    }

    private func use(_ page: any ProgramPage, _ method: String, _ args: JSHostValue) async throws -> JSHostValue {
        switch method {
        case "navigate":
            try await navigate(page, args["options"] ?? .null)
            return value(page)
        case "state":
            return value(page)
        case "evaluate":
            return try await page.evaluate(args["body"]?.stringValue ?? "", arg: args["arg"] ?? .null)
        case "addScript":
            try page.addScript(args["source"]?.stringValue ?? "", atEnd: args["runAt"]?.stringValue == "end")
        case "record":
            guard args["kind"]?.stringValue == "mse" else { throw JSHostError.typeError("record: \"mse\" is the only kind") }
            try record(page, args["on"]?.boolValue ?? true)
        case "close":
            if page.isMoved { throw JSHostError("InvalidStateError", "a subtask has this page: it closes with it") }
            if desk?.isAsked(page) == true { throw JSHostError("InvalidStateError", "the user has this page open: it closes when indium.prompt.web is done") }
            page.end()
        default:
            guard let action = ProgramPageAction(rawValue: method) else { throw JSHostError.typeError("a page has no method \(method)") }
            page.perform(action)
        }
        return .null
    }

    private func navigate(_ page: any ProgramPage, _ args: JSHostValue) async throws {
        guard let text = args["url"]?.stringValue, let url = URL(string: text), ["http", "https", "about"].contains(url.scheme?.lowercased() ?? "") else {
            throw JSHostError.typeError("an http(s) URL is needed")
        }
        let timeout = min(max(args["timeout"]?.doubleValue ?? 30, 1), 300)
        try await page.navigate(url, timeout: timeout, until: PluginWebPageWaitUntil(rawValue: args["until"]?.stringValue ?? "load") ?? .load)
    }

    private func record(_ page: any ProgramPage, _ on: Bool) throws {
        guard page.isGiven || web?.sniffs("mse") == true else { throw JSHostError.typeError("this plugin did not declare web.sniff \"mse\" here") }
        try page.record(on)
    }

    private func value(_ page: any ProgramPage) -> JSHostValue {
        HandleKind.page.handle(page.id, ["url": page.url.map { .string($0.absoluteString) } ?? .null, "title": .string(page.title),
                                         "loading": .bool(page.isLoading), "given": .bool(page.isGiven), "moved": .bool(page.isMoved),
                                         "gone": .null])
    }

    func happened(_ event: ProgramPageEvent, on page: any ProgramPage) {
        var payload: [String: JSHostValue] = ["page": value(page)]
        var code: String?
        switch event {
        case .navigation(let state, let error):
            payload["detail"] = ["navigation": ["state": .string(state), "error": error.map { .string($0) } ?? .null]]
        case .message(let data, let url, let mainFrame):
            payload["detail"] = ["message": ["data": data, "url": url.map { .string($0.absoluteString) } ?? .null, "mainFrame": .bool(mainFrame)]]
        case .found(let kind, let ref, let details):
            let name = "p_" + UUID().uuidString.prefix(8).lowercased()
            refs[name] = ref
            code = name
            payload["detail"] = .object([kind: .object(details.merging(["ref": .string(name)]) { $1 })])
        case .closed(let by):
            payload["detail"] = ["closed": .string(by)]
        }
        if let id = owner.task { payload["task"] = .string(id.uuidString) }
        tellProgram(.object(payload)) { [weak self] in
            // The code lasts as long as the answer to it takes.
            if let code { self?.refs.removeValue(forKey: code)?.handle?.release() }
        }
    }

    // MARK: Codes

    /// What a code stands for, once.
    package func take(_ code: String) -> PluginRequestRef? { refs.removeValue(forKey: code) }

    /// Puts what the program's codes stand for into an order; returns the thing itself, when the app has it.
    package func fill(_ order: inout SubtaskOrder) throws -> (any TaskHandle)? {
        var found: [Int: PluginRequestRef] = [:]
        for (i, file) in order.files.enumerated() {
            guard let code = file.request.ref else { continue }
            guard let ref = refs[code] else { throw SubtaskError.noHandles }
            found[i] = ref
        }
        let named = order.engine == TaskDescriptor.auto ? nil : order.engine
        for ref in found.values where !ref.reissue {
            guard order.files.count == 1, named == nil || named == ref.handle?.engine.id else { throw SubtaskError.oneHandle }
        }
        var handle: (any TaskHandle)?
        for (i, ref) in found {
            if let code = order.files[i].request.ref { refs[code] = nil }
            if let own = ref.handle {
                if order.files.count == 1, named == nil || named == own.engine.id { handle = own } else { own.discard() }
            }
            order.files[i].request = ref.request
            if order.files[i].name.isEmpty { order.files[i].name = ref.name ?? "" }
            if order.files[i].size == nil { order.files[i].size = ref.size }
            if order.engine == nil, handle == nil { order.engine = ref.engine }
        }
        return handle
    }

    // MARK: Questions

    private func prompt(_ method: String, _ args: JSHostValue) async throws -> JSHostValue {
        guard let desk else { throw Self.over }
        switch method {
        case "closed":
            await desk.waitForClose(args["id"]?.stringValue ?? "", self)
            return .null
        case "end":
            desk.finish(args["id"]?.stringValue ?? "", try args["answer"]?.decode(JSONValue.self), self)
            return .null
        default: break
        }
        let prompt = try question(method, args)
        if prompt.kind == .files, let known = desk.known(prompt, for: owner.task) { return .array(known.map { .number(Double($0)) }) }
        if prompt.kind == .folder {
            guard let all = desk.folders else { throw JSHostError("NotSupportedError", "no folder can be picked here") }
            if args["again"]?.boolValue != true, let known = all.known(plugin: plugin.id, task: owner.task, question: prompt.id, writing: prompt.writes == true) { return give(known, all) }
        }
        switch try await desk.ask(prompt, self) {
        case .answered(let value):
            if prompt.kind == .folder { return desk.folders.flatMap { all in value.stringValue.flatMap(all.folder).map { give($0, all) } } ?? .null }
            let answer = JSHostValue(json: value) ?? .null
            return prompt.kind == .web ? ["answer": answer] : answer
        case .shown: return ["page": desk.pages(of: owner).last { desk.isAsked($0) }.map(value) ?? .null]
        case .cancelled: return .null
        case .failed(let error): throw error
        case .left: throw CancellationError()
        }
    }

    /// Waits until a program may show a page of its own (a Gopeed extension's window).
    package func waitForTurn(_ title: String) async throws {
        // Its event is over, what it made still works (a stream): nobody to wait for.
        guard !isOver, let desk else { return }
        let prompt = TaskPrompt(id: UUID().uuidString, kind: .open, plugin: plugin.id, title: title)
        guard case .shown = try await desk.ask(prompt, self) else { throw CancellationError() }
    }

    private func question(_ method: String, _ args: JSHostValue) throws -> TaskPrompt {
        guard let kind = TaskPrompt.Kind(rawValue: method), kind != .open else { throw JSHostError.typeError("there is no prompt.\(method)") }
        let about = args["question"] ?? .null
        func text(_ key: String) -> String? { (about[key] ?? args[key])?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
        let title = text("title") ?? plugin.manifest.name
        var prompt = TaskPrompt(id: text("id") ?? "\(kind.rawValue):\(title)", kind: kind, plugin: plugin.id, title: title, message: text("message"))
        switch kind {
        case .files:
            guard let files = try? args["files"]?.decode([OfferedFile].self), !files.isEmpty else { throw JSHostError.typeError("prompt.files needs files, each with a name") }
            return .files(files, plugin: plugin.id)
        case .form:
            let fields: [PluginField]
            do { fields = try args["fields"]?.decode([PluginField].self) ?? [] } catch { throw JSHostError.typeError("prompt.form: the fields are not as in the manifest's settings") }
            guard !fields.isEmpty else { throw JSHostError.typeError("prompt.form needs fields") }
            prompt.fields = fields
        case .web:
            guard let web else { throw JSHostError.typeError("prompt.web needs permissions.web") }
            guard let url = text("url").flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                throw JSHostError.typeError("prompt.web needs an http(s) url")
            }
            guard web.navigate.contains(where: { $0.matches(host: url.host ?? "") }) else {
                throw JSHostError("NotAllowedError", "\(url.host ?? "") is not in the plugin's permissions.web.navigate")
            }
            prompt.url = url
        case .page:
            guard let entry = text("entry"), let file = try? EngineFolder.url(entry, in: plugin.directory),
                  FileManager.default.fileExists(atPath: file.path) else {
                throw JSHostError.typeError("prompt.page: there is no file \(text("entry") ?? "") in the plugin")
            }
            prompt.entry = entry
            prompt.params = try args["params"]?.decode(JSONValue.self)
        case .folder: prompt.writes = args["write"]?.boolValue ?? false
        case .open: break
        }
        return prompt
    }

    private nonisolated static let over = JSHostError("InvalidStateError", "the program is not running here any more")
}
