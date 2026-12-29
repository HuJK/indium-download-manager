import Foundation

/// One kind of request an engine takes: a URL scheme, optionally narrowed to file extensions.
public struct EngineAcceptRule: Hashable, Sendable {
    /// Lowercased URL schemes ("https").
    public var schemes: Set<String>
    /// Lowercased path extensions without the dot ("m3u8"); nil means any path.
    public var extensions: Set<String>?
    /// Such a request is for this engine and nobody else: who only has a part in others' tasks
    /// (`EngineDeclaration.joins`) stays out of it.
    public var alone: Bool

    public init(schemes: Set<String>, extensions: Set<String>? = nil, alone: Bool = false) {
        self.schemes = Set(schemes.map { $0.lowercased() })
        self.extensions = extensions.map { Set($0.map { $0.lowercased() }) }
        self.alone = alone
    }

    /// Any address.
    static let anything = EngineAcceptRule(schemes: ["*"])

    /// How specifically this rule matches the request: 0 = no match, 1 = by scheme,
    /// 2 = by scheme and extension. A rule that names the file type wins over a generic one, so a
    /// link to a playlist goes to the engine for streams rather than being saved as a file.
    public func match(_ request: TaskRequest) -> Int {
        guard let scheme = request.url.scheme?.lowercased(), schemes.contains(scheme) || schemes.contains("*") else { return 0 }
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
    /// The ways to fill it in; a request uses one of them.
    public var forms: [EngineForm]
    /// URL match patterns (a plugin engine's `accepts.urls`); a match beats any scheme or extension rule.
    public var patterns: [String]
    /// Patterns of requests it only has a part in, whoever downloads them (a Gopeed extension that sets a proxy).
    public var joins: [String] = []
    /// Requests the engine takes only when it is named: a plugin engine takes the tasks its own
    /// operation logic resolved, whatever their URLs, but is never picked for them automatically.
    public var namedOnly: [EngineAcceptRule]
    /// Reads the links it takes.
    public var links: LinkReader?
    /// What its subtasks are given, unless who asks for them says otherwise.
    public var subtaskOptions: [String: JSONValue] = [:]
    /// Fields of its tasks, as a plug-in's manifest declares them (`PluginManifest.fields`): for an engine that is no plug-in.
    public var taskOptions: [PluginField] = [], taskInfo: [PluginField] = []
    /// What it is called where the user chooses one, if not as everywhere.
    public var choiceName: String?
    /// The files of its own library, on each system: threads of its own begin there, which nobody else is to blame for.
    public var libraries: Set<String> = []

    public init(ref: EngineRef, accepts: [EngineAcceptRule], capabilities: EngineCapabilities,
                forms: [EngineForm] = [.request], patterns: [String] = [], namedOnly: [EngineAcceptRule] = []) {
        self.ref = ref
        self.accepts = accepts
        self.capabilities = capabilities
        self.forms = forms
        self.patterns = patterns
        self.namedOnly = namedOnly
    }

    /// Whether there is a way to fill it in without a handle. Without one only an interface can make its
    /// tasks: automatic choice, the "ask" list and the new-task window's menu leave the engine out.
    public var madeByHand: Bool { forms.contains { $0.handle == nil } }
    /// Whether several addresses can be one task.
    public var takesSeveral: Bool { form(with: nil)?.takesSeveral == true }
    /// The schemes of the addresses it is given without being named.
    var schemes: Set<String> { accepts.reduce(into: Set(patterns.compactMap { MatchPattern($0) }.flatMap(\.schemes))) { $0.formUnion($1.schemes) } }
    /// The endings of the files it takes.
    public var extensions: [String] { form(with: .file)?.extensions ?? [] }

    /// The way that goes with this handle, or with none.
    public func form(with handle: TaskHandleKind?) -> EngineForm? { forms.first { $0.handle == handle } }

    /// 0 when the engine cannot take the request, otherwise how specifically it matches
    /// (4 = by a URL pattern).
    /// - Parameter alone: somebody wants such requests for themselves (`EngineAcceptRule.alone`).
    public func match(_ request: TaskRequest, named: Bool = false, alone: Bool = false) -> Int {
        if request.body != nil, !capabilities.requestBody { return 0 }
        if !request.connection.isEmpty {
            let form = form(with: nil)?.parameters ?? []
            guard [EngineParameter.proxy, .fingerprint, .skipVerify].allSatisfy({ !request.fills($0) || form.contains($0) }) else { return 0 }
        }
        let url = request.rawURL ?? request.url
        if patterns.contains(where: { MatchPattern($0)?.matches(url) ?? false }) { return 4 }
        if !alone, joins.contains(where: { MatchPattern($0)?.matches(url) ?? false }) { return 3 }
        let score = accepts.map { $0.match(request) }.max() ?? 0
        if score == 0, named { return namedOnly.map { $0.match(request) }.max() ?? 0 }
        return score
    }

    /// Schemes no plug-in can have: pages and the system use them.
    private static let reserved: Set<String> = ["about", "blob", "data", "file", "indium", "javascript"]

    /// A plugin's engine area (plan section 5). Its `accepts` (URL patterns, schemes, extensions) are
    /// what automatic choice may give it; any http(s) or `blob:` request (plus its schemes) when named.
    public static func plugin(_ plugin: InstalledPlugin) -> EngineDeclaration? {
        guard let ref = plugin.engineRef else { return nil }
        let accepts = plugin.manifest.accepts ?? PluginAccepts(), forms = plugin.engineForms
        let schemes = Set((accepts.schemes ?? []).map { $0.lowercased() }).subtracting(reserved)
        var rules: [EngineAcceptRule] = []
        if !schemes.isEmpty { rules.append(EngineAcceptRule(schemes: schemes)) }
        if let extensions = accepts.extensions, !extensions.isEmpty {
            rules.append(EngineAcceptRule(schemes: ["http", "https"], extensions: Set(extensions)))
        }
        return EngineDeclaration(
            ref: ref, accepts: rules,
            capabilities: EngineCapabilities(background: false, resume: false, requestBody: forms.contains { $0.parameters.contains(.body) }),
            forms: forms, patterns: accepts.urls ?? [],
            namedOnly: [EngineAcceptRule(schemes: schemes.union(["http", "https", "blob"]))])
    }
}

extension InstalledPlugin {
    /// What its engine is given of a request.
    public var engineForm: EngineForm { engineForms[0] }
    public var engineForms: [EngineForm] { manifest.taskArea?.forms ?? [.request] }
}

extension EngineDeclaration {
    public static let http: EngineDeclaration = {
        var made = EngineDeclaration(ref: .http, accepts: [EngineAcceptRule(schemes: ["http", "https"])],
                                     capabilities: EngineCapabilities(background: true, resume: true, requestBody: true),
                                     forms: [.request.several, .handle(.response, "download", L("Current download"))])
        made.choiceName = L("HTTP (background download)")
        return made
    }()

    /// For what the system's client cannot do: a proxy of its own, a browser's fingerprint, any certificate.
    /// Automatic choice comes to it only then, because it stops with the app.
    public static let libcurl: EngineDeclaration = {
        var made = EngineDeclaration(ref: .libcurl, accepts: [EngineAcceptRule(schemes: ["http", "https"])],
                                     capabilities: EngineCapabilities(background: false, resume: true, requestBody: true), forms: [.connection.several])
        made.libraries = ["IndiumCurl", "indiumcurl.dll", "libindiumcurl.so"]
        return made
    }()

    /// WKDownload: only takes downloads a web view already started.
    public static let webObject = EngineDeclaration(
        ref: .webObject, accepts: [EngineAcceptRule(schemes: ["blob", "data", "http", "https"])],
        capabilities: EngineCapabilities(background: false, resume: false, requestBody: true),
        forms: [.handle(.pageDownload, "download", L("The page's file")), .handle(.content, "content", L("Content made by the plug-in"))])

    /// The Task of every Gopeed extension: whatever an extension's result may be, it goes to a subtask.
    public static let gopeed = gopeed([])

    /// What it takes is what the extensions that are turned on say.
    public static func gopeed(_ extensions: [InstalledPlugin]) -> EngineDeclaration {
        func urls(_ events: Set<String>) -> [String] { extensions.flatMap { $0.manifest.gopeed?.scripts ?? [] }.filter { events.contains($0.event) }.flatMap(\.urls) }
        var made = EngineDeclaration(ref: .gopeed, accepts: [], capabilities: EngineCapabilities(background: false, resume: true, requestBody: true),
                                     forms: [.connection, .handle(.content, "content", L("Content made by the plug-in"))],
                                     patterns: urls([GopeedCompat.resolveEvent]),
                                     namedOnly: [.anything])
        made.joins = urls(GopeedCompat.taskEvents)
        return made
    }

    /// MSE recording: takes the page itself.
    public static let webMSE: EngineDeclaration = {
        var made = EngineDeclaration(ref: .webMSE, accepts: [], capabilities: EngineCapabilities(background: false, resume: false, requestBody: false),
                                     forms: [.handle(.mediaSource, "page", L("Page"))])
        var page = PluginField(name: "page", title: L("Open Page"), type: "action"), finish = PluginField(name: "finish", title: L("Stop Here and Save as Video"), type: "action")
        (page.icon, page.always, finish.icon, finish.always) = ("play.rectangle", true, "stop.circle", true)
        made.taskOptions = [page, finish]
        made.taskInfo = [PluginField(name: "recorded", title: L("Recorded"), type: "string"), PluginField(name: "missing", title: L("Missing"), type: "string")]
        return made
    }()

    /// HLS playlists and DASH manifests by their extension; a sniffed stream names the engine, whatever
    /// its address looks like.
    public static let hls = EngineDeclaration(
        ref: .hls, accepts: [EngineAcceptRule(schemes: ["http", "https"], extensions: ["m3u8", "mpd"])],
        capabilities: EngineCapabilities(background: true, resume: true, requestBody: false),
        forms: [.get], namedOnly: [EngineAcceptRule(schemes: ["http", "https"])])

    /// The core's own engines, in the order used to break ties. The app adds those of its other parts (TorrentKit, Ed2kKit),
    /// which bring their declarations along.
    public static let builtins: [EngineDeclaration] = [.http, .libcurl, .hls, .webObject, .webMSE, .gopeed]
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

/// One set of rules for the new-task window, plugin drafts and subtasks.
public struct EngineSelector: Sendable {
    public var declarations: [EngineDeclaration]

    public init(declarations: [EngineDeclaration] = EngineDeclaration.builtins) {
        self.declarations = declarations
    }

    public func declaration(for id: String) -> EngineDeclaration? {
        return declarations.first { $0.ref.id == id }
    }

    /// Whether an engine wants the request for itself.
    public func isForOneAlone(_ request: TaskRequest) -> Bool { declarations.contains { $0.accepts.contains { $0.alone && $0.match(request) > 0 } } }

    /// Engines that take every request, best first: the most specific match, then engines that run
    /// in the background, then declaration order. Engines that only take a handle are left out, and for several requests
    /// those that take one address.
    public func candidates(for requests: [TaskRequest]) -> [EngineDeclaration] {
        guard !requests.isEmpty else { return [] }
        let alone = requests.map(isForOneAlone)
        let scored: [(offset: Int, decl: EngineDeclaration, score: Int)] = declarations.enumerated().compactMap {
            guard $0.element.madeByHand, requests.count == 1 || $0.element.takesSeveral else { return nil }
            let decl = $0.element
            let scores = zip(requests, alone).map { decl.match($0, alone: $1) }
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

    /// What can be said of a request on this engine; where nobody chose it, what any other says that takes it as well: the
    /// automatic choice goes by what is asked for.
    public func form(_ request: TaskRequest, on ref: EngineRef, isChosen: Bool) -> EngineForm {
        guard let own = declaration(for: ref.id) else { return .link }
        let form = own.form(with: nil) ?? .request, plain = TaskRequest(url: request.url)
        guard !isChosen, own.match(plain) > 0 else { return form }
        return declarations.filter { $0.madeByHand && $0.match(plain) == own.match(plain) }.compactMap { $0.form(with: nil) }.max { $0.parameters.count < $1.parameters.count } ?? form
    }

    /// Whether somebody takes addresses that begin like this one.
    public func takesAddresses(like url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return declarations.contains { $0.madeByHand && $0.schemes.contains(scheme) }
    }

    /// Why nobody takes them. The app knows links and files by what engines say they take, and by nothing else: one that is
    /// for an engine it does not have is as unknown as any other.
    public func refusal(of requests: [TaskRequest]) -> EngineSelectionError {
        requests.first { !takesAddresses(like: $0.url) }.map { .unknownScheme(LinkText.beginning(of: $0.url)) } ?? .noEngine
    }

    public func refusal(ofFile name: String) -> EngineSelectionError {
        let ending = (name as NSString).pathExtension
        return .unknownFileType(ending.isEmpty ? name : "." + ending)
    }

    /// Engines that take a file with this ending, in declaration order.
    public func candidates(forFile name: String) -> [EngineDeclaration] {
        let ending = (name as NSString).pathExtension.lowercased()
        return declarations.filter { $0.extensions.contains(ending) }
    }

    /// `handle`: what comes with the request. An engine that needs one is only had by name and with it.
    public func select(_ choice: EngineChoice, for requests: [TaskRequest], handle: TaskHandleKind? = nil) throws -> EngineSelection {
        switch choice {
        case .auto:
            guard let best = candidates(for: requests).first else { throw refusal(of: requests) }
            return .chosen(best.ref)
        case .ask:
            let list = candidates(for: requests)
            guard !list.isEmpty else { throw refusal(of: requests) }
            return .ask(list.map(\.ref))
        case .named(let id):
            guard let decl = declaration(for: id) else { throw EngineSelectionError.unknownEngine(id) }
            // With a handle there is no address to look at, and an engine that has no use for it is refused.
            if let handle {
                guard decl.form(with: handle) != nil else { throw EngineSelectionError.engineRejects(decl.ref.displayName) }
                return .chosen(decl.ref)
            }
            guard decl.form(with: nil) != nil else { throw EngineSelectionError.needsHandle(decl.ref.displayName) }
            guard requests.count < 2 || decl.takesSeveral else { throw EngineSelectionError.oneAddress(decl.ref.displayName) }
            guard !requests.isEmpty, requests.allSatisfy({ decl.match($0, named: true) > 0 }) else {
                throw EngineSelectionError.engineRejects(decl.ref.displayName)
            }
            return .chosen(decl.ref)
        }
    }
}

public enum EngineSelectionError: Error, Equatable, LocalizedError {
    case noEngine
    /// No engine there is takes such addresses: how it begins (`demo://`).
    case unknownScheme(String)
    /// ... or such files: the ending with its dot, or the name of one that has none.
    case unknownFileType(String)
    case unknownEngine(String)
    case engineRejects(String)
    /// It takes nothing but what a page can give (`EngineDeclaration.madeByHand`).
    case needsHandle(String)
    /// It makes a task of one address (`url`, not `url[]`).
    case oneAddress(String)

    public var errorDescription: String? {
        switch self {
        case .noEngine: return L("No engine can download this address")
        case .unknownScheme(let beginning): return L("Unknown URL scheme: \(beginning)")
        case .unknownFileType(let ending): return L("Unknown file type: \(ending)")
        case .unknownEngine(let id): return L("Engine \"\(id)\" not found")
        case .engineRejects(let name): return L("\"\(name)\" can't download this request")
        case .needsHandle(let name): return L("\"\(name)\" can't be started by hand, only from a page")
        case .oneAddress(let name): return L("\"\(name)\" takes one address per task")
        }
    }
}
