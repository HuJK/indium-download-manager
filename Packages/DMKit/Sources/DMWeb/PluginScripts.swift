import DMCore
import DMRuntime
import Foundation

/// `host.post(data)` in a plugin's scripts, in its browser and in the pages its programs open alike.
@MainActor
public enum HostPost {
    public typealias Receiver = @MainActor (_ page: any BrowserPage, _ data: JSHostValue, _ url: URL?, _ mainFrame: Bool) -> Void

    private static let name = "indiumHost"

    /// Once for a page and the windows it opens; the script goes with the other scripts.
    public static func listen(on content: any WebContent, in world: WebWorld, _ receive: @escaping Receiver) {
        content.listen(name, in: world) { page, message in
            guard let text = message.body as? String, text.utf8.count <= 4 << 20 else { return }
            receive(page, (try? JSHostValue.parse(text)) ?? .null, message.frame.url, message.frame.isMain)
        }
    }

    /// Defines `host.post` in the scripts' world (left alone if the page has a `host` of its own).
    public static func script(in world: WebWorld) -> WebScript {
        WebScript("""
        (() => {
          if ('host' in window) return;
          const post = (data) => {
            const text = JSON.stringify(data === undefined ? null : data);
            if (text.length > 1048576) throw new RangeError('host.post: at most 1 MB');
            window.webkit.messageHandlers.\(name).postMessage(text);
          };
          Object.defineProperty(window, 'host', { value: Object.freeze({ post }), configurable: false });
        })();
        """, in: world)
    }
}
