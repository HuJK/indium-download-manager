import Foundation

// Subtasks (user decision 2026-12-23): a task's program asks the app for another task of its own, with the
// calling convention an interface makes tasks with (`indium.tasks.create`). There is no window: the user
// agreed to the task it works for. Only built-in engines, one level, no row of its own in the list, and what
// it makes goes into the folder of the task it works for, which hears how it goes and decides what then.

/// What a subtask is besides a task.
public struct Subtask: Codable, Hashable, Sendable {
    /// The task it works for.
    public var parent: UUID
    /// That task's program paused it: it stays so when the task goes on.
    public var held = false
    /// Its files are in the folder of the task it works for.
    public var delivered = false
    /// The rules it was given besides those it inherits.
    public var firewall: FirewallRules?
    /// The file of that task it gets, where the app made it (`DownloadTask.bySubtasks`).
    public var entry: UUID?

    public init(parent: UUID, firewall: FirewallRules? = nil, entry: UUID? = nil) {
        self.parent = parent
        self.entry = entry
        self.firewall = firewall
    }
}

/// `create`: what a task asks for.
public struct SubtaskOrder: Hashable, Sendable {
    /// Where each file goes in the task's folder, and what to fetch.
    public var files: [ResolvedFile]
    /// A built-in engine's id, or `auto` for the one that fits best; nil: `builtin/http`.
    public var engine: String?
    public var options: [String: JSONValue]
    /// More rules, besides the ones the app gives every subtask.
    public var firewall: FirewallRules?

    public init(files: [ResolvedFile], engine: String? = nil, options: [String: JSONValue] = [:], firewall: FirewallRules? = nil) {
        self.files = files
        self.engine = engine
        self.options = options
        self.firewall = firewall
    }

    /// `{ files, engine?, options?, firewall? }`, as every environment sends it.
    public init(json: JSONValue) throws {
        files = try (json["files"]?.arrayValue ?? []).map { try ResolvedFile(json: $0) }
        engine = json["engine"]?.stringValue
        options = json["options"]?.objectValue ?? [:]
        if let rules = json["firewall"], rules != .null {
            do { firewall = try JSONDecoder().decode(FirewallRules.self, from: JSONEncoder().encode(rules)) } catch { throw SubtaskError.badFirewall }
        }
    }
}

extension ResolvedFile {
    /// An address, or `{ name?, path?, size?, url | request, labels? }`, as programs name a file everywhere: for a task, for
    /// a subtask, in an engine's list. A request is an address or `{ url, method?, headers?, body?, cookies?, labels?,
    /// proxy?, fingerprint?, skipVerify? }`; `{ ref }` in the place of either: what a page found, which the app has.
    /// - Parameter base: what a file that says no address is of, and what a short address starts from; nil: it needs a whole one.
    public init(json file: JSONValue, base: TaskRequest? = nil) throws {
        let value = file.stringValue == nil ? file["request"] ?? file : file
        let labels = (file["labels"]?.objectValue ?? [:]).merging(value["labels"]?.objectValue ?? [:]) { $1 }.compactMapValues(\.stringValue)
        func own() throws -> TaskRequest {
            if let ref = value["ref"]?.stringValue?.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
               let url = URL(string: "\(TaskRequest.refScheme):\(ref)") { return TaskRequest(url: url) }
            guard let address = value.stringValue ?? value["url"]?.stringValue else {
                guard var request = base, value["url"] ?? .null == .null else { throw SubtaskError.badRequest }
                if request.rawURL == nil { request.rawURL = request.url }
                return request
            }
            guard let url = base.map({ LinkText.url(address, relativeTo: $0.url) }) ?? LinkText.url(address), url.scheme != nil else {
                if base == nil { throw SubtaskError.badRequest }
                throw UserFacingError(L("The plug-in returned a bad address: \(address)"))
            }
            let connection = try ConnectionOptions(readingProxy: value["proxy"]?.stringValue, fingerprint: value["fingerprint"]?.stringValue,
                                                   skipVerify: value["skipVerify"] == .bool(true))
            let jar = value["cookies"]?.stringValue == TaskRequest.jar
            // With `cookies: "jar"` the app owns the Cookie header (plan section 9).
            let headers = (value["headers"]?.objectValue ?? [:]).compactMapValues(\.stringValue).filter { !jar || $0.key.lowercased() != "cookie" }
            return TaskRequest(url: url, method: value["method"]?.stringValue ?? "GET", headers: headers, body: value["body"]?.stringValue,
                               rawURL: base.map { $0.rawURL ?? $0.url }, cookies: value["cookies"]?.stringValue, connection: connection)
        }
        var request = try own()
        request.labels.merge(labels) { $1 }
        self.init(name: file["name"]?.stringValue ?? "", path: file["path"]?.stringValue ?? "", size: file["size"]?.numberValue.map { Int64($0) }, request: request)
    }
}

/// What a task can do with a subtask of its own.
public enum SubtaskAction: String, Hashable, Sendable, CaseIterable { case pause, resume, remove }

/// How far a subtask got.
public struct SubtaskStatus: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var engine: String
    public var state: TaskState
    public var received: Int64
    public var expected: Int64?
    /// Where its files are, or will be, in the folder of the task it works for.
    public var files: [EngineFileInfo]
    public var error: String?
    /// The site asks for a new login: the user is asked to sign in, and it goes on by itself then.
    public var needsLogin: Bool?

    public init(_ task: DownloadTask) {
        needsLogin = task.needsLogin == nil ? nil : true
        id = task.id
        engine = task.engine.id
        state = task.state
        received = task.receivedBytes
        expected = task.expectedBytes
        files = task.entries.map { entry in
            EngineFileInfo(path: [task.directory ?? "", entry.path, entry.name].filter { !$0.isEmpty }.joined(separator: "/"), size: entry.expectedBytes, receivedBytes: entry.receivedBytes)
        }
        error = task.entries.lazy.compactMap(\.error).first
    }
}

/// `child`: a subtask reports to the task it works for.
public struct SubtaskEvent: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case progress, finished, failed
        /// Anything else its state changed to (paused, waiting for the app or for the user).
        case state
    }

    public var kind: Kind
    public var subtask: SubtaskStatus

    public init(kind: Kind, subtask: SubtaskStatus) {
        self.kind = kind
        self.subtask = subtask
    }
}

public enum SubtaskError: Error, Equatable, LocalizedError {
    case nested
    case notBuiltIn(String)
    case notYours
    case noFiles
    case badRequest
    case badFirewall
    case noHandles
    case oneHandle

    public var errorDescription: String? {
        switch self {
        case .nested: L("A subtask can't make subtasks of its own")
        case .notBuiltIn(let id): L("Subtasks can only use built-in engines, not \"\(id)\"")
        case .notYours: L("There is no such subtask")
        case .noFiles: L("The subtask doesn't say what to download")
        case .badRequest: L("A subtask's file needs a request (an address, or an object with url)")
        case .badFirewall: L("The subtask's firewall can't be read")
        case .noHandles: L("The task doesn't hold this handle (the ref was already used, or is no longer valid)")
        case .oneHandle: L("A file made by a page needs a subtask of its own")
        }
    }
}

extension DownloadTask {
    /// The task it works for; nil for one of the user's.
    public var parent: UUID? { subtask?.parent }

    /// The plug-in whose login its requests may take (`cookies: "jar"`): the one whose engine runs it, else the one that
    /// made it.
    public var loginPlugin: String? { engine.id.hasPrefix("builtin/") ? source.pluginID : engine.id }
}

extension EngineRef {
    /// Whether a task may give it a subtask.
    public static func takesSubtasks(_ id: String) -> Bool { id.hasPrefix("builtin/") && id != gopeed.id }
}

/// What was last said about the subtasks, so that a parent hears each change once and progress a few times a second.
struct SubtaskReports {
    var states: [UUID: TaskState] = [:]
    var times: [UUID: Date] = [:]
    var waiting: Set<UUID> = []
    static let interval: TimeInterval = 0.25
}

extension TaskCoordinator {
    // MARK: For the task it works for (EngineHost)

    /// Makes a subtask, which starts as soon as there is room (`filesPerTask`): it takes no slot, the task it works for has one.
    @discardableResult
    public func engine(_ parentID: UUID, create order: SubtaskOrder, handle: (any TaskHandle)?) throws -> UUID {
        try makeSubtask(of: parentID, order, handle: handle)
    }

    /// - Parameter entry: the file of the task it is for, where the task's files are fetched one by one.
    @discardableResult
    package func makeSubtask(of parentID: UUID, _ order: SubtaskOrder, handle: (any TaskHandle)?, for entry: UUID? = nil) throws -> UUID {
        guard let parent = store.task(parentID) else { throw EngineContractError.unknownTask }
        guard parent.subtask == nil else { throw SubtaskError.nested }
        guard !order.files.isEmpty else { throw SubtaskError.noFiles }
        // A plain download, unless it is asked for in a way only libcurl can do. A handle says itself where it goes.
        let wanted = order.engine ?? handle?.engine.id ?? (order.files.allSatisfy(\.request.connection.isEmpty) ? EngineRef.http.id : EngineRef.libcurl.id)
        guard wanted == TaskDescriptor.auto || EngineRef.takesSubtasks(wanted) else { throw SubtaskError.notBuiltIn(wanted) }
        let chosen = try subtaskEngine(wanted, for: order.files.map(\.request), handle: handle)
        let ref = handle == nil ? engine(chosen, outside: parent.outside) : chosen
        let form = selector.declaration(for: ref.id)?.form(with: handle?.kind)
        var entries = try order.files.map { file -> TaskEntry in
            // "sub/a.bin" is as good as a name with a path.
            let whole = file.path.isEmpty ? file.name : file.path + "/" + file.name
            let parts = whole.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            guard !whole.hasPrefix("/"), !parts.contains("..") else { throw EngineContractError.pathOutsideTaskFolder(whole) }
            var folder = FileNames.sanitizePath(whole).split(separator: "/").map(String.init)
            let name = file.name.isEmpty || folder.isEmpty ? "" : folder.removeLast()
            return TaskEntry(name: name, path: folder.joined(separator: "/"), request: form.map { file.request.limited(to: $0) } ?? file.request,
                             expectedBytes: file.size)
        }
        var descriptor = TaskDescriptor(engine: ref.id, input: entries[0].request.url.absoluteString,
                                        name: entries[0].name.isEmpty ? nil : entries[0].name,
                                        requests: entries.map { .request($0.request) }, options: order.options)
        descriptor.options.merge(selector.declaration(for: ref.id)?.subtaskOptions ?? [:]) { given, _ in given }
        descriptor.firewall = inheritedRules(parent) + (order.firewall.map { [$0] } ?? [])
        var task = DownloadTask(title: entries[0].name.isEmpty ? (entries[0].request.url.host ?? "download") : entries[0].name,
                                kind: entries.count > 1 ? .folder : ref.taskKind, engine: ref,
                                source: TaskSource(pluginID: parent.loginPlugin, originURL: parent.source.originURL), entries: entries, descriptor: descriptor)
        if entries.count == 1 {
            // Also for an engine that finds out what its files are called.
            task.directory = entries[0].path
            entries[0].path = ""
            task.entries = entries
        }
        task.subtask = Subtask(parent: parentID, firewall: order.firewall, entry: entry)
        task.outside = parent.outside
        store.add(task)
        begin(task.id, with: handle)
        return task.id
    }

    private func subtaskEngine(_ wanted: String, for requests: [TaskRequest], handle: (any TaskHandle)?) throws -> EngineRef {
        if wanted == TaskDescriptor.auto, handle == nil {
            guard let best = selector.candidates(for: requests).first(where: { EngineRef.takesSubtasks($0.ref.id) && isRegistered($0.ref) }) else {
                throw available.refusal(of: requests)
            }
            return best.ref
        }
        let named = wanted == TaskDescriptor.auto ? handle?.engine.id ?? wanted : wanted
        guard case .chosen(let ref) = try select(.named(named), for: requests, handle: handle?.kind) else { throw EngineSelectionError.noEngine }
        return ref
    }

    public func parent(ofSubtask id: UUID) -> UUID? { store.task(id)?.parent }

    public func engine(_ parentID: UUID, subtask id: UUID, _ action: SubtaskAction) throws {
        guard let child = store.task(id), child.parent == parentID else { throw SubtaskError.notYours }
        switch action {
        case .pause:
            store.update(id) { $0.subtask?.held = true }
            pauseSubtask(child)
        case .resume:
            store.update(id) { $0.subtask?.held = false }
            if child.state != .completed { begin(id) }
        case .remove:
            removeSubtask(child)
            pumpSubtasks(of: parentID)
        }
    }

    /// Whether a task's work goes on without its engine: a subtask is under way that needs no app in front.
    public func subtasksGoOn(_ parentID: UUID) -> Bool {
        store.subtasks(of: parentID).contains { [.queued, .downloading].contains($0.state) && !(engine(for: $0.engine) is ForegroundOnlyEngine) }
    }

    /// Whether a task waits for a subtask, wherever that one stands.
    public func waitsForSubtasks(_ parentID: UUID) -> Bool {
        store.subtasks(of: parentID).contains { ![.completed, .failed, .paused].contains($0.state) }
    }

    /// The subtasks as `start` lists them, finished ones with their files in place.
    func statuses(of parent: DownloadTask) -> [SubtaskStatus] {
        store.subtasks(of: parent.id).map { child in
            if child.state == .completed, child.subtask?.delivered == false { deliver(child, to: parent) }
            let status = SubtaskStatus(store.task(child.id) ?? child)
            subtaskReports.states[child.id] = status.state
            return status
        }
    }

    // MARK: Along with the task it works for

    /// The rules of the task's plugin as they are now, and the task's own.
    private func inheritedRules(_ parent: DownloadTask) -> [FirewallRules] {
        (pluginRules?(parent) ?? []) + (parent.descriptor?.firewall ?? [])
    }

    /// The user changed a plugin's firewall: the subtasks of its tasks are held to the new rules.
    public func pluginRulesChanged() {
        for child in store.subtasks {
            guard child.state != .completed, let parent = child.parent.flatMap({ store.task($0) }), var descriptor = child.descriptor else { continue }
            let rules = inheritedRules(parent) + (child.subtask?.firewall.map { [$0] } ?? [])
            guard rules != descriptor.firewall else { continue }
            descriptor.firewall = rules
            update(child.id, .descriptor(descriptor))
        }
    }

    func pauseSubtasks(of parentID: UUID) {
        for child in store.subtasks(of: parentID) where ![.completed, .failed, .paused].contains(child.state) { pauseSubtask(child) }
    }

    private func pauseSubtask(_ child: DownloadTask) {
        guard child.isWaitingInQueue || child.needsLogin != nil else {
            engine(for: child.engine)?.stop(child.id, reason: .pause, deadline: Date().addingTimeInterval(stopGracePeriod))
            return
        }
        // It has not begun, or stopped by itself.
        store.update(child.id) { task in
            (task.queuedAt, task.needsLogin) = (nil, nil)
            for i in task.entries.indices where ![.completed, .failed].contains(task.entries[i].state) {
                task.entries[i].state = .paused
                task.entries[i].error = nil
            }
        }
    }

    func resumeSubtasks(of parentID: UUID) {
        for child in store.subtasks(of: parentID) where child.state == .paused && child.subtask?.held == false { begin(child.id) }
    }

    func removeSubtasks(of parentID: UUID) {
        for child in store.subtasks(of: parentID) { removeSubtask(child) }
    }

    func removeSubtask(_ child: DownloadTask) {
        transfers?.cancelAll(taskID: child.id)
        subtaskReports.states[child.id] = nil
        subtaskReports.times[child.id] = nil
        if let engine = engine(for: child.engine) {
            engine.stop(child.id, reason: .cancel(deleteFiles: true), deadline: Date().addingTimeInterval(stopGracePeriod))
        }
        store.remove(child.id)
        for folder in [folder(for: child), layout?.root(for: child)].compactMap({ $0 }) { try? FileManager.default.removeItem(at: folder) }
    }

    /// Takes a finished subtask's files to the folder of the task it works for. A file that task named takes the
    /// place of one from before.
    private func deliver(_ child: DownloadTask, to parent: DownloadTask) {
        guard let layout else { return }
        let from = layout.root(for: child), to = folder(for: parent), fm = FileManager.default
        do {
            var places: [UUID: String] = [:]
            for entry in child.entries {
                // Neither end may lead somewhere else: an engine's library writes there too.
                guard let saved = entry.savedPath, let file = try EngineFolder.file(saved, in: from) else { continue }
                let target = try EngineFolder.url(saved, in: to)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try file.move(to: target)
                places[entry.id] = saved
            }
            store.update(child.id) { task in
                task.subtask?.delivered = true
                task.directory = nil
                for i in task.entries.indices {
                    guard let place = places[task.entries[i].id] else { continue }
                    task.entries[i].savedPath = nil
                    // By hand: Linux's Foundation traps on a name without a folder (NSString.deletingLastPathComponent).
                    let cut = place.lastIndex(of: "/")
                    task.entries[i].path = cut.map { String(place[..<$0]) } ?? ""
                    task.entries[i].name = cut.map { String(place[place.index(after: $0)...]) } ?? place
                }
            }
            try? fm.removeItem(at: from)
        } catch {
            store.update(child.id) { task in
                for i in task.entries.indices { task.entries[i].state = .failed; task.entries[i].error = error.told }
            }
        }
    }

    // MARK: Reports

    /// After a subtask changed. Told to the task it works for a moment later, and progress not too often.
    func subtaskChanged(_ id: UUID) {
        guard store.task(id)?.subtask != nil, subtaskReports.waiting.insert(id).inserted else { return }
        Task { @MainActor [weak self] in
            self?.subtaskReports.waiting.remove(id)
            self?.reportSubtask(id)
        }
    }

    private func reportSubtask(_ id: UUID) {
        guard let child = store.task(id), let parentID = child.parent, let parent = store.task(parentID) else { return }
        if child.state == .completed, child.subtask?.delivered == false {
            // That changes it again.
            return deliver(child, to: parent)
        }
        // It has not started since the app began (the system went on with the subtask): it hears of all with its `start`.
        guard !parent.isWaitingInQueue else { return }
        let status = SubtaskStatus(child), before = subtaskReports.states[id]
        let kind: SubtaskEvent.Kind
        if status.state == before || (before == nil || before == .queued) && status.state == .downloading {
            guard status.state == .downloading else { return }
            let since = Date().timeIntervalSince(subtaskReports.times[id] ?? .distantPast)
            guard since >= SubtaskReports.interval else {
                guard subtaskReports.waiting.insert(id).inserted else { return }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64((SubtaskReports.interval - since) * 1_000_000_000))
                    self?.subtaskReports.waiting.remove(id)
                    self?.reportSubtask(id)
                }
                return
            }
            subtaskReports.times[id] = Date()
            kind = .progress
        } else {
            switch status.state {
            case .completed: kind = .finished
            case .failed: kind = .failed
            case .queued where before == nil: return
            default: kind = .state
            }
        }
        subtaskReports.states[id] = status.state
        if parent.bySubtasks == true { heard(child, of: parent) } else {
            engine(for: parent.engine)?.subtaskEvent(parentID, SubtaskEvent(kind: kind, subtask: status))
        }
        guard kind != .progress else { return }
        if let account = child.needsLogin, let parent = store.task(parentID) { waitForLogin(parent, account, child) }
        pumpSubtasks(of: parentID)
    }

    /// A subtask's site refused the login: its task waits for the user too, once nothing else of it goes on.
    private func waitForLogin(_ parent: DownloadTask, _ account: String, _ child: DownloadTask) {
        store.update(parent.id) { $0.needsLogin = account }
        let goesOn = store.subtasks(of: parent.id).contains { !$0.isWaitingInQueue && [.queued, .downloading].contains($0.state) }
        guard !goesOn, parent.bySubtasks != true else { return }
        engine(parent.id, state: .needsLogin(account: account.isEmpty ? nil : account, message: child.entries.lazy.compactMap(\.error).first ?? ""))
    }

    // MARK: A task without a program

    /// Its engine turned out to have none (`indium.engine.onStart`).
    public func fetchWithoutProgram(_ id: UUID) {
        guard store.task(id) != nil else { return }
        store.update(id) { $0.bySubtasks = true }
        fetchBySubtasks(id)
    }

    /// Its engine only said which files there are (`onAdd`): the app gets each with a subtask, and adds up how they go.
    func fetchBySubtasks(_ id: UUID) {
        guard let task = store.task(id) else { return }
        var given = entryHandles.removeValue(forKey: id) ?? [:]
        // In place, those that ended while nobody looked.
        _ = statuses(of: task)
        for entry in task.entries where entry.state.isToDo {
            if let child = store.subtasks(of: id).first(where: { $0.subtask?.entry == entry.id }) {
                switch child.state {
                case .completed: heard(child, of: task)
                case .queued, .downloading: break
                default: begin(child.id)
                }
                continue
            }
            store.updateEntry(task: id, entry: entry.id) { ($0.state, $0.error) = (.queued, nil) }
            do {
                let order = SubtaskOrder(files: [ResolvedFile(name: entry.name, path: entry.path, size: entry.expectedBytes, request: entry.request)],
                                         engine: given[entry.id] == nil ? TaskDescriptor.auto : nil, options: task.effectiveDescriptor.options)
                _ = try makeSubtask(of: id, order, handle: given.removeValue(forKey: entry.id), for: entry.id)
            } catch {
                store.updateEntry(task: id, entry: entry.id) { ($0.state, $0.error) = (.failed, error.localizedDescription) }
            }
        }
        given.values.forEach { $0.discard() }
        pumpSubtasks(of: id)
        finishBySubtasks(id)
    }

    private func heard(_ child: DownloadTask, of parent: DownloadTask) {
        guard let entry = child.subtask?.entry, parent.entries.contains(where: { $0.id == entry }) else { return }
        guard child.state == .completed else {
            // A pause is the user's, and theirs is written already.
            guard child.state != .paused else { return }
            return store.updateEntry(task: parent.id, entry: entry) {
                $0.receivedBytes = child.receivedBytes
                if let size = child.expectedBytes { ($0.expectedBytes, $0.isEstimate) = (size, child.entries.contains { $0.isEstimate == true } ? true : nil) }
                $0.state = child.state
                $0.error = child.entries.lazy.compactMap(\.error).first
            }
        }
        putInPlace(child)
        finishBySubtasks(parent.id)
    }

    /// What a finished subtask made takes the place of the file it was for.
    package func putInPlace(_ child: DownloadTask) {
        guard let entry = child.subtask?.entry, let parent = child.parent.flatMap({ store.task($0) }) else { return }
        let folder = parent.worksApart ? nil : [parent.directory.map(FileNames.sanitizePath) ?? "", parent.folderName ?? ""].filter { !$0.isEmpty }.joined(separator: "/")
        store.update(parent.id) { task in
            guard let index = task.entries.firstIndex(where: { $0.id == entry }) else { return }
            // A torrent has a list of its own in the place of its link.
            var made = child.entries
            if task.kind == .file, made.count > 1 { made = [made.first { $0.name == task.entries[index].name } ?? made[0]] }
            for i in made.indices {
                made[i].id = i == 0 ? entry : UUID()
                made[i].request = task.entries[index].request
                made[i].savedPath = folder.map { $0 + "/" + made[i].innerPath }
                made[i].state = .completed
                made[i].error = nil
            }
            task.entries.replaceSubrange(index...index, with: made)
        }
    }

    private func finishBySubtasks(_ id: UUID) {
        guard let task = store.task(id), task.entries.allSatisfy({ $0.state == .completed }), !store.subtasks(of: id).isEmpty else { return }
        engine(id, state: .completed)
    }
}
