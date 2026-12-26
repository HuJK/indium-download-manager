import DMCore
import DMRuntime
import DMWeb
import Foundation

/// A page of a plug-in's own (`ext://`). The plug-in's program is there as long as the page is.
@MainActor
final class PluginPage: BrowserPageDelegate {
    let page: any BrowserPage
    private let hold: InterfaceHold?
    private weak var proxy: WebProxyService?

    /// - Parameters:
    ///   - entry: nil: the main page.
    ///   - question: the page asks the user this (`indium.prompt.page`): it has `indiumPrompt`.
    init(_ plugin: InstalledPlugin, model: AppModel, entry: String? = nil, question: ProgramQuestion? = nil) {
        let service: PluginService = model.pluginService
        hold = service.operationHost.hold(plugin)
        proxy = model.webProxy
        var options = BrowserPageOptions(server: PluginPageServer(root: plugin.directory, allPaths: plugin.manifest.servesPagesFromRuntime) { await service.request(plugin, $0) })
        #if DEBUG
        options.isInspectable = true
        #endif
        page = model.web.makePage(model.webProfile(for: plugin.id), options)
        page.delegate = self
        if let question { Self.answers(question, on: page.content) }
        let entry = entry ?? plugin.manifest.mainPage?.entry ?? "index.html"
        if let url = URL(string: "\(PluginPageServer.scheme)://\(PluginPageServer.host(for: plugin.id))/\(entry)") { page.load(url) }
    }

    func close() {
        page.close()
        hold?.end()
    }

    /// Plugin pages may only navigate within their own ext:// origin.
    func page(_ page: any BrowserPage, decide navigation: WebNavigation) async -> WebNavigationAnswer {
        let url = navigation.request.url
        return url?.scheme?.lowercased() == PluginPageServer.scheme || url?.absoluteString == "about:blank" ? .allow : .cancel
    }

    /// Pages behind the local proxy see its own leaf for each host (plan section 10).
    func page(_ page: any BrowserPage, trusts certificate: WebCertificate) -> Bool? { proxy?.trusts(certificate) }

    /// `indiumPrompt` in a page that asks the user something: `params`, `done(value)`, `cancel()`.
    private static func answers(_ question: ProgramQuestion, on content: any WebContent) {
        let name = "indiumPrompt"
        content.listen(name, in: .page) { [weak question] _, message in
            guard let text = message.body as? String, text.utf8.count <= 4 << 20,
                  let answer = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return }
            question?.answer(answer["value"])
        }
        let params = (try? JSONEncoder().encode(question.prompt.params ?? .null)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        content.addScript(WebScript("""
        (() => {
          const post = (text) => window.webkit.messageHandlers.\(name).postMessage(text);
          Object.defineProperty(window, 'indiumPrompt', { value: Object.freeze({
            params: \(params),
            done: (value) => post(JSON.stringify({ value: value === undefined ? null : value })),
            cancel: () => post('null'),
          }) });
        })();
        """, mainFrameOnly: true, in: .page))
    }
}
