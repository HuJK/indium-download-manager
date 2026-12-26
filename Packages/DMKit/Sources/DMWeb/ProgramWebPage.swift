import DMCore
import DMRuntime
import Foundation

/// A page a plugin's program opened (`indium.web.open`, `indium.prompt.web`): a `PluginWebPage` whose whole-page
/// navigations are held to `permissions.web.navigate`, the user's rules for the plugin and the task's, and whose
/// scripts run in the plugin's world. What it wants saved and recorded is the app's to say (`page.downloads`, `onRecord`).
@MainActor
public final class ProgramWebPage: ProgramPage {
    public let page: PluginWebPage
    public let order: ProgramPageOrder
    public let isGiven = false
    /// A subtask records it now.
    public var isMoved = false
    public var onEvent: ((ProgramPageEvent) -> Void)?
    /// `record`: puts the app's scripts in (`extraScripts`).
    public var onRecord: ((Bool) throws -> Void)?
    /// Its web process died. The page closes after this.
    public var onDied: (() -> Void)?
    /// Scripts of the app's that go before the program's, from the next document on.
    public var extraScripts: [WebScript] = [] { didSet { putScripts() } }

    private let world: WebWorld
    private var added: [WebScript] = []
    private var closedBy = "program"

    init(_ page: PluginWebPage, order: ProgramPageOrder, world: WebWorld) {
        self.page = page
        self.order = order
        self.world = world
        page.onNavigation = { [weak self] state, error in self?.onEvent?(.navigation(state, error: error)) }
        page.onDied = { [weak self] in
            self?.onDied?()
            self?.close(by: "page")
        }
        page.whenClosed { [weak self] in
            guard let self else { return }
            onEvent?(.closed(by: page.wasClosedByUser ? "user" : closedBy))
        }
        HostPost.listen(on: page.web.content, in: world) { [weak self] _, data, url, mainFrame in
            self?.onEvent?(.message(data, url: url, mainFrame: mainFrame))
        }
        putScripts()
    }

    public var id: String { page.id }
    public var url: URL? { page.web.url }
    public var title: String { page.web.title }
    public var isLoading: Bool { page.web.isLoading }

    public func navigate(_ url: URL, timeout: TimeInterval, until: PluginWebPageWaitUntil) async throws {
        try await page.goto(url, timeout: timeout, waitUntil: until)
        // The engine tells the app the title a little after the load: an answer from the page comes after it.
        _ = try? await page.web.evaluate("return null", arg: .null, in: world)
    }

    public func perform(_ action: ProgramPageAction) { page.web.perform(action) }

    public func evaluate(_ body: String, arg: JSHostValue) async throws -> JSHostValue {
        try page.checkOpen()
        return try await page.web.evaluate(body, arg: arg, in: world)
    }

    public func addScript(_ source: String, atEnd: Bool) throws {
        try page.checkOpen()
        added.append(WebScript(source, atEnd: atEnd, mainFrameOnly: true, in: world))
        putScripts()
    }

    public func record(_ on: Bool) throws {
        try page.checkOpen()
        guard let onRecord else { throw JSHostError("NotSupportedError", "pages cannot be recorded here") }
        try onRecord(on)
    }

    public func end() { close(by: "program") }

    public func close(by who: String) {
        closedBy = who
        page.close(byUser: false)
    }

    /// There is no way to take one script out.
    private func putScripts() {
        page.setScripts(extraScripts + [HostPost.script(in: world)] + added)
    }
}

extension PluginWebPages {
    /// A page for a plugin's program.
    /// - Parameters:
    ///   - data: the plugin's website data, behind the app's proxy already when it has to be.
    ///   - agentSuffix: what the plugin's browser adds to the engine's User-Agent.
    ///   - policy: the user's rules for the plugin, as they are now.
    public func open(_ order: ProgramPageOrder, profile: UUID, data: any WebProfile, agentSuffix: String?,
                     policy: @escaping @MainActor () -> NetworkPolicy) -> ProgramWebPage {
        var options = PluginWebPageOptions(headless: !order.isShown, width: 430, height: 932, userAgent: order.userAgent)
        #if DEBUG
        options.debug = true
        #endif
        let page = open(profile: profile, data, options: options, agentSuffix: agentSuffix, attach: !order.isShown) { url in
            try await order.check(url, policy())
        }
        return ProgramWebPage(page, order: order, world: .plugin(order.plugin.id, order.web))
    }
}

extension ProgramPageOrder {
    /// Whether a whole page may go there.
    public func check(_ url: URL, _ policy: NetworkPolicy) async throws {
        guard web.navigate.contains(where: { $0.matches(host: url.host ?? "") }) else {
            throw JSHostError("NotAllowedError", "\(url.host ?? url.absoluteString) is not in the plugin's permissions.web.navigate")
        }
        do {
            try await Firewall.shared.check(url, within: policy.adding(rules))
        } catch { throw JSHostError("NotAllowedError", error.localizedDescription) }
    }
}
