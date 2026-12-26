import DMRuntime
import DMWeb
import Foundation

/// The scripts of a page and of the windows it opens, and who listens to them.
@MainActor
final class WebView2Content: WebContent {
    typealias Reply = @MainActor (Any?, String?) -> Void
    private enum Hearer {
        case listens(@MainActor (any BrowserPage, WebMessage) -> Void)
        case answers(@MainActor (any BrowserPage, WebMessage, @escaping Reply) -> Void)
    }

    private(set) var scripts: [WebScript] = []
    /// By world and name.
    private var hearers: [WebWorld: [String: Hearer]] = [:]
    /// Those that anybody ever listened in: a page that is open may still talk there.
    private var heard: Set<WebWorld> = []
    private var pages: [() -> WebView2Page?] = []

    func add(_ page: WebView2Page) {
        pages.removeAll { $0() == nil }
        pages.append { [weak page] in page }
    }
    private func tell(_ what: (WebView2Page) -> Void) { pages.compactMap { $0() }.forEach(what) }

    func setScripts(_ scripts: [WebScript]) {
        self.scripts = scripts
        tell { $0.scriptsChanged() }
    }
    func addScript(_ script: WebScript) {
        scripts.append(script)
        tell { $0.scriptsChanged() }
    }

    private func add(_ name: String, _ world: WebWorld, _ hearer: Hearer) {
        guard hearers[world]?[name] == nil else { return }
        hearers[world, default: [:]][name] = hearer
        heard.insert(world)
        tell { $0.listenersChanged(in: world) }
    }
    func listen(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage) -> Void) { add(name, world, .listens(hear)) }
    func answer(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void) {
        add(name, world, .answers(hear))
    }
    func silence() { hearers = [:] }

    /// All that have scripts or listeners; the page's comes first.
    var worlds: [WebWorld] {
        let all = Set(scripts.map(\.world)).union(heard)
        return (all.contains(.page) ? [.page] : []) + all.filter { $0 != .page }.sorted { $0.name! < $1.name! }
    }
    func isHeard(in world: WebWorld) -> Bool { heard.contains(world) }

    /// Something a script posted.
    func heard(_ name: String, in world: WebWorld, _ body: JSHostValue, from page: any BrowserPage, _ frame: PageFrame, reply: @escaping @MainActor (_ json: String?, _ error: String) -> Void) {
        let message = WebMessage(body: body.body, frame: frame)
        switch hearers[world]?[name] {
        case .listens(let hear)?:
            hear(page, message)
            reply("null", "")
        case .answers(let hear)?:
            hear(page, message) { value, error in
                if let error { return reply(nil, error) }
                if let value = JSHostValue(any: value) { reply(value.jsonString, "") } else { reply(nil, "the answer is no JSON") }
            }
        case nil: reply(nil, "nobody listens")
        }
    }

    // MARK: As a document gets them

    /// The name of what the app's own script keeps in a world: another one at each start.
    static let key = "i" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()

    /// The first script of a document in a world: `window.webkit.messageHandlers`, as WebKit has it. What is posted before the app has made
    /// its channel to the document waits here. It says whether the document did not have it yet.
    func agent(in world: WebWorld) -> String {
        let names = JSHostValue.array((hearers[world] ?? [:]).keys.sorted().map { .string($0) })
        return """
        ((key, names) => {
          let kit = globalThis[key];
          const isNew = !kit;
          if (isNew) {
            const early = [], waiting = new Map(), handlers = {}, text = JSON.stringify;
            let send, last = 0;
            const say = (message) => { const json = text(message); if (send) send(json); else early.push(json); };
            kit = {
              open(channel) {
                send = globalThis[channel];
                delete globalThis[channel];
                for (const json of early.splice(0)) send(json);
              },
              answer(number, value, error) {
                const [resolve, reject] = waiting.get(number) ?? [];
                waiting.delete(number);
                if (error === null) resolve?.(value); else reject?.(new Error(error));
              },
              hear(names) {
                for (const name of names) {
                  handlers[name] ??= Object.freeze({ postMessage: (body) => {
                    const answer = new Promise((resolve, reject) => {
                      waiting.set(++last, [resolve, reject]);
                      say({ to: name, body: body === undefined ? null : body, number: last, at: location.href, origin: self.origin });
                    });
                    answer.catch(() => {}); // Most do not wait for it.
                    return answer;
                  } });
                }
                if (names.length && !('webkit' in globalThis)) {
                  Object.defineProperty(globalThis, 'webkit', { value: { messageHandlers: handlers }, configurable: true, writable: true });
                }
              },
            };
            Object.defineProperty(globalThis, key, { value: kit, configurable: true });
          }
          kit.hear(names);
          return isNew;
        })(\(JSHostValue.string(Self.key).jsonString), \(names.jsonString));
        """
    }

    /// Whether a world needs that script at all: the page's own is left as it is as long as nobody listens there.
    func needsAgent(in world: WebWorld) -> Bool { world != .page || isHeard(in: .page) }

    /// A script as every new document runs it.
    func source(_ script: WebScript) -> String {
        var source = script.source
        if script.atEnd {
            source = "((run) => { document.readyState === 'loading' ? document.addEventListener('DOMContentLoaded', run, { once: true }) : run(); })(() => {\n\(source)\n});"
        }
        return script.mainFrameOnly ? "if (window === window.top) {\n\(source)\n}" : source
    }
}

extension JSHostValue {
    /// As a message's body has it (`WebMessage.body`).
    fileprivate var body: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.body)
        case .object(let values): values.mapValues(\.body)
        }
    }
}
