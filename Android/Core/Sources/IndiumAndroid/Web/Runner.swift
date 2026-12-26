import DMCore
import DMRuntime
import DMWeb
import Foundation
import Observation

/// The plug-in whose screen covers the app (App/iOS/PluginRunnerView.swift). Closing it ends the plug-in; its tasks go on.
@MainActor
@Observable
final class Runner {
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored let shell: MobileShell
    private(set) var plugin: InstalledPlugin?
    /// Its own page (`ext://`).
    private(set) var page: PluginPage?
    /// A plug-in with a page of its own and a browser: the browser is over the page.
    private(set) var showsBrowser = false
    /// A panel of the browser's toolbar.
    private(set) var panel: (item: PluginToolbarItem, page: PluginPage)?
    /// What the user writes as an address; nil: they do not.
    @ObservationIgnored private var presented = 0

    init(_ model: AppModel, _ shell: MobileShell) { (self.model, self.shell) = (model, shell) }

    var hasPage: Bool { plugin.map { $0.manifest.mainPage != nil && $0.manifest.website == nil } ?? false }
    var hasBrowser: Bool { plugin?.manifest.showsWebsites ?? false }
    /// The browser on screen.
    var browser: RichBrowser? {
        guard let plugin, hasBrowser, showsBrowser || !hasPage else { return nil }
        return model.browser(for: plugin)
    }

    /// Another plug-in is on screen, or none.
    func follow(_ new: InstalledPlugin?) {
        if new?.id != plugin?.id {
            hideBrowser()
            page?.close()
            page = nil
            plugin = new
            guard let new else { return }
            if hasPage { page = PluginPage(new, model: model) }
            if hasBrowser {
                presented = model.browser(for: new).window.presentRequests
                watch()
            }
            if browser != nil { appeared() }
        } else if let new { plugin = new }
    }

    /// `indium.browser.present()`, and a panel the plug-in opens.
    private func watch() {
        guard let plugin, hasBrowser else { return }
        let window = model.browser(for: plugin).window
        let (requests, panel) = withObservationTracking { (window.presentRequests, window.panel) } onChange: { Task { @MainActor [weak self] in self?.watch() } }
        if requests != presented {
            presented = requests
            showBrowser()
        }
        if panel?.id != self.panel?.item.id {
            self.panel?.page.close()
            self.panel = panel.map { ($0, PluginPage(plugin, model: model, entry: $0.panel ?? "index.html")) }
        }
    }

    func showBrowser() {
        guard hasPage, !showsBrowser else { return }
        showsBrowser = true
        appeared()
    }

    func hideBrowser() {
        if let browser {
            browser.window.isPresented = false
            browser.window.panel = nil
        }
        panel?.page.close()
        panel = nil
        showsBrowser = false
    }

    private func appeared() {
        guard let browser else { return }
        browser.window.isPresented = true
        if browser.tabs.isEmpty { browser.open() } else { browser.active?.wake() }
    }

    /// The way out of the browser: to the plug-in's page, or out of the plug-in.
    var closeTitle: String { hasPage ? L("Hide Browser") : L("Close \"\(plugin?.manifest.name ?? "")\"") }
    func leaveBrowser() { if hasPage { hideBrowser() } else { shell.exitPlugin(showDownloads: false) } }
}

struct RunnerScreen: Encodable {
    var plugin, name: String
    /// The web view of the plug-in's own page.
    var page: Int?
    /// It can be opened over the page.
    var browserTitle: String?
    var isEmpty: Bool

    @MainActor
    init?(_ runner: Runner) {
        guard let plugin = runner.plugin else { return nil }
        (self.plugin, name) = (plugin.id, plugin.manifest.name)
        page = (runner.page?.page as? WebViewPage)?.number
        browserTitle = runner.hasPage && runner.hasBrowser ? plugin.manifest.screen?.browser?.title ?? L("Browser") : nil
        isEmpty = !runner.hasPage && !runner.hasBrowser
    }
}

/// The browser of a plug-in, as `App/iOS/RichBrowserView.swift` and `BrowserBar.swift` show it.
struct BrowserScreen: Encodable {
    struct Tab: Encodable {
        var id, title: String
        var page: Int?
        var isActive: Bool
    }
    struct Failure: Encodable { var title, message, url: String, canRetry: Bool }
    struct Warning: Encodable {
        var host, explanation, name, fingerprint: String
        var until, refusal: String?
        var hasChanged, canProceed: Bool
    }
    struct Button: Encodable {
        var id, symbol: String
        var title, badge: String?
        var isEnabled: Bool
    }
    /// A part of the menu; `items` with an `id` can be chosen (`browser/menu`).
    struct Section: Encodable {
        struct Item: Encodable {
            var id: String?
            var title: String
            var detail, symbol: String?
            var isDangerous = false
        }
        var title: String?
        var items: [Item]
    }
    struct Panel: Encodable {
        var title: String
        var page: Int?
    }

    var isSingle, isPopup: Bool
    var closeTitle: String
    var tabs: [Tab]
    var page: Int?
    /// Where the page is going, or is: in full, and its host.
    var address: String?
    var host: String
    /// `secure`, `insecure`, `none` or `other`.
    var security: String
    /// The user went on with a certificate nobody vouches for.
    var isUnsafe, isWarned: Bool
    var isLoading, canGoBack, canGoForward: Bool
    var progress: Double
    var failure: Failure?
    var warning: Warning?
    var toolbar: [Button]
    var menu: [Section]
    /// The scripts of the page: what the menu's second page has.
    var scripts: [Section]?
    var running: Int
    var question: String?
    var panel: Panel?

    @MainActor
    init(_ browser: RichBrowser, _ runner: Runner, _ model: AppModel) {
        let tab = browser.active, problem = tab?.certificateProblem, manifest = browser.plugin.manifest
        (isSingle, isPopup, closeTitle) = (browser.isSingle, browser.popup != nil, runner.closeTitle)
        tabs = browser.tabs.map { Tab(id: $0.id.uuidString, title: $0.displayTitle, page: ($0.page as? WebViewPage)?.number, isActive: $0.id == browser.activeID) }
        page = tab.flatMap { $0.isHandedOver ? nil : ($0.page as? WebViewPage)?.number }
        // The warning is about where the tab was going, not the page under it.
        let url = problem?.url ?? tab?.url
        address = url?.absoluteString
        // The real host, which a page can't change.
        host = url.map { $0.host ?? $0.absoluteString } ?? (browser.isSingle ? manifest.name : L("Search or enter address"))
        security = switch url?.scheme?.lowercased() { case "https": "secure"; case "http": "insecure"; case nil: "none"; default: "other" }
        isWarned = problem != nil
        isUnsafe = problem != nil || model.certificates.isAccepted(url, pluginID: browser.plugin.id)
        (isLoading, progress) = (tab?.isLoading ?? false, tab?.progress ?? 0)
        (canGoBack, canGoForward) = (tab?.canGoBack ?? false, tab?.canGoForward ?? false)
        failure = tab?.failure.map { Failure(title: L("Couldn't open \($0.url.host ?? $0.url.absoluteString)"), message: $0.message, url: $0.url.absoluteString, canRetry: $0.canRetry) }
        warning = problem.map { problem in
            Warning(host: problem.host, explanation: problem.explanation, name: problem.name, fingerprint: Self.grouped(problem.fingerprint),
                    until: problem.validUntil.flatMap { Kotlin.ask("date", ["time": .number($0.timeIntervalSince1970)])?.stringValue },
                    refusal: problem.canProceed ? nil : problem.reason == .revoked ? L("The certificate has been revoked, so you can't continue.") : L("This site requires a secure connection, so you can't continue."),
                    hasChanged: problem.changed, canProceed: problem.canProceed)
        }
        toolbar = (manifest.screen?.browser?.toolbar ?? []).map {
            Button(id: $0.id, symbol: $0.icon ?? "puzzlepiece.extension", title: $0.title, badge: browser.badges[$0.id], isEnabled: $0.panel != nil || browser.hasOperationLogic)
        }
        question = browser.window.confirmation?.message
        panel = runner.panel.map { Panel(title: $0.item.title ?? manifest.name, page: ($0.page.page as? WebViewPage)?.number) }

        menu = []
        if !isWarned, isUnsafe {
            // The way back, as long as the certificate is accepted.
            menu.append(Section(title: L("You allowed this site's certificate, which is why it connects."), items: [.init(id: "revoke", title: L("Stop Allowing"), symbol: "xmark.shield", isDangerous: true)]))
        }
        var items: [Section.Item] = []
        if !browser.isSingle { items.append(.init(id: "new", title: L("New Tab"), symbol: "plus")) }
        items.append(.init(id: "downloads", title: L("Download List"), detail: browser.capturedCount > 0 ? L("\(count: browser.capturedCount) added") : nil, symbol: "arrow.down.circle"))
        let attaches = manifest.screen?.browser?.attach != nil
        if attaches { items.append(.init(id: "scripts", title: L("Userscripts"), symbol: "curlybraces")) }
        menu += [Section(items: items), Section(items: [.init(id: "close", title: closeTitle, symbol: "xmark")])]
        running = attaches ? Self.scriptsHere(browser).filter(browser.isOn).count : 0
        scripts = attaches ? Self.scripts(browser, model) : nil
    }

    private static func grouped(_ hex: String) -> String {
        let letters = Array(hex.uppercased())
        return stride(from: 0, to: letters.count, by: 2).map { String(letters[$0..<min($0 + 2, letters.count)]) }.joined(separator: " ")
    }

    @MainActor
    private static func scriptsHere(_ browser: RichBrowser) -> [AttachableScript] {
        _ = browser.scriptsVersion
        guard let url = browser.active?.pageURL else { return [] }
        return browser.attachableScripts.filter { $0.applies(to: url) }
    }

    /// The "Userscripts" part (`ScriptsMenu` in App/UI/BrowserMenus.swift).
    @MainActor
    private static func scripts(_ browser: RichBrowser, _ model: AppModel) -> [Section] {
        let all = browser.attachableScripts, here = scriptsHere(browser)
        func isOnDemand(_ script: AttachableScript) -> Bool { script.plugin.manifest.attachedScripts.contains { $0.runAt == "menu" } }
        var out: [Section] = []
        if here.isEmpty {
            out.append(Section(items: [.init(title: all.isEmpty ? L("No scripts that this browser accepts are installed") : L("No scripts for this page"))]))
        } else {
            out.append(Section(title: L("Scripts for This Page"), items: here.map { script in
                let note = script.revoked ? model.markets.revocationMessage(script.plugin) : nil
                return .init(id: "script/" + script.id, title: script.plugin.manifest.name,
                             detail: note ?? (isOnDemand(script) ? L("Once checked, you can run it from this menu") : script.mode == .auto ? L("Loads automatically") : L("Loads when checked")),
                             symbol: browser.isOn(script) ? "checkmark.circle.fill" : "circle")
            }))
            let demanded = here.filter { browser.isOn($0) && isOnDemand($0) }
            if !demanded.isEmpty { out.append(Section(title: L("Run on This Page"), items: demanded.map { .init(id: "run/" + $0.id, title: $0.plugin.manifest.name, symbol: "play") })) }
            for script in here where browser.isOn(script) {
                let commands = model.userscripts.menuCommands(script: script.id, in: browser.active?.page)
                if !commands.isEmpty { out.append(Section(title: script.plugin.manifest.name, items: commands.map { .init(id: "command/\(script.id)\n\($0.id)", title: $0.caption, detail: $0.title) })) }
            }
        }
        if all.count > here.count { out.append(Section(items: [.init(title: L("\(count: all.count - here.count) other scripts aren't for this page"))])) }
        return out
    }
}

extension Runner {
    /// What the user does in the browser (`browser/<what>`).
    func perform(_ what: String, _ text: String, _ model: AppModel) {
        guard let browser else { return }
        let tab = browser.active
        func other() -> BrowserTab? { browser.tabs.first { $0.id.uuidString == text } }
        switch what {
        case "go": browser.go(text)
        case "back": tab?.page?.perform(.back)
        case "forward": tab?.page?.perform(.forward)
        case "reload": if tab?.isLoading == true { tab?.page?.perform(.stop) } else if let problem = tab?.certificateProblem { tab?.load(problem.url) } else { tab?.page?.perform(.reload) }
        case "leave": leaveBrowser()
        case "closePopup": if let popup = browser.popup { browser.close(popup) }
        case "open": browser.open()
        case "tab": if let other = other() { browser.activate(other) }
        case "closeTab": if let other = other() { browser.close(other) }
        case "retry": if let failure = tab?.failure { tab?.load(failure.url) }
        case "closeFailure": tab?.failure = nil
        case "warningBack": tab?.certificateProblem = nil
        case "proceed": tab?.proceedPastWarning()
        case "toolbar":
            guard let item = browser.plugin.manifest.screen?.browser?.toolbar?.first(where: { $0.id == text }) else { return }
            // A panel opens; a button without one is the operation logic's (`toolbar` event).
            if item.panel != nil { browser.window.panel = item } else { browser.pressed(item) }
        case "closePanel": browser.window.panel = nil
        case "answer": browser.window.confirmation?.answer(text == "yes")
        case "menu": choose(text, browser, model)
        default: Kotlin.log("unknown command: browser/\(what)", error: true)
        }
    }

    private func choose(_ id: String, _ browser: RichBrowser, _ model: AppModel) {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init), rest = parts.count > 1 ? parts[1] : ""
        func script(_ id: String) -> AttachableScript? { browser.attachableScripts.first { $0.id == id } }
        switch parts.first {
        case "revoke":
            guard let url = browser.active?.url else { return }
            model.certificates.revoke(url, pluginID: browser.plugin.id)
            model.webProxy.dropConnections(to: url)
            browser.active?.load(url)
        case "new": browser.open()
        case "downloads": shell.exitPlugin(showDownloads: true)
        case "close": leaveBrowser()
        case "script": if let script = script(rest) { browser.setScript(script, on: !browser.isOn(script)) }
        case "run": if let script = script(rest) { browser.runMenuScript(script) }
        case "command":
            let names = rest.components(separatedBy: "\n")
            if names.count == 2, let command = model.userscripts.menuCommands(script: names[0], in: browser.active?.page).first(where: { "\($0.id)" == names[1] }) { model.userscripts.run(command) }
        default: break
        }
    }
}
