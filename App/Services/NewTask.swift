import Foundation
import DMCore
import DMRuntime

/// The new-task window's choice of engine (plan sections 1.2 and 8).
enum NewTaskEngine: Hashable {
    /// Each line on its own: plugins whose `accepts` take it, then the best built-in engine.
    case auto
    /// This plugin: its operation logic resolves the line, or its engine takes it as it is.
    case plugin(String)
    /// This built-in engine takes the line as it is.
    case builtin(String)
}

/// One line of the window: the link, or what a browser saw for it (the page's cookies, User-Agent
/// and Referer, the name the server suggested).
struct NewTaskLine {
    var request: TaskRequest
    var name: String?
    var size: Int64?

    init(_ request: TaskRequest, name: String? = nil, size: Int64? = nil) {
        self.request = request
        self.name = name
        self.size = size
    }
}

/// One input line, worked out: what the window's preview shows and what 「下載」 adds.
enum LinePlan {
    /// A plugin's files; the user may leave some out.
    case resolved(PluginResolution)
    /// A magnet link or a link to a .torrent file: one torrent, one task.
    case torrent(TaskRequest)
    /// The link itself on this engine.
    case direct(NewTaskLine, EngineRef)
}

extension AppModel {
    /// The lines of the window's text: each non-empty line is one download; nil for a line that is
    /// not a link the app can take (http, https, magnet, or a scheme an enabled plugin accepts).
    static func parseLines(_ text: String, schemes: Set<String> = []) -> [(line: String, url: URL?)] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            return (line, downloadableURL(line, schemes: schemes))
        }
    }

    static func downloadableURL(_ text: String, schemes: Set<String> = []) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "magnet" { return text.lowercased().hasPrefix("magnet:?") ? url : nil }
        if schemes.contains(scheme) { return url }
        guard scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }

    /// Link schemes enabled plugins take besides http, https and magnet (`accepts.schemes`).
    var pluginSchemes: Set<String> {
        Set(plugins.enabledPlugins.flatMap { $0.manifest.accepts?.schemes ?? [] }.map { $0.lowercased() })
            .subtracting(["http", "https", "magnet", "blob", "data", "file", "javascript", "about"])
    }

    /// What the engine menu lists for these lines: only what takes every one of them.
    func engineChoices(for urls: [URL]) -> (plugins: [InstalledPlugin], builtins: [EngineRef]) {
        guard let first = urls.first else { return ([], []) }
        var plugins = pluginService.operations.accepting(first)
        var builtins = coordinator.selector.candidates(for: [TaskRequest(url: first)]).map(\.ref)
        for url in urls.dropFirst() {
            let more = Set(pluginService.operations.accepting(url).map(\.id))
            plugins.removeAll { !more.contains($0.id) }
            let engines = Set(coordinator.selector.candidates(for: [TaskRequest(url: url)]).map(\.ref.id))
            builtins.removeAll { !engines.contains($0.id) }
        }
        // A magnet link has a BitTorrent candidate only while libtorrent runs.
        return (plugins, builtins)
    }

    /// The fields the chosen engine declares (`newTask`, plan section 6).
    func newTaskFields(_ engine: NewTaskEngine) -> [PluginField] {
        guard case .plugin(let id) = engine, let plugin = plugins.plugin(id) else { return [] }
        return plugin.manifest.fields(.newTask)
    }

    /// The built-in HTTP engine's own fields, folded under 「顯示詳細資料」: they change the request
    /// itself, so they never reach a plugin's options. Offered for links that may end up on it.
    func requestFields(_ engine: NewTaskEngine, urls: [URL]) -> [PluginField] {
        let web = !urls.isEmpty && urls.allSatisfy { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
        switch engine {
        case .builtin(let id) where id == EngineRef.http.id: return web ? Self.httpFields : []
        case .auto: return web ? Self.httpFields : []
        default: return []
        }
    }

    static let httpFields = [
        PluginField(name: "cookie", title: "Cookie", description: "跟著請求送出的 Cookie，例如 a=1; b=2。",
                    type: "string", advanced: true),
        PluginField(name: "headers", title: "自訂標頭", description: "一行一個，例如 Referer: https://example.com/。",
                    type: "string", advanced: true),
    ]

    /// A line with the HTTP engine's fields applied: the cookie and the headers go on its request.
    static func applying(_ values: [String: JSONValue], to line: NewTaskLine) -> NewTaskLine {
        var line = line
        guard ["http", "https"].contains(line.request.url.scheme?.lowercased() ?? "") else { return line }
        if case .string(let text)? = values["headers"] {
            for raw in text.split(whereSeparator: \.isNewline) {
                guard let colon = raw.firstIndex(of: ":") else { continue }
                let name = raw[..<colon].trimmingCharacters(in: .whitespaces)
                let value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !name.contains(" ") else { continue }
                line.request.headers[name] = value
            }
        }
        if case .string(let cookie)? = values["cookie"] {
            let cookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cookie.isEmpty {
                let page = line.request.headers.first { $0.key.lowercased() == "cookie" }
                if let page { line.request.headers[page.key] = nil }
                line.request.headers["Cookie"] = [page?.value, cookie].compactMap { $0 }.joined(separator: "; ")
            }
        }
        return line
    }

    /// Works a line out without adding anything.
    func plan(_ url: URL, engine: NewTaskEngine, options: [String: JSONValue] = [:]) async throws -> LinePlan {
        try await plan(NewTaskLine(TaskRequest(url: url)), engine: engine, options: options)
    }

    func plan(_ line: NewTaskLine, engine: NewTaskEngine, options: [String: JSONValue] = [:]) async throws -> LinePlan {
        let request = line.request
        if openedTorrents[request.url] != nil { return .torrent(request) }
        switch engine {
        case .plugin(let id):
            guard let plugin = plugins.plugin(id) else { throw UserFacingError("找不到插件 \(id)") }
            guard let resolution = try await pluginService.resolve(request, options: options, using: plugin),
                  !resolution.resource.files.isEmpty else {
                throw UserFacingError("「\(plugin.manifest.name)」沒有從這個連結找到檔案")
            }
            return .resolved(resolution)
        case .builtin(let id):
            if id == EngineRef.libtorrent.id { return .torrent(request) }
            guard case .chosen(let ref) = try coordinator.select(.named(id), for: [request]) else {
                throw EngineSelectionError.noEngine
            }
            return .direct(line, ref)
        case .auto:
            if let resolution = try await pluginService.resolve(request, options: options),
               !resolution.resource.files.isEmpty {
                return .resolved(resolution)
            }
            if Self.looksLikeTorrent(request), !BuildFlavor.hasBitTorrent { throw BuildFlavor.bitTorrentUnavailable }
            if wantsTorrent(request) { return .torrent(request) }
            return .direct(line, try autoEngine(for: [request]))
        }
    }

    // MARK: Tasks of a plugin (`indium.tasks.create` is in TaskHandles.swift)

    /// `indium.tasks.mine()`: the tasks this plugin created or resolved, or that run on its engine, as
    /// the list shows them.
    func tasksSummary(of plugin: InstalledPlugin) -> [PluginTaskSummary] {
        store.listItems.filter { item in
            let tasks: [DownloadTask]
            switch item {
            case .task(let task): tasks = [task]
            case .group(_, let files): tasks = files
            }
            return tasks.contains { $0.source.pluginID == plugin.id || $0.engine.id == plugin.id }
        }.map(PluginTaskSummary.init)
    }

    /// A plugin's own download (its browser, `tasks.create` with no engine named): only the built-in engines
    /// take it, never another plugin (plan section 8). Magnet links and .torrent files become torrents.
    func planBuiltin(_ line: NewTaskLine) throws -> LinePlan {
        if Self.looksLikeTorrent(line.request), !BuildFlavor.hasBitTorrent { throw BuildFlavor.bitTorrentUnavailable }
        if wantsTorrent(line.request) { return .torrent(line.request) }
        return .direct(line, try autoEngine(for: [line.request]))
    }

    /// Adds what a line was worked out to. `keep` leaves out the resolved files not in it (by
    /// index); the field values go to every resolved file the plugin gave no options of its own.
    func add(_ plan: LinePlan, keep: Set<Int>? = nil, options: [String: JSONValue] = [:], origin: URL) async throws {
        try await add(plan, keep: keep, options: options, source: TaskSource(originURL: origin))
    }

    /// `source` says where the line came from: the page a browser was on, and which plugin's browser.
    /// Returns false when nothing new was added (the torrent is already in the list); the banner says so.
    /// `placement` is what the user set in the window's two fixed fields (the name and title only
    /// for a window with one line).
    @discardableResult
    func add(_ plan: LinePlan, keep: Set<Int>? = nil, options: [String: JSONValue] = [:], source: TaskSource,
             placement: TaskPlacement = TaskPlacement()) async throws -> Bool {
        switch plan {
        case .resolved(let resolution):
            try await addResolved(resolution, keep: keep, options: options, originURL: source.originURL, placement: placement)
            return true
        case .torrent(let request):
            guard BuildFlavor.hasBitTorrent else { throw BuildFlavor.bitTorrentUnavailable }
            let id: UUID?
            if request.url.scheme?.lowercased() == "magnet" {
                id = try addMagnet(request.url.absoluteString, source: source, placement: placement)
            } else {
                id = try addTorrentFile(try await torrentData(request), source: source, placement: placement)
            }
            return id != nil
        case .direct(let line, let ref):
            let url = line.request.url
            let name = line.name.map { FileNames.sanitize($0) } ?? FileNames.name(from: url) ?? ""
            let entry = TaskEntry(name: name, request: line.request, expectedBytes: line.size)
            var task = DownloadTask(title: name.isEmpty ? (url.host ?? "download") : name, kind: .file, engine: ref,
                                    source: source, entries: [entry])
            task.directory = placement.cleanDirectory
            task.place(name: placement.cleanName, title: placement.cleanTitle)
            addTask(task)
            return true
        }
    }

    /// The preview of a torrent line: the torrent is added at once but downloads nothing until
    /// the user picks its files (in the window, or later in the task detail). Returns its task.
    func previewTorrent(_ request: TaskRequest, source: TaskSource) async throws -> UUID? {
        guard BuildFlavor.hasBitTorrent else { throw BuildFlavor.bitTorrentUnavailable }
        if request.url.scheme?.lowercased() == "magnet" {
            return try addMagnet(request.url.absoluteString, source: source, selectFiles: true)
        }
        return try addTorrentFile(try await torrentData(request), source: source, selectFiles: true)
    }

    /// A .torrent opened with the app is read already; a link's is fetched.
    private func torrentData(_ request: TaskRequest) async throws -> Data {
        if request.url.isFileURL {
            guard let data = openedTorrents[request.url] else { throw UserFacingError("這個種子檔要重新打開一次") }
            return data
        }
        return try await fetchTorrentFile(request)
    }

    /// What a plugin resolved: each file goes to the engine the plugin named for it (its own, for
    /// what only it can make), else to the best match for its URL, like Gopeed: magnet links and
    /// .torrent files become torrents (one task each), the rest download tasks.
    func addResolved(_ resolution: PluginResolution, keep: Set<Int>? = nil, options: [String: JSONValue] = [:],
                     originURL: URL?, placement: TaskPlacement = TaskPlacement()) async throws {
        let plugin = resolution.plugin
        let src = TaskSource(pluginID: plugin.id, originURL: originURL)
        let resource = resolution.resource
        let indexed = Array(resource.files.enumerated()).filter { keep?.contains($0.offset) ?? true }
        guard !indexed.isEmpty else { throw UserFacingError("沒有選任何檔案") }
        let torrents = indexed.filter { resolution.engine(for: $0.offset) == nil && wantsTorrent($0.element.request) }
        let files = indexed.filter { item in !torrents.contains { $0.offset == item.offset } }
        if !BuildFlavor.hasBitTorrent, !torrents.isEmpty {
            // The Store build has no BitTorrent: keep the other files, say what was left out.
            if files.isEmpty { throw BuildFlavor.bitTorrentUnavailable }
            showBanner("略過 \(torrents.count) 個種子：\(BuildFlavor.bitTorrentUnavailable.localizedDescription)")
        }
        // The window's name is the whole plan's: a torrent gets it only when it is all there is.
        let place = indexed.count == 1 ? placement : TaskPlacement(directory: placement.directory)
        for (_, file) in torrents where BuildFlavor.hasBitTorrent {
            if file.request.url.scheme?.lowercased() == "magnet" {
                try addMagnet(file.request.url.absoluteString, source: src, placement: place)
            } else {
                try addTorrentFile(try await fetchTorrentFile(file.request), source: src, placement: place)
            }
        }
        guard !files.isEmpty else { return }
        var rest = resource
        rest.files = files.map(\.element)
        let engines = files.map { resolution.engine(for: $0.offset) }
        let fallbackTitle = FileNames.name(from: originURL ?? rest.files[0].request.url) ?? "download"
        var batch = try TaskBatch.from(rest, source: src, fallbackTitle: fallbackTitle) { file in
            let index = rest.files.firstIndex(of: file) ?? 0
            guard let named = engines[index] else { return try autoEngine(for: [file.request]) }
            guard case .chosen(let ref) = try coordinator.select(.named(named), for: [file.request]) else {
                throw EngineSelectionError.noEngine
            }
            return ref
        }
        batch.place(placement)
        // The options reach each file's engine with the task descriptor.
        if batch.tasks.count == files.count {
            for (i, item) in files.enumerated() {
                let own = resolution.options[item.offset] ?? nil
                if let merged = own ?? (options.isEmpty ? nil : options) { batch.tasks[i].descriptor?.options = merged }
            }
        }
        addBatch(batch)
    }

    /// A magnet link, or an http(s) link to a .torrent file: BitTorrent is the best match for it.
    /// Asks the full engine list, so when libtorrent failed to start the user is told so
    /// instead of getting the .torrent file saved.
    func wantsTorrent(_ request: TaskRequest) -> Bool {
        coordinator.selector.candidates(for: [request]).first?.ref.id == EngineRef.libtorrent.id
    }

    static func looksLikeTorrent(_ request: TaskRequest) -> Bool {
        request.url.scheme?.lowercased() == "magnet" || request.url.pathExtension.lowercased() == "torrent"
    }

    func autoEngine(for requests: [TaskRequest]) throws -> EngineRef {
        guard case .chosen(let ref) = try coordinator.select(.auto, for: requests) else {
            throw EngineSelectionError.noEngine
        }
        return ref
    }
}
