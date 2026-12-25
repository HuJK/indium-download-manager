import DMApple
import DMCore
import DMRuntime
import Foundation
import WebKit

/// Hears of the videos on a browser's pages (`FullscreenScript.js`): which one is about to go full screen, and what
/// plays. Asks the plug-in about the first (`fullscreen`), and lets the video go on when no task was made of it.
@MainActor
final class FullscreenHook: NSObject, WKScriptMessageHandler {
    /// The handler's name and the page global the answers go through; random, so pages cannot look for it.
    private let name = "indium" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private weak var browser: RichBrowser?
    /// By web view and frame: the addresses that play now.
    private var playing: [ObjectIdentifier: [String: [URL]]] = [:]
    /// The web views whose question is still open.
    private var asking: Set<ObjectIdentifier> = []

    init(_ browser: RichBrowser) { self.browser = browser }

    /// Once for a controller; the script goes with the other user scripts, after the one for media sources.
    func listen(on controller: WKUserContentController) { controller.add(self, contentWorld: .page, name: name) }

    /// `asks`: before a video goes full screen. Otherwise the script only tells what plays.
    func script(asks: Bool, media: String) -> WKUserScript {
        let source = Self.text.replacingOccurrences(of: "__NAME__", with: name).replacingOccurrences(of: "__MEDIA__", with: media)
            .replacingOccurrences(of: "__ASKS__", with: "\(asks)")
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    private static let text: String = Bundle.main.url(forResource: "FullscreenScript", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    func playing(in webView: WKWebView) -> [URL] { playing[ObjectIdentifier(webView)]?.values.flatMap { $0 } ?? [] }

    /// Another page in the tab, or none any more.
    func pageChanged(_ webView: WKWebView) { playing[ObjectIdentifier(webView)] = nil }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let webView = message.webView, let body = message.body as? [String: Any] else { return }
            let frame = message.frameInfo
            switch body["k"] as? String {
            case "playing":
                guard let key = body["f"] as? String, key.count < 60, let urls = body["urls"] as? [String] else { return }
                var frames = playing[ObjectIdentifier(webView)] ?? [:]
                guard frames[key] != nil || frames.count < 50 else { return }
                frames[key] = urls.prefix(20).compactMap { URL(string: $0) }
                playing[ObjectIdentifier(webView)] = frames
            case "ask":
                guard let id = body["q"] as? String, id.count < 100, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ":") }) else { return }
                Task {
                    let isMade = await ask(body, webView, frame)
                    call("answer('\(id)', \(isMade))", webView, frame)
                }
            default: break
            }
        }
    }

    private func call(_ code: String, _ webView: WKWebView, _ frame: WKFrameInfo) {
        webView.evaluateJavaScript("window['\(name)']?.\(code)", in: frame, in: .page) { _ in }
    }

    private static func seconds(_ value: Any?) -> Double? { (value as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }

    /// Whether there is a task of it now.
    private func ask(_ body: [String: Any], _ webView: WKWebView, _ frame: WKFrameInfo) async -> Bool {
        let key = ObjectIdentifier(webView)
        guard let browser, let tab = browser.tab(of: webView), tab.program == nil, !tab.isHandedOver, !asking.contains(key) else { return false }
        asking.insert(key)
        defer { asking.remove(key) }
        let duration = Self.seconds(body["d"]), position = Self.seconds(body["t"]), title = body["title"] as? String
        if let id = body["s"] as? String {
            guard let handle = browser.mediaSources.watched(id, in: webView, title: title, duration: duration, position: position) else { return false }
            return await browser.offer(PluginRequestRef(request: handle.request, name: MediaSourceHandle.file(handle.title), engine: handle.engine.id,
                                                        handle: handle, reissue: false),
                                       media: "mse", title: handle.title, duration: duration, position: position, from: tab)
        }
        guard let text = body["src"] as? String, let url = URL(string: text) else { return false }
        let type = body["type"] as? String
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            // The page's own file: WebKit downloads it once the task is there.
            let held = HeldResponse.made(by: url, method: "GET")
            Task {
                guard case .taken(let task, _) = await held.wait() else { return }
                browser.pageDownloads.append((tab.id, url, task))
                let name = browser.model?.store.task(task)?.entries.first?.name ?? "video"
                guard let quoted = try? JSONEncoder().encode([text, name]) else { return }
                call("save(...\(String(decoding: quoted, as: UTF8.self)))", webView, frame)
            }
            let isMade = await browser.offer(PluginRequestRef(request: held.request, handle: held, reissue: false), media: "video", type: type,
                                             title: title, duration: duration, position: position, from: tab)
            if !isMade { held.release() }
            return isMade
        }
        let found = browser.found(url, in: tab)
        return await browser.offer(browser.request(for: url, found: found, in: tab), media: found?.media ?? RichBrowser.media(url, type: nil) ?? "video",
                                   url: found?.url ?? url, type: found?.type, size: found?.size, title: title, duration: duration, position: position, from: tab)
    }
}
