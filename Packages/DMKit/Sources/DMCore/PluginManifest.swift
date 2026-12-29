import Foundation

/// `plugin.json`: a plugin's manifest, second version (plan section 4). A plugin is one of two types:
///
/// - **task** (`type: "task"`): an operation area (the operation logic and its pages; started when
///   needed) and an engine area (a runtime per task, ended with the task). Either may be missing.
/// - **daemon** (`type: "daemon"`): one `runtime` for the whole plugin.
/// - **script** (`type: "script"`): scripts attached to other plugins' browsers (plan section 14,
///   userscript compatibility). It has no browser of its own: its operation area holds the `scripts` and the
///   permissions; a host browser that declares `browser.attach` runs them. A userscript becomes one
///   through `UserscriptConversion`.
///
/// What it takes (`accepts`, `parameters`, `newTask`) is said in the area that runs its tasks: `engine`, or a daemon's
/// `runtime`. The other declared fields (`settings`, `taskOptions`, `taskInfo`) and `accounts` sit at the top level. A Gopeed extension becomes a task plugin through `GopeedConversion`.
public struct PluginManifest: Hashable, Sendable {
    public var id: String
    public var name: String
    public var version: String
    /// The versions of the plug-in API it works with; nil: the first (`runs(on:)`).
    public var apiVersion: PluginAPIRange?
    public var author: String?
    public var summary: String?
    /// Icon file inside the plugin folder.
    public var icon: String?
    public var homepage: String?
    public var type: PluginKind
    public var operation: PluginArea?
    public var engine: PluginArea?
    /// A daemon's one runtime.
    public var runtime: PluginArea?
    public var settings: [PluginField]?
    public var taskOptions: [PluginField]?
    /// Read-only fields the engine fills in (plan section 5, a proposal).
    public var taskInfo: [PluginField]?
    public var accounts: [PluginAccount]?
    /// "gopeed@2" for a converted Gopeed extension.
    public var compat: String?
    /// The converted extension's scripts; set by `GopeedConversion`.
    public var gopeed: GopeedCompat?
    /// The converted userscript's metadata; set by `UserscriptConversion`.
    public var userscript: UserscriptCompat?
    /// Features the plugin uses that this version does not have (marked by the market's reviewer or
    /// found by the conversion), shown on the plugin's page.
    public var unsupported: [String]?
    /// The language this manifest's texts are in (BCP 47, any language). Nil: nobody said, as for every
    /// Gopeed extension.
    public var language: String?
    /// The language for users none of whose languages the plugin has.
    public var defaultLanguage: String?
    /// The texts in more languages: the plugin's `locales/<language>.json` files, or what a store's record adds.
    public var locales: [String: PluginTexts]?
    /// The language the texts are in now (`localized(for:)`); not in the file.
    public var textLanguage: String?
    /// The plugin's own texts in that language, for its programs (`PluginTexts.texts`); not in the file.
    public var programTexts: [String: String] = [:]

    public init(id: String, name: String, version: String, author: String? = nil, summary: String? = nil,
                icon: String? = nil, homepage: String? = nil, type: PluginKind = .task,
                operation: PluginArea? = nil, engine: PluginArea? = nil, runtime: PluginArea? = nil,
                settings: [PluginField]? = nil, taskOptions: [PluginField]? = nil,
                taskInfo: [PluginField]? = nil, accounts: [PluginAccount]? = nil, compat: String? = nil,
                gopeed: GopeedCompat? = nil, unsupported: [String]? = nil,
                userscript: UserscriptCompat? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.summary = summary
        self.icon = icon
        self.homepage = homepage
        self.type = type
        self.operation = operation
        self.engine = engine
        self.runtime = runtime
        self.settings = settings
        self.taskOptions = taskOptions
        self.taskInfo = taskInfo
        self.accounts = accounts
        self.compat = compat
        self.gopeed = gopeed
        self.unsupported = unsupported
        self.userscript = userscript
    }

    public var isGopeedCompat: Bool { compat == GopeedConversion.compat }
    public var isUserscriptCompat: Bool { compat == UserscriptConversion.compat }

    /// The scripts a script plugin attaches to host browsers.
    public var attachedScripts: [PluginPageScript] { type == .script ? (operation?.scripts ?? []) : [] }

    /// The area that makes and runs the plugin's tasks.
    public var taskArea: PluginArea? { type == .daemon ? runtime : engine }
    /// What the new-task window may hand this plugin (only the address is compared).
    public var accepts: PluginAccepts? { taskArea?.accepts }

    /// The area behind the plugin's own screen, its pages and its browser: `operation`, or a daemon's `runtime`.
    public var screen: PluginArea? { type == .daemon ? runtime : operation }
    /// Whether a program of the plugin's answers its pages and hears of its browser.
    public var hasScreenProgram: Bool { type == .daemon ? runtime != nil : operation?.env == "js" && operation?.entry != nil }

    /// What the plugin's screen and the program behind it may do.
    public var permissions: AreaPermissions { screen?.permissions ?? AreaPermissions() }

    /// Runtime environments this plugin needs; the market uses the same list to hide plugins we can't run.
    /// Pages ("web") need none.
    public var requiredEnvs: [String] {
        [operation?.env, engine?.env, runtime?.env].compactMap { $0 }.filter { $0 != "web" }
    }

    /// The page shown when the plugin is opened from the plugins tab.
    /// The first page of the operation area (a daemon: of its runtime).
    public var mainPage: PluginPage? {
        if servesPagesFromRuntime {
            let start = runtime?.ui?["start"]?.stringValue ?? "/"
            return PluginPage(id: "main", title: nil, entry: String(start.drop(while: { $0 == "/" })))
        }
        return screen?.pages?.first
    }

    /// The website a plugin's main screen is (`pages` with `url`): the external WebView. It is the
    /// app's browser (`browser`) with one page, without the address bar, tabs and attached scripts.
    public var website: PluginPage? {
        guard !servesPagesFromRuntime, screen?.browser == nil, let page = screen?.pages?.first, page.url != nil else { return nil }
        return page
    }

    /// Whether the plugin shows websites on its own screen, in either of the two ways.
    public var showsWebsites: Bool { screen?.browser != nil || website != nil }

    /// A daemon that serves its own pages (`runtime.ui.serve: "runtime"`, plan section 13): every
    /// path of its page goes to the daemon, not to the plugin folder.
    public var servesPagesFromRuntime: Bool { type == .daemon && runtime?.ui?["serve"]?.stringValue == "runtime" }

    /// Every declared field, by where it is shown.
    public func fields(_ place: PluginFieldPlace) -> [PluginField] {
        switch place {
        case .settings: return settings ?? []
        case .newTask: return taskArea?.newTask ?? []
        case .taskOptions: return taskOptions ?? []
        case .taskInfo: return taskInfo ?? []
        }
    }
}

public enum PluginKind: String, Codable, Hashable, Sendable {
    case task
    case daemon
    /// Scripts for other plugins' browsers (plan section 14, userscript compatibility).
    case script
}

public enum PluginFieldPlace: Sendable {
    case settings, newTask, taskOptions, taskInfo
}

/// Input strings a plugin takes in the new-task window (plan section 4).
public struct PluginAccepts: Codable, Hashable, Sendable {
    /// Match patterns (`*://example.com/watch/*`, see `MatchPattern`).
    public var urls: [String]?
    /// URL schemes ("ipfs").
    public var schemes: [String]?
    /// Path extensions without the dot ("nzb").
    public var extensions: [String]?

    public init(urls: [String]? = nil, schemes: [String]? = nil, extensions: [String]? = nil) {
        self.urls = urls
        self.schemes = schemes
        self.extensions = extensions
    }

    public var isEmpty: Bool { (urls ?? []).isEmpty && (schemes ?? []).isEmpty && (extensions ?? []).isEmpty }

    /// 0 = no; 1 = by scheme; 2 = by scheme and extension; 3 = by a URL pattern.
    public func match(_ url: URL) -> Int {
        if (urls ?? []).contains(where: { MatchPattern($0)?.matches(url) ?? false }) { return 3 }
        let scheme = url.scheme?.lowercased() ?? ""
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty, (extensions ?? []).contains(where: { $0.lowercased() == ext }) { return 2 }
        if (schemes ?? []).contains(where: { $0.lowercased() == scheme }) { return 1 }
        return 0
    }
}

/// One area of a plugin: the operation area, the engine area, or a daemon's runtime.
public struct PluginArea: Codable, Hashable, Sendable {
    /// "js" (QuickJS), "wasm", "linux"; "web" for an operation area with only pages, "native" for
    /// a built-in plugin's screen.
    public var env: String
    /// Script (or module) the runtime starts with.
    public var entry: String?
    /// Built-in libraries loaded into the runtime ("gopeed", "media").
    public var modules: [String]?
    /// The operation area's pages.
    public var pages: [PluginPage]?
    public var permissions: AreaPermissions
    /// Engine area (a daemon's runtime): the addresses it is asked about, besides its own plugin's tasks.
    public var accepts: PluginAccepts?
    /// Engine area (a daemon's runtime): which of a request's own parameters it takes (`url` or `url[]`, `method`,
    /// `headers`, `cookie`, `body`, `proxy`, `fingerprint`, `skipVerify`); one address and all but the last three when left out.
    /// A daemon says which, `firewall` among them. With the `newTask` fields that is what the new-task window shows and the
    /// engine gets. `{ "file": [endings] }` and `webview`: a file, or a page of the plugin's browser, instead of an address.
    public var parameters: [PluginParameter]?
    /// Engine area (a daemon's runtime): more fields for the new-task window; their values are the task's options.
    public var newTask: [PluginField]?
    /// Engine area (a daemon's runtime): what it can do for the user besides fetching.
    public var handles: [EngineAbility]?
    /// Operation area (a daemon's runtime): the plugin's browser, drawn by the app (RichWebview, plan section 10 point 8).
    public var browser: PluginBrowser?
    /// Operation area (a daemon's runtime): scripts put into every external page of the plugin (its browser tabs, pages
    /// it opens); never into the app's login window.
    public var scripts: [PluginPageScript]?
    // Daemon runtimes on Linux (plan section 13); read here, used from stage 7.
    public var image: String?
    public var overlay: String?
    public var `init`: String?
    public var args: [String]?
    public var port: Int?
    /// Folders of the container that outlive an update: the rest of its root starts anew when the image or the overlay changes.
    public var volumes: [String]?
    /// What the container has besides the usual: `video`, the hardware that decodes and encodes video as /dev/video0 and /dev/video1.
    public var devices: [String]?
    public static let video = "video"
    public var ui: JSONValue?

    public init(env: String, entry: String? = nil, modules: [String]? = nil, pages: [PluginPage]? = nil,
                permissions: AreaPermissions = AreaPermissions(), accepts: PluginAccepts? = nil, newTask: [PluginField]? = nil) {
        self.newTask = newTask
        self.env = env
        self.entry = entry
        self.modules = modules
        self.pages = pages
        self.permissions = permissions
        self.accepts = accepts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        env = try c.decodeIfPresent(String.self, forKey: .env) ?? "js"
        entry = try c.decodeIfPresent(String.self, forKey: .entry)
        modules = try c.decodeIfPresent([String].self, forKey: .modules)
        pages = try c.decodeIfPresent([PluginPage].self, forKey: .pages)
        permissions = try c.decodeIfPresent(AreaPermissions.self, forKey: .permissions) ?? AreaPermissions()
        accepts = try c.decodeIfPresent(PluginAccepts.self, forKey: .accepts)
        parameters = try c.decodeIfPresent([PluginParameter].self, forKey: .parameters)
        if let parameters, parameters.contains(.name(EngineParameter.url.name)), parameters.contains(.name(PluginParameter.addresses)) {
            throw DecodingError.dataCorruptedError(forKey: .parameters, in: c, debugDescription: "either \"url\" (one address per task) or \"url[]\" (several)")
        }
        newTask = try c.decodeIfPresent([PluginField].self, forKey: .newTask)
        handles = try c.decodeIfPresent([EngineAbility].self, forKey: .handles)
        browser = try c.decodeIfPresent(PluginBrowser.self, forKey: .browser)
        scripts = try c.decodeIfPresent([PluginPageScript].self, forKey: .scripts)
        image = try c.decodeIfPresent(String.self, forKey: .image)
        overlay = try c.decodeIfPresent(String.self, forKey: .overlay)
        `init` = try c.decodeIfPresent(String.self, forKey: .`init`)
        args = try c.decodeIfPresent([String].self, forKey: .args)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        volumes = try c.decodeIfPresent([String].self, forKey: .volumes)
        if let bad = volumes?.first(where: { !Self.isVolume($0) }) {
            throw DecodingError.dataCorruptedError(forKey: .volumes, in: c, debugDescription: "not a folder for a volume: \(bad)")
        }
        devices = try c.decodeIfPresent([String].self, forKey: .devices)
        if let bad = devices?.first(where: { $0 != Self.video }) {
            throw DecodingError.dataCorruptedError(forKey: .devices, in: c, debugDescription: "no such device: \(bad)")
        }
        ui = try c.decodeIfPresent(JSONValue.self, forKey: .ui)
    }

    /// A folder by its full path, and not one the app puts there itself.
    static func isVolume(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        return path.hasPrefix("/") && parts.allSatisfy { !["", ".", ".."].contains($0) } && !path.contains("\0")
            && !["indium", "proc", "sys", "dev", "tmp"].contains(parts.first ?? "")
    }

    public func uses(_ module: String) -> Bool { (modules ?? []).contains(module) }
}

/// A page of the plugin: an HTML file of its own (`entry`), or a website (`url`, plan section 0: the
/// external WebView). Exactly one of the two.
public struct PluginPage: Codable, Hashable, Sendable {
    public var id: String
    public var title: String?
    /// HTML file inside the plugin folder.
    public var entry: String?
    /// An http(s) address: the screen is that website, one page at a time and with no address bar.
    public var url: URL?

    public init(id: String, title: String? = nil, entry: String) {
        self.id = id
        self.title = title
        self.entry = entry
    }

    public init(id: String, title: String? = nil, url: URL) {
        self.id = id
        self.title = title
        self.url = url
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        entry = try c.decodeIfPresent(String.self, forKey: .entry)
        url = try c.decodeIfPresent(String.self, forKey: .url).flatMap(URL.init(string:))
        let isWebsite = ["http", "https"].contains(url?.scheme?.lowercased() ?? "") && url?.host != nil
        guard (entry != nil) != c.contains(.url), entry != nil || isWebsite else {
            throw DecodingError.dataCorruptedError(forKey: .entry, in: c,
                debugDescription: "page \(id) needs either \"entry\" (a file) or \"url\" (an http or https address)")
        }
    }
}

/// What one area may do (plan section 4, "permissions").
public struct AreaPermissions: Codable, Hashable, Sendable {
    /// Hosts the area's code may connect to: the short form of `firewall`.
    public var network: [HostPattern]
    /// How the code uses the plugin's login data: none, managed (the app attaches cookies) or read.
    public var cookies: CookieAccess
    /// The user may change `cookies` in the plugin's settings (plan section 9): custody on keeps the
    /// declared mode (`read` becomes `managed`), custody off makes it `read`.
    public var cookiesAdjustable: Bool
    /// The web area (RichWebview, pages that are not shown).
    public var web: WebPermissions?
    /// Raw sockets ("tcp", "udp"), and whether others may connect to it ("listen").
    public var sockets: [String]
    /// What `network` and `sockets` cannot say: addresses, ports, exceptions. In the form of the app's own rules.
    public var firewall: FirewallRules?
    /// May hand tasks to the downloader (field name is a proposal, plan section 18).
    public var tasks: Bool
    /// Engines it may hand tasks to; empty means the built-in HTTP engine only.
    public var engines: [String]
    /// The plugin's key-value storage (field name is a proposal, plan section 18).
    public var storage: Bool

    public init(network: [HostPattern] = [], cookies: CookieAccess = .none, cookiesAdjustable: Bool = false,
                web: WebPermissions? = nil, sockets: [String] = [], tasks: Bool = false,
                engines: [String] = [], storage: Bool = false, firewall: FirewallRules? = nil) {
        self.firewall = firewall
        self.network = network
        self.cookies = cookies
        self.cookiesAdjustable = cookiesAdjustable
        self.web = web
        self.sockets = sockets
        self.tasks = tasks
        self.engines = engines
        self.storage = storage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        network = try c.decodeIfPresent([HostPattern].self, forKey: .network) ?? []
        cookies = try c.decodeIfPresent(CookieAccess.self, forKey: .cookies) ?? .none
        cookiesAdjustable = try c.decodeIfPresent(Bool.self, forKey: .cookiesAdjustable) ?? false
        web = try c.decodeIfPresent(WebPermissions.self, forKey: .web)
        sockets = try c.decodeIfPresent([String].self, forKey: .sockets) ?? []
        tasks = try c.decodeIfPresent(Bool.self, forKey: .tasks) ?? false
        engines = try c.decodeIfPresent([String].self, forKey: .engines) ?? []
        storage = try c.decodeIfPresent(Bool.self, forKey: .storage) ?? false
        firewall = try c.decodeIfPresent(FirewallRules.self, forKey: .firewall)
    }

    /// Whether a plugin that may do this may see its login's cookies: it says so, or it has the login and sockets of its own
    /// (user decision 2026-12-25). With those nothing the app kept to itself would be safe with it, so the user is told so.
    public var readsCookies: Bool { cookies == .read || cookies == .managed && !sockets.isEmpty }

    /// Hosts its web views may navigate to.
    public var navigate: [HostPattern] { web?.navigate ?? [] }
    /// The firewall these declare: what is not in it is dropped.
    public var rules: FirewallRules {
        let short = FirewallRules(hosts: network, sockets: sockets)
        return firewall.map { short.after($0) } ?? short
    }
}

public enum CookieAccess: String, Codable, Hashable, Sendable {
    case none, managed, read
}

public struct WebPermissions: Codable, Hashable, Sendable {
    public var navigate: [HostPattern]
    /// "isolated" (the default) or "page" (scripts run in the page's own world).
    public var script: String?
    /// Downloads a page starts ("page") or the user starts ("user"): "off", "on" or "event".
    /// See `handling(_:)`.
    public var downloads: [String: String]?
    /// Items of the app's long-press menu: the built-in "download", or the plugin's own items.
    public var linkMenu: [PluginLinkMenuItem]?
    public var sniff: [String]?
    /// Whether a page may leave for another app: "off" (the default), "on" or "event". See `leaving`.
    public var openApps: String?
    /// Only pages that are not shown (the engine area's limit, plan section 14).
    public var hiddenOnly: Bool?

    public init(navigate: [HostPattern] = [], script: String? = nil, downloads: [String: String]? = nil,
                linkMenu: [PluginLinkMenuItem]? = nil, sniff: [String]? = nil, openApps: String? = nil, hiddenOnly: Bool? = nil) {
        self.navigate = navigate
        self.script = script
        self.downloads = downloads
        self.linkMenu = linkMenu
        self.sniff = sniff
        self.openApps = openApps
        self.hiddenOnly = hiddenOnly
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        navigate = try c.decodeIfPresent([HostPattern].self, forKey: .navigate) ?? []
        script = try c.decodeIfPresent(String.self, forKey: .script)
        downloads = try c.decodeIfPresent([String: String].self, forKey: .downloads)
        linkMenu = try c.decodeIfPresent([PluginLinkMenuItem].self, forKey: .linkMenu)
        sniff = try c.decodeIfPresent([String].self, forKey: .sniff)
        openApps = try c.decodeIfPresent(String.self, forKey: .openApps)
        hiddenOnly = try c.decodeIfPresent(Bool.self, forKey: .hiddenOnly)
    }

    /// What happens to a download from this source. Not declared: `on`.
    public func handling(_ source: WebDownloadSource) -> WebDownloadHandling {
        downloads?[source.rawValue].flatMap(WebDownloadHandling.init(rawValue:)) ?? .on
    }

    /// What happens to a link another app takes. Not declared, or not known: `off`.
    public var leaving: WebAppLinks { openApps.flatMap(WebAppLinks.init(rawValue:)) ?? .off }

    /// Whether the long-press menu has the built-in "Download Link".
    public var offersLinkDownload: Bool { linkMenu?.contains { $0.id == "download" } ?? false }

    /// The web area goes through the local proxy (plan section 10): it declared downloads that are
    /// not all `off`, or sniffing.
    public var usesProxy: Bool {
        (downloads?.values.contains { $0 != WebDownloadHandling.off.rawValue } ?? false) || !(sniff ?? []).isEmpty
    }

    /// Which media kinds the sniff events cover (`all` is every kind).
    public func sniffs(_ kind: String) -> Bool {
        let declared = sniff ?? []
        return declared.contains("all") || declared.contains(kind)
    }
}

/// Where a download in a web page came from (plan section 10): the page itself, or the user's
/// choice in the app's long-press menu. They are trusted differently.
public enum WebDownloadSource: String, Sendable {
    case page, user
}

/// What the app does with a download in the plugin's web pages (plan section 10, point 1).
public enum WebDownloadHandling: String, Sendable {
    /// No download; the page stays where it is.
    case off
    /// The app does what every browser does: what a page cannot show, or is marked as an attachment (`PageResponse.isFile`),
    /// opens the new-task window; the user agrees or gives it back to the page.
    case on
    /// The operation logic says what is a download, and asks for its task (`download` event).
    case event
}

/// What the app does with a link in the plugin's web pages that another app takes: a universal link (https) or an app's
/// own scheme (user decision 2026-12-25: the plugin says).
public enum WebAppLinks: String, Sendable {
    /// A page never leaves the app: an https link opens in the page, an app's own scheme does nothing.
    case off
    /// The other app opens, as from Safari.
    case on
    /// The operation logic says (`openApp` event).
    case event
}

/// One item of the long-press menu. In the manifest either a string ("download") or an object.
public struct PluginLinkMenuItem: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String?
    /// "link", "image", "video"; nil means links.
    public var contexts: [String]?

    public init(id: String, title: String? = nil, contexts: [String]? = nil) {
        self.id = id
        self.title = title
        self.contexts = contexts
    }

    private enum CodingKeys: String, CodingKey { case id, title, contexts }

    public init(from decoder: Decoder) throws {
        if let id = try? decoder.singleValueContainer().decode(String.self) {
            self.init(id: id)
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  title: try c.decodeIfPresent(String.self, forKey: .title),
                  contexts: try c.decodeIfPresent([String].self, forKey: .contexts))
    }

    public func encode(to encoder: Encoder) throws {
        if title == nil, contexts == nil {
            var c = encoder.singleValueContainer()
            try c.encode(id)
            return
        }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(contexts, forKey: .contexts)
    }
}

/// `operation.browser`: the app draws the browser (address bar, tabs); the plugin adds buttons.
public struct PluginBrowser: Codable, Hashable, Sendable {
    public var title: String?
    /// First page of a new tab; "about:blank" when missing.
    public var home: String?
    /// Buttons next to the address bar.
    public var toolbar: [PluginToolbarItem]?
    /// Which script plugins may run in this browser, and whether they load by themselves or only
    /// after the user ticks them in the "Userscripts" menu (user decision 2026-12-21). Missing: none.
    public var attach: BrowserAttach?

    public init(title: String? = nil, home: String? = nil, toolbar: [PluginToolbarItem]? = nil,
                attach: BrowserAttach? = nil) {
        self.title = title
        self.home = home
        self.toolbar = toolbar
        self.attach = attach
    }
}

/// A browser toolbar button. With `panel` it opens that page of the plugin from the bottom;
/// without, it sends a `toolbar` event to the operation logic.
public struct PluginToolbarItem: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    /// SF Symbol name.
    public var icon: String?
    public var title: String?
    /// HTML file inside the plugin folder.
    public var panel: String?

    public init(id: String, icon: String? = nil, title: String? = nil, panel: String? = nil) {
        self.id = id
        self.icon = icon
        self.title = title
        self.panel = panel
    }
}

/// A script the app puts into the plugin's external pages from their start (plan section 10).
public struct PluginPageScript: Codable, Hashable, Sendable {
    /// Match patterns of the pages it runs in (see `MatchPattern`).
    public var matches: [String]
    /// JS file inside the plugin folder.
    public var file: String
    /// "start" (before the page's own scripts, the default) or "end" (after the document loaded).
    /// Userscripts also have "menu" (`@run-at context-menu`): never by itself; the browser's "Userscripts"
    /// menu runs it on the page.
    public var runAt: String?
    /// "main" (the default) or "all" (frames too).
    public var frames: String?
    /// More pages, as userscript `@include` globs or `/regular expressions/` over the whole URL
    /// (see `URLGlob`). A page runs the script when it matches `matches` or `includes`.
    public var includes: [String]?
    /// Pages it never runs in: globs or `/regular expressions/` (`@exclude`)...
    public var excludes: [String]?
    /// ...and match patterns (`@exclude-match`).
    public var excludeMatches: [String]?
    /// JS files inside the plugin folder that run first, in the same scope (`@require`, fetched and
    /// pinned by the market).
    public var requires: [String]?

    public init(matches: [String], file: String, runAt: String? = nil, frames: String? = nil,
                includes: [String]? = nil, excludes: [String]? = nil, excludeMatches: [String]? = nil,
                requires: [String]? = nil) {
        self.matches = matches
        self.file = file
        self.runAt = runAt
        self.frames = frames
        self.includes = includes
        self.excludes = excludes
        self.excludeMatches = excludeMatches
        self.requires = requires
    }

    public func applies(to url: URL) -> Bool {
        let included = matches.contains { MatchPattern($0, query: true)?.matches(url) ?? false }
            || (includes ?? []).contains { URLGlob($0)?.matches(url) ?? false }
        guard included else { return false }
        if (excludes ?? []).contains(where: { URLGlob($0)?.matches(url) ?? false }) { return false }
        if (excludeMatches ?? []).contains(where: { MatchPattern($0, query: true)?.matches(url) ?? false }) { return false }
        return true
    }
}

/// A declared field (plan section 6): Gopeed's `settings[]` format plus a few types.
public struct PluginField: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var title: String
    public var description: String?
    public var required: Bool?
    /// "string", "number", "boolean", "select", "secret" (kept in the Keychain), "account" (a login
    /// row) or "action" (a button that sends an `update`). A string with `options` is drawn as a select,
    /// as in Gopeed.
    public var type: String
    public var value: JSONValue?
    public var options: [Option]?
    /// `account` fields: the id of the entry in `accounts`.
    public var account: String?
    /// Folded under "Show Details" until the user opens it (a required field left empty never is).
    public var advanced: Bool?
    /// The name of an SF Symbol, as for the browser's buttons.
    public var icon: String?
    /// Numbers: what it may be; `step` 1 takes whole ones only.
    public var min: Double?
    public var max: Double?
    public var step: Double?
    /// `taskInfo`: what the number counts, "bytes", "rate" (bytes a second) or "ratio".
    public var format: String?
    /// `taskOptions` and `taskInfo`: also there when the task is done; a button also when it does not run otherwise.
    public var always: Bool?

    public var id: String { name }

    public struct Option: Codable, Hashable, Sendable {
        public var label: String
        public var value: JSONValue

        public init(label: String, value: JSONValue) {
            self.label = label
            self.value = value
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            value = try c.decodeIfPresent(JSONValue.self, forKey: .value) ?? .null
            label = try c.decodeIfPresent(String.self, forKey: .label) ?? value.displayString
        }
    }

    public init(name: String, title: String, description: String? = nil, required: Bool? = nil, type: String,
                value: JSONValue? = nil, options: [Option]? = nil, account: String? = nil, advanced: Bool? = nil) {
        self.name = name
        self.title = title
        self.description = description
        self.required = required
        self.type = type
        self.value = value
        self.options = options
        self.account = account
        self.advanced = advanced
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? name
        description = try c.decodeIfPresent(String.self, forKey: .description)
        required = try c.decodeIfPresent(Bool.self, forKey: .required)
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "string"
        value = try c.decodeIfPresent(JSONValue.self, forKey: .value)
        options = try c.decodeIfPresent([Option].self, forKey: .options)
        account = try c.decodeIfPresent(String.self, forKey: .account)
        advanced = try c.decodeIfPresent(Bool.self, forKey: .advanced)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        min = try c.decodeIfPresent(Double.self, forKey: .min)
        max = try c.decodeIfPresent(Double.self, forKey: .max)
        step = try c.decodeIfPresent(Double.self, forKey: .step)
        format = try c.decodeIfPresent(String.self, forKey: .format)
        always = try c.decodeIfPresent(Bool.self, forKey: .always)
    }

    /// How the app draws it.
    public var kind: Kind {
        switch type {
        case "number": return .number
        case "boolean": return .boolean
        case "secret": return .secret
        case "account": return .account
        case "action": return .action
        case "select": return .select
        case "link": return .link
        default: return (options ?? []).isEmpty ? .string : .select
        }
    }

    public enum Kind: Sendable {
        case string, number, boolean, select, secret, account, action
        /// `taskInfo`: something to copy and to share.
        case link
    }
}

/// The name used before fields were shared by settings, new tasks and task options.
public typealias PluginSetting = PluginField

/// A login the plugin needs (plan section 9): the app opens `start` in its login window and is done
/// when the named cookie is set.
public struct PluginAccount: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    /// "web" (a site login in the app's login window).
    public var type: String
    public var title: String?
    public var start: String?
    public var doneWhenCookie: String?

    public init(id: String, type: String = "web", title: String? = nil, start: String? = nil, doneWhenCookie: String? = nil) {
        self.id = id
        self.type = type
        self.title = title
        self.start = start
        self.doneWhenCookie = doneWhenCookie
    }
}

/// What a converted Gopeed extension's runtime needs from its `manifest.json` (plan section 14).
public struct GopeedCompat: Codable, Hashable, Sendable {
    public struct Script: Codable, Hashable, Sendable {
        /// "onResolve", "onStart", "onError" or "onDone".
        public var event: String
        public var urls: [String]
        public var labels: [String]
        /// JS file, relative to the extension folder.
        public var entry: String

        public init(event: String, urls: [String] = [], labels: [String] = [], entry: String) {
            self.event = event
            self.urls = urls
            self.labels = labels
            self.entry = entry
        }
    }

    /// The Gopeed manifest's `name` and `author`; "author@name" is the extension's identity.
    public var name: String
    public var author: String?
    public var title: String?
    public var version: String?
    public var scripts: [Script]
    /// Version of the conversion that made this (`GopeedConversion.version`).
    public var converter: Int

    public init(name: String, author: String? = nil, title: String? = nil, version: String? = nil,
                scripts: [Script], converter: Int = GopeedConversion.version) {
        self.name = name
        self.author = author
        self.title = title
        self.version = version
        self.scripts = scripts
        self.converter = converter
    }

    public var identity: String {
        guard let author, !author.isEmpty else { return name }
        return "\(author)@\(name)"
    }

    /// Scripts for these events whose `match` takes the request: its URL (or raw URL) by pattern, or
    /// one of its label keys. As in Gopeed, a script without a match never runs.
    public func scripts(_ events: Set<String>, for request: TaskRequest) -> [Script] {
        scripts.filter { script in
            guard events.contains(script.event) else { return false }
            let url = request.rawURL ?? request.url
            if script.urls.contains(where: { MatchPattern($0)?.matches(url) ?? false }) { return true }
            if request.rawURL != nil, script.urls.contains(where: { MatchPattern($0)?.matches(request.url) ?? false }) {
                return true
            }
            return script.labels.contains { request.labels[$0] != nil }
        }
    }

    public static let taskEvents: Set<String> = ["onStart", "onError", "onDone"]
    public static let resolveEvent = "onResolve"
}

// MARK: - Reading plugin.json

extension PluginManifest: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, version, apiVersion, author, summary, icon, homepage, type, operation, engine, runtime
        // They belong to an area.
        case accepts, newTask
        case settings, taskOptions, taskInfo, accounts, compat, gopeed, unsupported, userscript
        case language, defaultLanguage, locales
        // A Gopeed extension's or userscript's market record: one set of permissions, no areas.
        case permissions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "0"
        apiVersion = try c.decodeIfPresent(PluginAPIRange.self, forKey: .apiVersion)
        author = try c.decodeIfPresent(String.self, forKey: .author)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        homepage = try c.decodeIfPresent(String.self, forKey: .homepage)
        settings = try c.decodeIfPresent([PluginField].self, forKey: .settings)
        taskOptions = try c.decodeIfPresent([PluginField].self, forKey: .taskOptions)
        taskInfo = try c.decodeIfPresent([PluginField].self, forKey: .taskInfo)
        accounts = try c.decodeIfPresent([PluginAccount].self, forKey: .accounts)
        gopeed = try c.decodeIfPresent(GopeedCompat.self, forKey: .gopeed)
        userscript = try c.decodeIfPresent(UserscriptCompat.self, forKey: .userscript)
        unsupported = try c.decodeIfPresent([String].self, forKey: .unsupported)
        compat = try c.decodeIfPresent(String.self, forKey: .compat)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        defaultLanguage = try c.decodeIfPresent(String.self, forKey: .defaultLanguage)
        locales = try c.decodeIfPresent([String: PluginTexts].self, forKey: .locales)

        type = try c.decodeIfPresent(PluginKind.self, forKey: .type) ?? .task
        for key in [CodingKeys.accepts, .newTask] where c.contains(key) {
            throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "\"\(key.rawValue)\" goes into \(type == .daemon ? "\"runtime\"" : "\"engine\"")")
        }
        operation = try c.decodeIfPresent(PluginArea.self, forKey: .operation)
        engine = try c.decodeIfPresent(PluginArea.self, forKey: .engine)
        runtime = try c.decodeIfPresent(PluginArea.self, forKey: .runtime)
        if let screen, screen.browser != nil, screen.pages?.contains(where: { $0.url != nil }) == true {
            throw DecodingError.dataCorruptedError(forKey: .operation, in: c,
                debugDescription: "a plugin shows a browser or one website (a page with a url), not both")
        }
        // A Gopeed market record (`compat` plus one set of permissions, no areas): the conversion
        // fills in the areas; keep the reviewed permissions for it.
        if operation == nil, engine == nil, runtime == nil,
           let permissions = try c.decodeIfPresent(AreaPermissions.self, forKey: .permissions) {
            operation = PluginArea(env: compat == nil ? "web" : "js", permissions: permissions)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(apiVersion, forKey: .apiVersion)
        try c.encodeIfPresent(author, forKey: .author)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encodeIfPresent(homepage, forKey: .homepage)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(operation, forKey: .operation)
        try c.encodeIfPresent(engine, forKey: .engine)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(settings, forKey: .settings)
        try c.encodeIfPresent(taskOptions, forKey: .taskOptions)
        try c.encodeIfPresent(taskInfo, forKey: .taskInfo)
        try c.encodeIfPresent(accounts, forKey: .accounts)
        try c.encodeIfPresent(compat, forKey: .compat)
        try c.encodeIfPresent(gopeed, forKey: .gopeed)
        try c.encodeIfPresent(userscript, forKey: .userscript)
        try c.encodeIfPresent(unsupported, forKey: .unsupported)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encodeIfPresent(defaultLanguage, forKey: .defaultLanguage)
        try c.encodeIfPresent(locales, forKey: .locales)
    }
}

extension PluginManifest {
    /// The parameter every daemon must take: the rules of the one task (`TaskDescriptor.firewall`). The app sees
    /// only that the daemon connects, not for which task, so it keeps to them by itself.
    public static let firewallParameter = "firewall"

    /// Reads a plugin folder: `plugin.json` and its `locales/`, converted when it is a Gopeed extension or a
    /// userscript (with or without a market record next to its `manifest.json` / `.user.js`). The texts are as
    /// written; `localized(for:)` makes them the user's.
    public static func load(from directory: URL) throws -> PluginManifest {
        let ours = directory.appendingPathComponent("plugin.json")
        if FileManager.default.fileExists(atPath: ours.path) {
            var manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: ours))
            // A ported extension's folder is its author's; a `locales` in there is not ours to read.
            if !manifest.isGopeedCompat, !manifest.isUserscriptCompat, let more = try PluginTexts.read(from: directory) {
                manifest.locales = (manifest.locales ?? [:]).merging(more) { _, file in file }
            }
            try manifest.checkLanguages()
            if manifest.isUserscriptCompat, manifest.userscript == nil {
                return try UserscriptConversion.convert(directory: directory, record: manifest)
            }
            if manifest.type == .daemon, manifest.runtime?.parameters?.contains(.name(firewallParameter)) != true {
                throw UserFacingError(L("A daemon plug-in's runtime.parameters must include \"\(firewallParameter)\": one program handles all tasks, so it has to follow each task's firewall rules itself"))
            }
            guard manifest.isGopeedCompat, manifest.gopeed == nil else { return manifest }
            return try GopeedConversion.convert(directory: directory, record: manifest)
        }
        if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("manifest.json").path),
           UserscriptConversion.scriptFile(in: directory) != nil {
            return try UserscriptConversion.convert(directory: directory, record: nil)
        }
        return try GopeedConversion.convert(directory: directory, record: nil)
    }
}

/// The few fields of a Gopeed `manifest.json` the host needs. DMRuntime parses the full file.
public struct GopeedManifestSummary: Codable, Sendable {
    public var name: String
    public var author: String?
    public var title: String?
    public var description: String?
    public var icon: String?
    public var version: String?
    public var homepage: String?
    public var settings: [PluginField]?
    public var scripts: [GopeedScriptSummary]?

    public var identity: String { (author?.isEmpty == false) ? "\(author!)@\(name)" : name }

    public static func load(from directory: URL) throws -> GopeedManifestSummary {
        try JSONDecoder().decode(GopeedManifestSummary.self,
                                 from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
    }
}

public struct GopeedScriptSummary: Codable, Sendable {
    public struct Match: Codable, Sendable {
        public var urls: [String]?
        public var labels: [String]?
    }
    public var event: String
    public var match: Match?
    public var entry: String
}
