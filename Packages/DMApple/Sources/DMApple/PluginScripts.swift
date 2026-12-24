import DMCore
import DMRuntime
import Foundation
import WebKit

// What a plugin's scripts have in a web page, in its browser and in the pages its programs open alike.

extension WKContentWorld {
    /// The world a plugin's scripts run in: their own (the default), or the page's (`web.script: "page"`). Every
    /// plugin has its own, so that two of them cannot reach each other.
    public static func plugin(_ id: String, _ web: WebPermissions?) -> WKContentWorld {
        web?.script == "page" ? .page : .world(name: "indium:" + id)
    }
}

extension WKWebView {
    /// Runs a function's body, which sees `arg`, and returns what it came to.
    public func evaluate(_ body: String, arg: JSHostValue, in world: WKContentWorld) async throws -> JSHostValue {
        let arg = try JSONSerialization.jsonObject(with: Data(arg.jsonString.utf8), options: .fragmentsAllowed)
        do {
            return JSHostValue(any: try await callAsyncJavaScript(body, arguments: ["arg": arg], in: nil, contentWorld: world)) ?? .null
        } catch {
            throw JSHostError("Error", PluginWebPage.message(of: error))
        }
    }
}

/// `host.post(data)` in a plugin's scripts.
@MainActor
public final class HostPost: NSObject, WKScriptMessageHandler {
    public typealias Receiver = @MainActor (_ webView: WKWebView?, _ data: JSHostValue, _ url: URL?, _ mainFrame: Bool) -> Void

    private static let name = "indiumHost"
    private let receive: Receiver

    private init(_ receive: @escaping Receiver) { self.receive = receive }

    /// Once for a controller; the script goes with the other user scripts.
    public static func listen(on controller: WKUserContentController, in world: WKContentWorld, _ receive: @escaping Receiver) {
        controller.add(HostPost(receive), contentWorld: world, name: name)
    }

    /// Defines `host.post` in the scripts' world (left alone if the page has a `host` of its own).
    public static func script(in world: WKContentWorld) -> WKUserScript {
        WKUserScript(source: """
        (() => {
          if ('host' in window) return;
          const post = (data) => {
            const text = JSON.stringify(data === undefined ? null : data);
            if (text.length > 1048576) throw new RangeError('host.post: at most 1 MB');
            window.webkit.messageHandlers.\(name).postMessage(text);
          };
          Object.defineProperty(window, 'host', { value: Object.freeze({ post }), configurable: false });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }

    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, text.utf8.count <= 4 << 20 else { return }
        receive(message.webView, (try? JSHostValue.parse(text)) ?? .null, message.frameInfo.request.url, message.frameInfo.isMainFrame)
    }
}
