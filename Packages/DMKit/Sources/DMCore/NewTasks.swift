import Foundation

// Making a task asks its engine only (user decision 2026-12-24): an address the user wrote, or a file they picked, is
// offered to the engines it may be for, and they say whether it is, and which files there are (`onAdd`). There is no
// task yet. Whoever asks for a task goes the same way: the "+" buttons, a page, a plug-in's interface.

/// One line of the new-task window: an address, or a file.
public struct EngineOffer: Sendable {
    public var request: TaskRequest
    public var file: PickedFile?
    /// What the user filled in for the engine's own fields (`newTask`).
    public var options: [String: JSONValue]
    /// What it is called, and its size, where a page said so.
    public var name: String?
    public var size: Int64?

    public init(_ request: TaskRequest, options: [String: JSONValue] = [:], name: String? = nil, size: Int64? = nil) {
        self.request = request
        self.options = options
        self.name = name
        self.size = size
    }

    @MainActor public init(_ file: PickedFile, options: [String: JSONValue] = [:]) {
        self.init(file.request, options: options, name: file.name, size: file.size)
        self.file = file
    }
}

/// What an engine says to an offer. (That it is not for the engine is no answer at all.)
public struct EngineAnswer: Sendable {
    /// What the files are called together: the task's folder.
    public var name: String?
    /// What the user may choose from; nil: the engine takes the offer as it is.
    public var files: [ResolvedFile]?
    /// What the files' requests cannot write down, by their places in the list.
    public var handles: [Int: any TaskHandle] = [:]
    /// The engine has no program for the task itself (`onStart`): the app fetches the files with subtasks.
    public var bySubtasks = false
    /// Whoever asked says that one file is all there will be (`tasks.create`, `folder: false`).
    public var oneFile = false
    /// The plug-in whose answer it is, when the engine is not a plug-in's own (a Gopeed extension).
    public var plugin: String?

    public init(name: String? = nil, files: [ResolvedFile]? = nil) {
        self.name = name
        self.files = files
    }
}

extension EngineAnswer {
    /// What a program answers to `engine.add`: "no", "asIs", `{ files: { name?, files } }`, `{ needsLogin: { account?, message? } }`
    /// or `{ needsSettings: message }`.
    public init?(json: JSONValue, to offer: EngineOffer, plugin: InstalledPlugin) throws {
        if json.stringValue == "no" { return nil }
        self.init()
        if json.stringValue == "asIs" { return }
        func needs(_ kind: PluginNeedsUser.Kind, _ message: JSONValue?) -> PluginNeedsUser {
            PluginNeedsUser(pluginID: plugin.id, pluginName: plugin.manifest.name, kind: kind, message: message?.stringValue)
        }
        if let login = json["needsLogin"] { throw needs(.login(login["account"]?.stringValue), login["message"]) }
        if let message = json["needsSettings"] { throw needs(.settings, message) }
        guard let listing = json["files"], let files = listing["files"]?.arrayValue else {
            throw UserFacingError(L("\"\(plugin.manifest.name)\" gave an answer the app can't read"))
        }
        name = listing["name"]?.stringValue
        self.files = try files.map { file in
            let file = try ResolvedFile(json: file, base: offer.request)
            guard file.request.ref == nil else { throw SubtaskError.noHandles }
            return file
        }
    }
}

/// An engine that could not say what an address is, and who of its own it was.
public struct EngineAddError: Error {
    public var name: String
    public var error: Error

    public init(_ name: String, _ error: Error) {
        self.name = name
        self.error = error
    }
}

/// A line that was worked out: the engine that takes it, and what there is.
public struct EnginePlan: Sendable {
    public var engine: EngineRef
    public var offer: EngineOffer
    public var answer: EngineAnswer
    /// What the request itself cannot write down (a page's response that is arriving).
    public var handle: (any TaskHandle)?

    public init(_ engine: EngineRef, _ offer: EngineOffer, _ answer: EngineAnswer = EngineAnswer(), handle: (any TaskHandle)? = nil) {
        self.engine = engine
        self.offer = offer
        self.answer = answer
        self.handle = handle
    }

    /// The files of the task: what the engine listed, or the offer itself.
    public var files: [ResolvedFile] {
        guard var files = answer.files else {
            return [ResolvedFile(name: offer.name.map { FileNames.sanitize($0) } ?? FileNames.name(from: offer.request.url) ?? "",
                                 size: offer.size ?? LinkText.file(of: offer.request.url)?.size, request: offer.request)]
        }
        // Whoever asked for one file named it.
        if !isFolder, files.count == 1, offer.file == nil, let name = offer.name, !name.isEmpty { files[0].name = FileNames.sanitize(name) }
        return files
    }

    /// Whether it becomes a folder.
    public var isFolder: Bool {
        guard let files = answer.files else { return false }
        return files.count > 1 || !(answer.name ?? "").isEmpty || files.first?.path.isEmpty == false
    }

    /// What its task is called unless somebody says otherwise: a folder's name, or the file's.
    public func name(_ source: TaskSource = TaskSource()) -> String {
        if !isFolder, let name = files.first?.name, !name.isEmpty { return FileNames.sanitize(name, fallback: "download") }
        if isFolder, let name = answer.name, !name.isEmpty { return FileNames.sanitize(name, fallback: "download") }
        let address = offer.request.rawURL ?? source.originURL ?? offer.request.url
        if let file = offer.file { return isFolder ? (file.name as NSString).deletingPathExtension : file.name }
        return isFolder ? FileNames.name(from: address) ?? address.host ?? engine.displayName : offer.request.url.host ?? engine.displayName
    }

    /// Nobody makes a task of it: what was made ready for it goes.
    @MainActor public func release() {
        answer.handles.values.forEach { $0.release() }
        handle?.release()
        offer.file?.release()
    }
}

extension EnginePlan {
    /// The folder several addresses are put into when nobody names it: after the website they are all of, else the day.
    public static func folderName(of urls: [URL], on day: Date = Date()) -> String {
        let hosts = urls.map { url -> [Substring] in
            let host = url.host?.lowercased() ?? ""
            return host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." } ? [Substring(host)] : (host.hasPrefix("www.") ? host.dropFirst(4) : host[...]).split(separator: ".")
        }
        var common = hosts.first ?? []
        for host in hosts.dropFirst() {
            let same = zip(common.reversed(), host.reversed()).prefix { $0 == $1 }.count
            common = Array(common.suffix(same))
        }
        // "co.uk" is nobody's website.
        let isPublic = common.count == 2 && Set(hosts).count > 1 && common[0].count <= 3 && common[1].count == 2
        let isWhole = Set(hosts).count == 1 && common != [""] && !common.isEmpty
        if isWhole || common.count > 1 && !isPublic { return FileNames.sanitize(common.joined(separator: "."), fallback: "download") }
        return day.formatted(.iso8601.year().month().day())
    }
}

/// A question that is still open when the user makes the task: its files are listed later.
public struct OpenOffer: Codable, Hashable, Sendable {
    /// The engine the user picked; nil: whichever takes it.
    public var engine: String?
    /// A page or a plug-in made the request: other plug-ins are not asked.
    public var builtInOnly = false
    /// The user wants to choose from the list.
    public var choose = true

    public init(engine: String? = nil, builtInOnly: Bool = false, choose: Bool = true) {
        self.engine = engine
        self.builtInOnly = builtInOnly
        self.choose = choose
    }
}

/// A task that is about to be made.
public struct NewTask: Sendable {
    public var task: DownloadTask
    /// What the task's request, and its files' requests, cannot write down.
    public var handle: (any TaskHandle)?
    public var handles: [UUID: any TaskHandle] = [:]
    /// The file it is made of.
    public var file: PickedFile?
    /// The answer to its open offer, which is on its way.
    public var answer: Task<EnginePlan, Error>?

    public init(_ task: DownloadTask, handle: (any TaskHandle)? = nil) {
        self.task = task
        self.handle = handle
    }

    /// One task of these lines. Several are for an engine that takes several addresses.
    /// - Parameters:
    ///   - keep: the places of the files the user ticked, by line; nil: all.
    ///   - folder: what several lines are called together.
    @MainActor
    public init(_ lines: [(plan: EnginePlan, keep: Set<Int>?)], folder: String? = nil, source: TaskSource, placement: TaskPlacement = TaskPlacement()) throws {
        guard let first = lines.first?.plan else { throw UserFacingError(L("No files selected")) }
        var entries: [TaskEntry] = [], names = FreeNames(), options: [String: JSONValue] = [:]
        let isFolder = lines.count > 1 || first.isFolder
        var handles: [UUID: any TaskHandle] = [:]
        for (plan, keep) in lines {
            for handle in [plan.handle, plan.offer.file] + plan.answer.handles.filter({ keep?.contains($0.key) ?? true }).values.map({ $0 }) { if let gone = handle?.gone { throw UserFacingError(gone) } }
            let files = plan.files.enumerated().filter { keep?.contains($0.offset) ?? true }
            guard !files.isEmpty else { throw UserFacingError(L("No files selected")) }
            // Among others, what has a name of its own has a folder of its own.
            let inside = lines.count > 1 && plan.isFolder ? FileNames.sanitize(plan.answer.name ?? "", fallback: "") : ""
            for (index, file) in files {
                var entry = TaskEntry(name: file.name.isEmpty ? "" : FileNames.sanitize(file.name, fallback: "download"),
                                      path: FileNames.sanitizePath(inside + "/" + file.path), request: file.request, expectedBytes: file.size)
                if isFolder {
                    if entry.name.isEmpty { entry.name = FileNames.name(from: file.request.url) ?? "download" }
                    entry.name = names.take(entry.name, in: entry.path)
                }
                handles[entry.id] = plan.answer.handles[index]
                entries.append(entry)
            }
            options.merge(plan.offer.options) { $1 }
        }
        let ref = first.engine
        let address = first.offer.request.rawURL ?? source.originURL ?? first.offer.request.url
        let own = first.name(source), given = lines.count > 1 ? FileNames.sanitize(folder ?? "", fallback: "") : ""
        let name = given.isEmpty ? own : given
        // (A file without a name has the server's.)
        let isNamed = isFolder || !entries[0].name.isEmpty
        var task = DownloadTask(title: name, kind: isFolder ? .folder : first.answer.oneFile ? .file : ref.taskKind, engine: ref, source: source,
                                folderName: isFolder ? name : nil, entries: entries,
                                descriptor: TaskDescriptor(engine: ref.id, input: first.offer.file?.name ?? LinkText.text(of: address), name: isNamed ? name : nil,
                                                           requests: entries.map { .request($0.request) }, options: options))
        task.bySubtasks = lines.contains { $0.plan.answer.bySubtasks } ? true : nil
        task.place(placement)
        // The engine may name the folder once it knows (`setFileName`).
        if isFolder, given.isEmpty, (first.answer.name ?? "").isEmpty, placement.cleanName == nil, ref.taskKind == .unknown, task.bySubtasks != true { task.folderName = nil }
        if let plugin = first.answer.plugin { task.source.pluginID = plugin }
        self.task = task
        self.handles = handles
        handle = lines.count == 1 ? first.handle : nil
        file = first.offer.file
    }

    /// The user does not wait for the list.
    /// - Parameters:
    ///   - engine: the one that is being asked; it may turn out to be another's.
    ///   - answer: the question that was asked already.
    @MainActor
    public init(unlisted offer: EngineOffer, engine: EngineRef, _ open: OpenOffer, source: TaskSource, placement: TaskPlacement = TaskPlacement(), answer: Task<EnginePlan, Error>? = nil) throws {
        try self.init([(EnginePlan(engine, offer), nil)], source: source, placement: placement)
        task.openOffer = open
        self.answer = answer
    }
}

/// Names for files that go into the same folders.
public struct FreeNames {
    private var taken: Set<String>

    public init(_ entries: [TaskEntry] = []) { taken = Set(entries.map { $0.innerPath.lowercased() }) }

    /// The name, or one with a number when it is taken: "a (2).txt".
    public mutating func take(_ name: String, in path: String) -> String {
        func key(_ name: String) -> String { ((path.isEmpty ? "" : path + "/") + name).lowercased() }
        var free = name, number = 2
        let ending = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        while !taken.insert(key(free)).inserted {
            free = ending.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ending)"
            number += 1
        }
        return free
    }
}

extension TaskCoordinator {
    // MARK: Asking the engines

    /// The engines an address, or a file of this name, may be for, best first.
    /// - Parameter builtInOnly: a page or a plug-in asks: nobody's plug-in hears of it, unless it is named.
    public func engines(for request: TaskRequest, file: String? = nil, builtInOnly: Bool = false) -> [EngineDeclaration] {
        (file.map(present.candidates(forFile:)) ?? present.candidates(for: [request])).filter {
            isRegistered($0.ref) && (!builtInOnly || $0.ref.id.hasPrefix("builtin/") && $0.ref.id != EngineRef.gopeed.id)
        }
    }

    /// Why nobody takes it: `engines(for:)` has nobody, or the one it is for could not start.
    public func refusal(of request: TaskRequest, file: String? = nil, builtInOnly: Bool = false) -> Error? {
        let best = engines(for: request, file: file, builtInOnly: builtInOnly).first
        for engine in selector.declarations {
            guard let why = failures[engine.ref.id], !isRegistered(engine.ref) else { continue }
            if let file {
                if best == nil, engine.extensions.contains((file as NSString).pathExtension.lowercased()) { return why }
            } else if engine.match(request) > best?.match(request) ?? 0 { return why }
        }
        guard best == nil else { return nil }
        return file.map(available.refusal(ofFile:)) ?? available.refusal(of: [request])
    }

    /// Asks the engines in turn; the first that takes the offer has it. With one named, only that one. Takes as long as the
    /// engine needs; cancelling the calling task ends it.
    ///
    /// What an engine has to say to the user ends the round. Another failure does not, but then only engines it is for as much
    /// are asked: an address some plug-in knows better than all the others is not saved as a web page when that one fails.
    /// - Parameter asking: hears who is asked.
    public func workOut(_ offer: EngineOffer, with open: OpenOffer = OpenOffer(), asking: (@MainActor (EngineRef) -> Void)? = nil) async throws -> EnginePlan {
        let candidates: [EngineDeclaration]
        if let id = open.engine {
            guard let named = selector.declaration(for: id), isRegistered(named.ref) else { throw EngineSelectionError.unknownEngine(id) }
            if let file = offer.file {
                guard selector.candidates(forFile: file.name).contains(where: { $0.ref == named.ref }) else { throw EngineSelectionError.engineRejects(named.ref.displayName) }
            } else {
                _ = try select(.named(id), for: [offer.request])
            }
            candidates = [named]
        } else {
            if let refusal = refusal(of: offer.request, file: offer.file?.name, builtInOnly: open.builtInOnly) { throw refusal }
            candidates = engines(for: offer.request, file: offer.file?.name, builtInOnly: open.builtInOnly)
        }
        var failure: (engine: EngineDeclaration, error: Error)?
        let alone = isForOneAlone(offer.request)
        for candidate in candidates {
            if let failed = failure?.engine, candidate.match(offer.request, alone: alone) < failed.match(offer.request, alone: alone) { break }
            guard let engine = engine(for: candidate.ref) else { continue }
            asking?(candidate.ref)
            var own = offer
            if own.file == nil, let form = candidate.form(with: nil) { own.request = offer.request.limited(to: form) }
            do {
                let answer = try await engine.add(own)
                try Task.checkCancellation()
                guard var answer, answer.files?.isEmpty != true else {
                    guard open.engine == nil else { throw UserFacingError(L("\"\(candidate.ref.displayName)\" found no files at this link")) }
                    continue
                }
                // A proxy (and the like) the user wrote for the link is also for the files it led to.
                for i in (answer.files ?? []).indices where answer.handles[i] == nil && answer.files![i].request.connection.isEmpty && !answer.files![i].request.isBlob {
                    answer.files![i].request.connection = own.request.connection
                }
                return EnginePlan(candidate.ref, own, answer)
            } catch let error where error is UserFacingError || error is PluginNeedsUser || error is CancellationError {
                throw error
            } catch {
                if failure == nil { failure = (candidate, error) }
            }
        }
        if let failure {
            let inner = failure.error as? EngineAddError
            var detail = (inner?.error ?? failure.error).localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.count > 200 { detail = String(detail.prefix(200)) + "\u{2026}" }
            let name = inner?.name ?? failure.engine.ref.displayName
            throw UserFacingError(detail.isEmpty ? L("\"\(name)\" couldn't resolve this address") : L("\"\(name)\" couldn't resolve this address: \(detail)"))
        }
        throw EngineSelectionError.noEngine
    }

    // MARK: Files that are listed later

    /// Works out what the task is made of; then it goes on, or asks the user first.
    func list(_ id: UUID, _ open: OpenOffer) {
        guard let task = store.task(id), let entry = task.entries.first, listing[id]?.isOver != false else { return }
        engine(id, state: .running)
        store.setLiveProgress(id, EngineProgress(receivedBytes: 0, phase: L("Getting the list of files...")))
        let known = answers.removeValue(forKey: id)
        // (A name that is only the address's says nothing.)
        let isNamed = !entry.name.isEmpty && entry.name != FileNames.name(from: entry.request.url)
        var offer = EngineOffer(entry.request, options: task.effectiveDescriptor.options, name: isNamed ? entry.name : nil, size: entry.expectedBytes)
        offer.file = file(of: task)
        let run = Listing()
        listing[id] = run
        run.work = Task { [weak self] in
            defer { run.isOver = true }
            do {
                let plan: EnginePlan
                if let known {
                    plan = try await withTaskCancellationHandler { try await known.value } onCancel: { known.cancel() }
                } else {
                    guard let self else { return }
                    plan = try await self.workOut(offer, with: open) { [weak self] ref in self?.store.update(id) { $0.engine = ref } }
                }
                guard let self, !Task.isCancelled, self.listing[id] === run else { return plan.release() }
                self.store.setLiveProgress(id, nil)
                var keep: Set<Int>?
                if open.choose, let files = plan.answer.files, files.count > 1, let chooseFiles = self.chooseFiles {
                    guard let chosen = try await chooseFiles(id, plan.answer.plugin ?? plan.engine.id, files.map(OfferedFile.init)), !Task.isCancelled, self.listing[id] === run else {
                        // They closed the list: the task waits for them.
                        if !Task.isCancelled, self.listing[id] === run { self.pause(id) }
                        return
                    }
                    keep = Set(chosen)
                }
                self.listing[id] = nil
                try self.take(plan, keep: keep, open, for: id)
            } catch {
                guard let self, self.listing[id] === run else { return }
                self.listing[id] = nil
                self.store.setLiveProgress(id, nil)
                guard !(error is CancellationError), !Task.isCancelled else { return }
                if let needs = error as? PluginNeedsUser, case .login(let account) = needs.kind {
                    self.engine(id, state: .needsLogin(account: account, message: needs.localizedDescription))
                } else {
                    self.engine(id, state: .failed(error.localizedDescription))
                }
            }
        }
    }

    /// The task is of these files now, and starts.
    private func take(_ plan: EnginePlan, keep: Set<Int>?, _ open: OpenOffer, for id: UUID) throws {
        guard let old = store.task(id) else { return plan.release() }
        let made = try NewTask([(plan, keep)], source: old.source)
        let folder = made.task.folderName.map { old.kind == .folder ? $0 : freeFolderName(old.chosenName ?? $0, in: old.directory, of: old.outside) }
        store.update(id) { task in
            let rules = task.descriptor?.firewall
            task.source = made.task.source
            (task.engine, task.kind, task.entries, task.bySubtasks) = (made.task.engine, made.task.kind, made.task.entries, made.task.bySubtasks)
            task.descriptor = made.task.descriptor
            task.descriptor?.firewall = rules
            task.engine = engine(task.engine, outside: task.outside)
            task.folderName = folder
            if !task.hasOwnTitle { task.title = folder ?? made.task.title }
            if task.kind != .folder, let name = task.chosenName { task.entries[0].name = name }
            // It takes the offer as it is, and may ask for itself.
            task.openOffer = nil
            task.choose = plan.answer.files == nil && open.choose ? true : nil
        }
        entryHandles[id] = made.handles.isEmpty ? nil : made.handles
        startOrQueue(id)
    }

    /// It is paused, or the app goes: the question is taken back.
    func stopListing(_ id: UUID) {
        guard let run = listing.removeValue(forKey: id) else { return }
        run.work?.cancel()
        store.setLiveProgress(id, nil)
    }

    /// The file a task is made of.
    public func file(of task: DownloadTask) -> PickedFile? {
        guard task.entries.contains(where: { $0.request.pickedFile != nil }) || task.madeOfFile == true, let layout else { return nil }
        return PickedFile(of: layout.pickedFolder(of: task.id), engine: task.engine)
    }
}

final class Listing {
    var work: Task<Void, Never>?
    var isOver = false
}
