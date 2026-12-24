import DMCore
import Foundation

/// One run of a plugin's program at the desk: `indium.web`, `indium.prompt`, and what the app has for it and it works with
/// by a code (`handle`): web pages, a file the user picked. For a task's engine, for a daemon, or for an interface.
/// Every environment sends the same arguments.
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
    /// Where `save` puts them; nil: there is no task yet.
    package var folder: (@MainActor () -> URL?)?
    private var work: [UUID: Task<Void, Never>] = [:]
    private var isOver = false

    init(_ owner: Owner, plugin: InstalledPlugin, web: WebPermissions?, desk: ProgramDesk,
         tell: @escaping @MainActor (JSHostValue, @escaping @MainActor () -> Void) -> Void) {
        self.owner = owner
        self.plugin = plugin
        self.web = web
        self.desk = desk
        tellProgram = tell
    }

    /// The run is over: its own pages close. A given page and an open question stay with the task.
    package func end() {
        guard !isOver else { return }
        isOver = true
        work.values.forEach { $0.cancel() }
        work = [:]
        refs.values.forEach { $0.handle?.release() }
        refs = [:]
        desk?.ended(self)
    }

    /// For `start`: the pages the task already has. The website of a question is not one of them: it comes back
    /// from `prompt.web`.
    package var pages: JSHostValue { .array((desk?.pages(of: owner) ?? []).filter { desk?.isAsked($0) != true }.map(value)) }

    /// Runs a call for a program that hears the answer in a message.
    package func run(_ call: @escaping @MainActor (ProgramSeat) async throws -> JSHostValue,
                     _ done: @escaping @MainActor (Result<JSHostValue, Error>) -> Void) {
        let id = UUID()
        work[id] = Task { [weak self] in
            guard let self else { return }
            let result: Result<JSHostValue, Error>
            do { result = .success(try await call(self)) } catch { result = .failure(error) }
            self.work[id] = nil
            if !self.isOver { done(result) }
        }
    }

    /// The calls by name, for the environments that send messages.
    package nonisolated static let names = ["web", "prompt", "handle"]
    /// How long a code lasts for a program that does not say when it is through with an event, in nanoseconds.
    package nonisolated static let codeLifetime: UInt64 = 10_000_000_000

    package func call(_ name: String, _ args: JSHostValue) async throws -> JSHostValue {
        switch name {
        case "web": try await web(args)
        case "handle": try await handle(args)
        default: try await prompt(args)
        }
    }

    // MARK: Handles

    /// Lets the program work with a file; what it is told of it.
    package func give(_ file: PickedFile) -> JSHostValue {
        let code = files.first { $0.value === file || $0.value.file == file.file }?.key ?? "f_" + UUID().uuidString.prefix(8).lowercased()
        files[code] = file
        return ["handle": .string(code), "name": .string(file.name), "size": .number(Double(file.size)), "type": file.type.map { .string($0) } ?? .null]
    }

    /// The answer it was for is given.
    package func takeBack(_ file: PickedFile) { files = files.filter { $0.value !== file } }

    /// Whether this code is of something it has.
    package func holds(_ code: String) -> Bool { files[code] != nil || desk?.pages(of: owner).contains { $0.id == code } == true }

    /// `{ handle, method, ... }`: a method of the thing behind a code.
    package func handle(_ args: JSHostValue) async throws -> JSHostValue {
        guard !isOver, let desk else { throw Self.over }
        let code = args["handle"]?.stringValue ?? "", method = args["method"]?.stringValue ?? ""
        if let page = desk.pages(of: owner).first(where: { $0.id == code }) { return try await use(page, method, args) }
        guard let file = files[code] else {
            throw JSHostError("InvalidStateError", code.hasPrefix("f_") ? "the file is gone" : "the page is closed")
        }
        switch method {
        case "read":
            guard let offset = args["offset"]?.doubleValue.flatMap({ Int64(exactly: $0) }), let length = args["length"]?.doubleValue.flatMap({ Int(exactly: $0) }) else {
                throw JSHostError.typeError("read needs an offset and a length")
            }
            let copy = file.file
            do {
                return .string(try await Task.detached { try file.read(offset, length, from: copy) }.value.base64EncodedString())
            } catch { throw JSHostError.typeError(error.localizedDescription) }
        case "save":
            guard let folder = folder?() else { throw JSHostError("InvalidStateError", "there is no task yet to save it for") }
            do { try file.save(args["path"]?.stringValue ?? "", in: folder) } catch { throw JSHostError.typeError(error.localizedDescription) }
            return .null
        default:
            throw JSHostError.typeError("a file has no method \(method)")
        }
    }

    // MARK: Pages

    package func web(_ args: JSHostValue) async throws -> JSHostValue {
        guard !isOver, let desk else { throw Self.over }
        let action = args["action"]?.stringValue ?? ""
        if action == "open" {
            let page = try desk.open(self, userAgent: args["userAgent"]?.stringValue)
            do {
                if args["record"]?.stringValue == "mse" { try record(page, true) }
                if let url = args["url"], !url.isNull { try await navigate(page, args) }
            } catch {
                page.end()
                throw error
            }
            return value(page)
        }
        if action == "pages" { return pages }
        throw JSHostError.typeError("web: \"open\" and \"pages\"; the rest are methods of a page (handle)")
    }

    private func use(_ page: any ProgramPage, _ method: String, _ args: JSHostValue) async throws -> JSHostValue {
        switch method {
        case "navigate":
            try await navigate(page, args)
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
        ["id": .string(page.id), "url": page.url.map { .string($0.absoluteString) } ?? .null, "title": .string(page.title),
         "loading": .bool(page.isLoading), "given": .bool(page.isGiven), "moved": .bool(page.isMoved)]
    }

    func happened(_ event: ProgramPageEvent, on page: any ProgramPage) {
        var payload: [String: JSHostValue] = ["page": value(page)]
        var code: String?
        switch event {
        case .navigation(let state, let error):
            payload["type"] = "navigation"
            payload["state"] = .string(state)
            payload["error"] = error.map { .string($0) }
        case .message(let data, let url, let mainFrame):
            payload["type"] = "message"
            payload["data"] = data
            payload["url"] = url.map { .string($0.absoluteString) } ?? .null
            payload["mainFrame"] = .bool(mainFrame)
        case .found(let kind, let ref, let details):
            let name = "p_" + UUID().uuidString.prefix(8).lowercased()
            refs[name] = ref
            code = name
            payload.merge(details) { $1 }
            payload["type"] = .string(kind)
            payload["ref"] = .string(name)
        case .closed(let by):
            payload["type"] = "closed"
            payload["by"] = .string(by)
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

    /// `ask`: `{ value }`, `{ page }` (a website that is on screen now), or null when the user closed it. `closed`:
    /// until they close that website. `end`: the program is done with it.
    package func prompt(_ args: JSHostValue) async throws -> JSHostValue {
        guard !isOver, let desk else { throw Self.over }
        let id = args["id"]?.stringValue ?? ""
        switch args["action"]?.stringValue {
        case "ask":
            let prompt = try prompt(from: args)
            if prompt.kind == .files, let known = desk.known(prompt, for: owner.task) { return ["value": .array(known.map { .number(Double($0)) }), "id": .string(prompt.id)] }
            switch try await desk.ask(prompt, self) {
            case .answered(let value): return ["value": JSHostValue(json: value) ?? .null, "id": .string(prompt.id)]
            case .shown:
                let page = desk.pages(of: owner).last { desk.isAsked($0) }
                return ["page": page.map(value) ?? .null, "id": .string(prompt.id)]
            case .cancelled: return .null
            case .failed(let error): throw error
            case .left: throw CancellationError()
            }
        case "closed":
            await desk.waitForClose(id, self)
        case "end":
            desk.finish(id, try args["value"]?.decode(JSONValue.self), self)
        default:
            throw JSHostError.typeError("unknown prompt action")
        }
        return .null
    }

    /// Waits until a program may show a page of its own (a Gopeed extension's window).
    package func waitForTurn(_ title: String) async throws {
        // Its event is over, what it made still works (a stream): nobody to wait for.
        guard !isOver, let desk else { return }
        let prompt = TaskPrompt(id: UUID().uuidString, kind: .open, plugin: plugin.id, title: title)
        guard case .shown = try await desk.ask(prompt, self) else { throw CancellationError() }
    }

    private func prompt(from args: JSHostValue) throws -> TaskPrompt {
        guard let kind = args["kind"]?.stringValue.flatMap(TaskPrompt.Kind.init(rawValue:)), kind != .open else {
            throw JSHostError.typeError("a prompt is a form, a list of files, a web or a page")
        }
        func text(_ key: String) -> String? { args[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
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
        case .open: break
        }
        return prompt
    }

    private nonisolated static let over = JSHostError("InvalidStateError", "the program is not running here any more")
}

extension ProgramSeat {
    /// `indium.web`, `indium.prompt` and `indium.handle` in a script's runtime.
    /// - Parameter seat: whose call it is, from its arguments.
    nonisolated static func install(_ runtime: JSRuntimeHost, seat: @escaping @MainActor @Sendable (JSHostValue) -> ProgramSeat?) {
        func op(_ call: @escaping @MainActor @Sendable (ProgramSeat, JSHostValue) async throws -> JSHostValue) -> JSAsyncOp {
            { args, completion in
                let work = Task { @MainActor in
                    guard let seat = seat(args) else { return completion(.failure(over)) }
                    do { completion(.success(try await call(seat, args))) } catch let error as JSHostError {
                        completion(.failure(error))
                    } catch is CancellationError {
                        completion(.failure(JSHostError("AbortError", "the program ended")))
                    } catch {
                        completion(.failure(JSHostError("Error", error.localizedDescription)))
                    }
                }
                return { work.cancel() }
            }
        }
        runtime.registerAsyncOp("indium.web", op { try await $0.web($1) })
        runtime.registerAsyncOp("indium.handle", op { try await $0.handle($1) })
        runtime.registerWaitingOp("indium.prompt", op { try await $0.prompt($1) })
    }
}
