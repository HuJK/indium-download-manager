import DMCore
import DMRuntime
#if os(Linux)
import DMWebKitGTK
#elseif HAS_WEB
import DMWebView2
#endif
import DMWeb
import Foundation
import Observation

// The windows of the plug-ins that run, as the Mac has them (App/Mac/PluginWindow.swift): a plug-in's own page, its browser, or both.

/// What belongs to an open window of a plug-in and is not the shell's.
@MainActor @Observable
final class PluginPages {
    let window: PluginWindow
    /// Its own page; nil: it has none, or it is not made yet.
    private(set) var page: PluginPage?
    /// The page of the button that is pressed in the toolbar.
    private(set) var panel: (item: PluginToolbarItem, page: PluginPage)?
    /// How often it was asked to come to the front.
    var calls = 0
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private var presented = 0

    init(_ window: PluginWindow, _ model: AppModel) {
        (self.window, self.model) = (window, model)
        guard let plugin = model.plugins.plugin(window.pluginID) else { return }
        if Self.hasPage(plugin) { page = PluginPage(plugin, model: model) }
        guard plugin.manifest.showsWebsites else { return }
        let browser = model.browser(for: plugin)
        presented = browser.window.presentRequests
        browser.window.isPresented = true
        if browser.tabs.isEmpty { browser.open() } else { browser.active?.wake() }
    }

    static func hasPage(_ plugin: InstalledPlugin) -> Bool { plugin.manifest.mainPage != nil && plugin.manifest.website == nil }

    var plugin: InstalledPlugin? { model.plugins.plugin(window.pluginID) }
    var browser: RichBrowser? { plugin.flatMap { $0.manifest.showsWebsites ? model.browser(for: $0) : nil } }

    /// Before the window is drawn: what the plug-in opened meanwhile.
    func settle() {
        guard let browser else { return }
        // `indium.browser.present()`: the browser comes to the front.
        if browser.window.presentRequests != presented {
            presented = browser.window.presentRequests
            if !window.showsBrowser { window.showsBrowser = true }
        }
        if browser.window.panel?.id != panel?.item.id {
            panel?.page.close()
            panel = browser.window.panel.map { ($0, PluginPage(browser.plugin, model: model, entry: $0.panel ?? "index.html")) }
        }
    }

    func close() {
        page?.close()
        panel?.page.close()
        guard let browser else { return }
        browser.window.isPresented = false
        // The tabs stay for the next time, but nobody wants to hear them.
        for tab in browser.tabs { tab.page?.pausePlayback() }
    }
}

extension BrowserPage {
    /// What the screens get its view by (`Core.view` in Kotlin); nil: there is none on this system.
    var viewID: String? {
        #if os(Linux)
        (self as? WebKitGTKPage)?.id
        #elseif HAS_WEB
        (self as? WebView2Page)?.id
        #else
        nil
        #endif
    }
}

struct PluginWindowScreen: Encodable {
    /// The plug-in's.
    var id, title: String
    var calls: Int
    /// The view of its own page.
    var page: String?
    var browser: BrowserScreen?
    /// With both: which one is in front, and what they are called.
    var showsBrowser: Bool
    var names: [String]?
    var banner: String?
    var bannerTappable: Bool

    @MainActor
    init?(_ pages: PluginPages, _ model: AppModel) {
        guard let plugin = pages.plugin else { return nil }
        (id, title, calls) = (plugin.id, plugin.manifest.name, pages.calls)
        page = pages.page?.page.viewID
        browser = pages.browser.map { BrowserScreen($0, panel: pages.panel?.page.page.viewID, model) }
        showsBrowser = pages.page == nil || pages.window.showsBrowser
        if pages.page != nil, browser != nil { names = [title, plugin.manifest.screen?.browser?.title ?? L("Browser")] }
        let overlay = pages.window.overlay
        (banner, bannerTappable) = (overlay.banner, overlay.bannerTappable)
    }
}

struct BrowserScreen: Encodable {
    struct Tab: Encodable { var id, title: String }
    struct Tool: Encodable {
        var id, symbol, title: String
        var badge: String?
        var enabled, isOn: Bool
    }
    struct Script: Encodable {
        var id, name: String
        var isOn: Bool
    }
    struct Failure: Encodable {
        var host, message: String
        var canRetry: Bool
    }
    /// A certificate the computer does not trust.
    struct Warning: Encodable {
        var host, explanation, fingerprint: String
        var facts: [Fact]
        var changed, canProceed, isRevoked: Bool
    }
    var tabs: [Tab]
    var active: String?
    /// It shows one website: no addresses, no tabs.
    var isSingle, isPopup: Bool
    /// The view of the tab in front.
    var view: String?
    var host: String?
    var address: String
    /// `secure`, `plain`, `unsafe` (the user accepted its certificate), `other`, or `none`.
    var security: String
    /// While it loads.
    var progress: Double?
    var canGoBack, canGoForward: Bool
    var tools: [Tool]
    /// The view beside the page, and what it is called.
    var panel, panelTitle: String?
    /// Nil: it runs none.
    var scripts: [Script]?
    var hasScripts: Bool
    var failure: Failure?
    var warning: Warning?

    @MainActor
    init(_ browser: RichBrowser, panel: String?, _ model: AppModel) {
        let tab = browser.active, problem = tab?.certificateProblem
        tabs = browser.tabs.map { Tab(id: $0.id.uuidString, title: $0.displayTitle) }
        active = tab?.id.uuidString
        (isSingle, isPopup) = (browser.isSingle, browser.popup != nil)
        view = tab.flatMap { $0.isHandedOver ? nil : $0.page?.viewID }
        // The warning is about where the tab was going, not the page under it.
        let url = problem?.url ?? tab?.url
        host = url.map { $0.host ?? $0.absoluteString }
        address = url?.absoluteString ?? ""
        let isUnsafe = problem != nil || model.certificates.isAccepted(url, pluginID: browser.plugin.id)
        security = switch url?.scheme?.lowercased() {
        case _ where isUnsafe: "unsafe"
        case "https": "secure"
        case "http": "plain"
        case nil: "none"
        default: "other"
        }
        progress = tab?.isLoading == true ? tab?.progress : nil
        (canGoBack, canGoForward) = (tab?.canGoBack == true, tab?.canGoForward == true)
        let screen = browser.plugin.manifest.screen?.browser
        tools = (screen?.toolbar ?? []).map {
            Tool(id: $0.id, symbol: $0.icon ?? "puzzlepiece.extension", title: $0.title ?? $0.id, badge: browser.badges[$0.id], enabled: $0.panel != nil || browser.hasOperationLogic, isOn: browser.window.panel?.id == $0.id)
        }
        self.panel = panel
        panelTitle = browser.window.panel.map { $0.title ?? browser.plugin.manifest.name }
        _ = browser.scriptsVersion
        let all = screen?.attach != nil ? browser.attachableScripts : []
        scripts = screen?.attach == nil ? nil : tab?.pageURL.map { url in all.filter { $0.applies(to: url) }.map { Script(id: $0.id, name: $0.plugin.manifest.name, isOn: browser.isOn($0)) } } ?? []
        hasScripts = !all.isEmpty
        failure = tab?.failure.map { Failure(host: $0.url.host ?? "", message: $0.message, canRetry: $0.canRetry) }
        warning = problem.map {
            let letters = Array($0.fingerprint.uppercased())
            var facts = [Fact(L("Certificate Name"), $0.name)]
            if let date = $0.validUntil { facts.append(Fact(L("Valid Until"), date.shown(.numeric, .omitted))) }
            return Warning(host: $0.host, explanation: $0.explanation, fingerprint: stride(from: 0, to: letters.count, by: 2).map { String(letters[$0..<min($0 + 2, letters.count)]) }.joined(separator: " "),
                           facts: facts, changed: $0.changed, canProceed: $0.canProceed, isRevoked: $0.reason == .revoked)
        }
    }
}

// MARK: Views, on the screens' thread, which is also the engine's

/// A page's view, for a place in a window; null: the page is gone, or there are no views here.
@_cdecl("indium_view")
func view(_ page: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    #if os(Linux)
    WebKitGTKPage.view(of: String(cString: page))
    #elseif HAS_WEB
    WebView2Page.view(of: String(cString: page))
    #else
    nil
    #endif
}

/// Something of the screens lies over a view: over all of it, or in places (x, y, width, height and radius of each). (On Windows the
/// screens' library draws over the views by itself.)
@_cdecl("indium_view_cover")
func viewCover(_ page: UnsafePointer<CChar>, _ whole: Bool, _ holes: UnsafePointer<Float>?, _ count: Int32) {
    #if os(Linux)
    WebKitGTKPage.cover(String(cString: page), whole: whole, holes: UnsafeBufferPointer(start: holes, count: Int(count)))
    #endif
}

/// Keys are for a view, or for what the screens have in its window.
@_cdecl("indium_view_keys")
func viewKeys(_ page: UnsafePointer<CChar>, _ on: Bool) {
    #if os(Linux)
    WebKitGTKPage.keys(String(cString: page), on)
    #elseif HAS_WEB
    WebView2Page.keys(String(cString: page), on)
    #endif
}

/// What a view shows now, as a picture's file, to `free`.
@_cdecl("indium_view_still")
func viewStill(_ page: UnsafePointer<CChar>, _ size: UnsafeMutablePointer<Int>) -> UnsafeMutableRawPointer? {
    #if os(Linux)
    WebKitGTKPage.still(of: String(cString: page), &size.pointee)
    #else
    nil
    #endif
}

/// Its place is gone.
@_cdecl("indium_view_left")
func viewLeft(_ page: UnsafePointer<CChar>) {
    #if os(Linux)
    WebKitGTKPage.leave(String(cString: page))
    #elseif HAS_WEB
    WebView2Page.leave(String(cString: page))
    #endif
}

#if HAS_WEB && os(Windows)
/// What a page would like the mouse to look like, for the screens: theirs is the window that the mouse is over.
@MainActor @Observable
final class Pointer {
    static let shared = Pointer()
    private(set) var page = ""
    private(set) var shape = ""

    func begin() {
        WebView2Page.pointerChanged = { [unowned self] page, shape in
            // IDC_IBEAM, IDC_CROSS, IDC_HAND
            (self.page, self.shape) = (page, [32513: "text", 32515: "crosshair", 32649: "hand"][shape] ?? "")
        }
        // Who types on a page is not heard by the window around it.
        WebView2Page.keyPressed = { page, key in
            guard let browser = Bridge.shared.windows.plugins.compactMap(\.browser).first(where: { $0.active?.page?.viewID == page }), !browser.isSingle, let active = browser.active else { return }
            switch key {
            case "newTab": browser.open()
            case "closeTab": browser.close(active)
            default:
                guard let index = browser.tabs.firstIndex(where: { $0.id == active.id }), browser.tabs.count > 1 else { return }
                browser.activate(browser.tabs[(index + (key == "tabBefore" ? browser.tabs.count - 1 : 1)) % browser.tabs.count])
            }
        }
    }
}

struct PointerScreen: Encodable {
    var page, shape: String
    @MainActor init(_ pointer: Pointer) { (page, shape) = (pointer.page, pointer.shape) }
}
#endif

#if os(Linux) || HAS_WEB
/// The page that took the keys while something of the screens had them, and how often one has: they do not hear of a press on it.
@MainActor @Observable
final class KeyTaker {
    static let shared = KeyTaker()
    private(set) var page = ""
    private(set) var count = 0

    func begin() {
        #if os(Linux)
        WebKitGTKPage.takesKeys = { [unowned self] in (page, count) = ($0, count + 1) }
        #else
        WebView2Page.takesKeys = { [unowned self] in (page, count) = ($0, count + 1) }
        #endif
    }
}

struct KeyTakerScreen: Encodable {
    var page: String
    var count: Int
    @MainActor init(_ taker: KeyTaker) { (page, count) = (taker.page, taker.count) }
}
#endif

// MARK: What the user does there

extension Bridge {
    /// - Returns: false: it is no command of a plug-in's window.
    func performInPlugin(_ name: String, _ values: [String: JSONValue]) -> Bool {
        guard let id = values["window"]?.stringValue, let pages = windows.plugins.first(where: { $0.window.pluginID == id }) else { return false }
        func text(_ key: String) -> String { values[key]?.stringValue ?? "" }
        let browser = pages.browser, tab = browser?.active
        switch name {
        case "closePlugin": windows.close(pages.window)
        case "showsBrowser": pages.window.showsBrowser = values["on"]?.boolValue == true
        case "tapBanner": pages.window.overlay.tapBanner()
        case "newTab": browser?.open()
        case "activate": if let to = browser?.tabs.first(where: { $0.id.uuidString == text("tab") }) { browser?.activate(to) }
        case "closeTab": if let gone = browser?.tabs.first(where: { $0.id.uuidString == text("tab") }) { browser?.close(gone) }
        case "closePopup": if let popup = browser?.popup { browser?.close(popup) }
        case "goTo": browser?.go(text("address"))
        case "goBack": tab?.page?.perform(.back)
        case "goForward": tab?.page?.perform(.forward)
        case "stop": tab?.page?.perform(.stop)
        case "reload": if let problem = tab?.certificateProblem { tab?.load(problem.url) } else { tab?.page?.perform(.reload) }
        case "tool":
            guard let browser, let item = browser.plugin.manifest.screen?.browser?.toolbar?.first(where: { $0.id == text("tool") }) else { break }
            // A panel opens and closes; a button without one is the operation logic's (`toolbar` event).
            if item.panel == nil { browser.pressed(item) } else { browser.window.panel = browser.window.panel?.id == item.id ? nil : item }
        case "script": if let browser, let script = browser.attachableScripts.first(where: { $0.id == text("script") }) { browser.setScript(script, on: values["on"]?.boolValue == true) }
        case "closeFailure":
            guard let tab, let failure = tab.failure else { break }
            tab.failure = nil
            if values["retry"]?.boolValue == true { tab.load(failure.url) }
        case "closeWarning": if values["go"]?.boolValue == true { tab?.proceedPastWarning() } else { tab?.certificateProblem = nil }
        case "distrust":
            guard let browser, let url = tab?.url else { break }
            model.certificates.revoke(url, pluginID: browser.plugin.id)
            model.webProxy.dropConnections(to: url)
            tab?.load(url)
        case "showDownloads": shell.showDownloads()
        default: return false
        }
        return true
    }
}
