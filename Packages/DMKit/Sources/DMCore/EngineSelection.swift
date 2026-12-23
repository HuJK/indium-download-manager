import Foundation

/// One kind of request an engine takes: a URL scheme, optionally narrowed to file extensions.
public struct EngineAcceptRule: Hashable, Sendable {
    /// Lowercased URL schemes ("https", "magnet").
    public var schemes: Set<String>
    /// Lowercased path extensions without the dot ("torrent"); nil means any path.
    public var extensions: Set<String>?

    public init(schemes: Set<String>, extensions: Set<String>? = nil) {
        self.schemes = Set(schemes.map { $0.lowercased() })
        self.extensions = extensions.map { Set($0.map { $0.lowercased() }) }
    }

    /// How specifically this rule matches the request: 0 = no match, 1 = by scheme,
    /// 2 = by scheme and extension. A rule that names the file type wins over a generic one, so a
    /// link to a `.torrent` file goes to BitTorrent rather than being saved as a file.
    public func match(_ request: TaskRequest) -> Int {
        guard let scheme = request.url.scheme?.lowercased(), schemes.contains(scheme) else { return 0 }
        guard let extensions else { return 1 }
        return extensions.contains(request.url.pathExtension.lowercased()) ? 2 : 0
    }
}

/// What an engine can do. Engine selection reads only this and the requests themselves.
public struct EngineCapabilities: Hashable, Sendable {
    /// Keeps downloading while the app is suspended, without a background permission.
    public var background: Bool
    /// Can continue an interrupted download instead of starting over.
    public var resume: Bool
    /// Can send a request body (POST forms).
    public var requestBody: Bool

    public init(background: Bool, resume: Bool, requestBody: Bool) {
        self.background = background
        self.resume = resume
        self.requestBody = requestBody
    }
}

/// An engine as the selector sees it: which requests it takes and what it can do.
public struct EngineDeclaration: Hashable, Sendable {
    public var ref: EngineRef
    public var accepts: [EngineAcceptRule]
    public var capabilities: EngineCapabilities
    /// A restricted engine only starts from something the app hands it (a web download in
    /// progress), never from a typed URL: automatic choice and the "ask" list leave it out.
    public var restricted: Bool
    /// URL match patterns (a plugin engine's `accepts.urls`); a match beats any scheme or extension rule.
    public var patterns: [String]
    /// Requests the engine takes only when it is named: a plugin engine takes the tasks its own
    /// operation logic resolved, whatever their URLs, but is never picked for them automatically.
    public var namedOnly: [EngineAcceptRule]

    public init(ref: EngineRef, accepts: [EngineAcceptRule], capabilities: EngineCapabilities,
                restricted: Bool = false, patterns: [String] = [], namedOnly: [EngineAcceptRule] = []) {
        self.ref = ref
        self.accepts = accepts
        self.capabilities = capabilities
        self.restricted = restricted
        self.patterns = patterns
        self.namedOnly = namedOnly
    }

    /// 0 when the engine cannot take the request, otherwise how specifically it matches
    /// (3 = by a URL pattern).
    public func match(_ request: TaskRequest, named: Bool = false) -> Int {
        if request.body != nil, !capabilities.requestBody { return 0 }
        let url = request.rawURL ?? request.url
        if patterns.contains(where: { MatchPattern($0)?.matches(url) ?? false }) { return 3 }
        let score = accepts.map { $0.match(request) }.max() ?? 0
        if score == 0, named { return namedOnly.map { $0.match(request) }.max() ?? 0 }
        return score
    }

    /// A plugin's engine area (plan section 5). Its `accepts` (URL patterns, schemes, extensions) are
    /// what automatic choice may give it; any http(s) or `blob:` request (plus its schemes) when named.
    /// A daemon's are its plugin's `accepts`.
    public static func plugin(_ plugin: InstalledPlugin) -> EngineDeclaration? {
        guard let ref = plugin.engineRef else { return nil }
        let accepts: PluginAccepts
        if plugin.manifest.type == .daemon {
            accepts = plugin.manifest.accepts ?? PluginAccepts()
        } else {
            guard let area = plugin.manifest.engine else { return nil }
            accepts = area.accepts ?? PluginAccepts()
        }
        var rules: [EngineAcceptRule] = []
        if let schemes = accepts.schemes, !schemes.isEmpty {
            rules.append(EngineAcceptRule(schemes: Set(schemes)))
        }
        if let extensions = accepts.extensions, !extensions.isEmpty {
            rules.append(EngineAcceptRule(schemes: ["http", "https"], extensions: Set(extensions)))
        }
        return EngineDeclaration(
            ref: ref, accepts: rules,
            capabilities: EngineCapabilities(background: false, resume: false, requestBody: true),
            patterns: accepts.urls ?? [],
            namedOnly: [EngineAcceptRule(schemes: Set(["http", "https", "blob"] + (accepts.schemes ?? [])))])
    }
}

extension EngineDeclaration {
    public static let http = EngineDeclaration(
        ref: .http, accepts: [EngineAcceptRule(schemes: ["http", "https"])],
        capabilities: EngineCapabilities(background: true, resume: true, requestBody: true))

    public static let libtorrent = EngineDeclaration(
        ref: .libtorrent,
        accepts: [EngineAcceptRule(schemes: ["magnet"]),
                  EngineAcceptRule(schemes: ["http", "https"], extensions: ["torrent"])],
        capabilities: EngineCapabilities(background: false, resume: true, requestBody: false))


    /// WKDownload: only takes downloads a web view already started.
    public static let webKit = EngineDeclaration(
        ref: .webKit, accepts: [EngineAcceptRule(schemes: ["blob", "data", "http", "https"])],
        capabilities: EngineCapabilities(background: false, resume: false, requestBody: true),
        restricted: true)

    /// HLS playlists and DASH manifests by their extension; a sniffed stream names the engine, whatever
    /// its address looks like.
    public static let hls = EngineDeclaration(
        ref: .hls, accepts: [EngineAcceptRule(schemes: ["http", "https"], extensions: ["m3u8", "mpd"])],
        capabilities: EngineCapabilities(background: true, resume: true, requestBody: false),
        namedOnly: [EngineAcceptRule(schemes: ["http", "https"])])

    /// The built-in engines, in the order used to break ties.
    public static let builtins: [EngineDeclaration] = [.http, .hls, .libtorrent, .webKit]
}

/// How the engine for new work is chosen (the `engine` field of a task draft).
public enum EngineChoice: Hashable, Sendable {
    /// The app picks one; no dialog.
    case auto
    /// This engine, or an error when it cannot take the requests; never a silent switch.
    case named(String)
    /// The user picks from the engines that can take the requests.
    case ask
}

public enum EngineSelection: Hashable, Sendable {
    case chosen(EngineRef)
    /// Show these, best first, and let the user pick.
    case ask([EngineRef])
}

/// One set of rules for the new-task window, plugin drafts and (later) delegated transfers.
public struct EngineSelector: Sendable {
    public var declarations: [EngineDeclaration]

    public init(declarations: [EngineDeclaration] = EngineDeclaration.builtins) {
        self.declarations = declarations
    }

    public func declaration(for id: String) -> EngineDeclaration? {
        return declarations.first { $0.ref.id == id }
    }

    /// Engines that take every request, best first: the most specific match, then engines that run
    /// in the background, then declaration order. Restricted engines are left out.
    public func candidates(for requests: [TaskRequest]) -> [EngineDeclaration] {
        guard !requests.isEmpty else { return [] }
        let scored: [(offset: Int, decl: EngineDeclaration, score: Int)] = declarations.enumerated().compactMap {
            guard !$0.element.restricted else { return nil }
            let decl = $0.element
            let scores = requests.map { decl.match($0) }
            guard let worst = scores.min(), worst > 0 else { return nil }
            return ($0.offset, $0.element, worst)
        }
        return scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.decl.capabilities.background != $1.decl.capabilities.background {
                return $0.decl.capabilities.background
            }
            return $0.offset < $1.offset
        }.map(\.decl)
    }

    public func select(_ choice: EngineChoice, for requests: [TaskRequest]) throws -> EngineSelection {
        switch choice {
        case .auto:
            guard let best = candidates(for: requests).first else { throw EngineSelectionError.noEngine }
            return .chosen(best.ref)
        case .ask:
            let list = candidates(for: requests)
            guard !list.isEmpty else { throw EngineSelectionError.noEngine }
            return .ask(list.map(\.ref))
        case .named(let id):
            guard let decl = declaration(for: id) else { throw EngineSelectionError.unknownEngine(id) }
            guard !decl.restricted, !requests.isEmpty, requests.allSatisfy({ decl.match($0, named: true) > 0 }) else {
                throw EngineSelectionError.engineRejects(decl.ref.displayName)
            }
            return .chosen(decl.ref)
        }
    }
}

public enum EngineSelectionError: Error, Equatable, LocalizedError {
    case noEngine
    case unknownEngine(String)
    case engineRejects(String)

    public var errorDescription: String? {
        switch self {
        case .noEngine: return "沒有引擎能下載這個網址"
        case .unknownEngine(let id): return "找不到引擎「\(id)」"
        case .engineRejects(let name): return "「\(name)」不能下載這個請求"
        }
    }
}
