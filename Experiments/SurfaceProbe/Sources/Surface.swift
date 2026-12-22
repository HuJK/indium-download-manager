import UIKit
import WebKit

// What the app's tracker script (in its own content world) reports about the UI page.
struct SurfaceReport {
    struct Item {
        let name: String
        let x, y, w, h: Double
        let hidden: Bool
    }
    let seq: Int
    let t: Double
    let reason: String
    let items: [Item]
    let iw, ih, sx, sy: Double
    let vvx, vvy, vvw, vvh, vvpl, vvpt: Double

    // Where the layout viewport sits in the document.
    var layoutX: Double { vvpl - vvx }
    var layoutY: Double { vvpt - vvy }
    var main: Item? { items.first { $0.name == "main" } }

    init?(_ body: [String: Any]) {
        func d(_ m: [String: Any], _ k: String) -> Double { (m[k] as? NSNumber)?.doubleValue ?? 0 }
        guard let list = body["surfaces"] as? [[String: Any]] else { return nil }
        seq = (body["seq"] as? NSNumber)?.intValue ?? 0
        t = d(body, "t")
        reason = body["reason"] as? String ?? ""
        items = list.map {
            Item(name: $0["name"] as? String ?? "", x: d($0, "x"), y: d($0, "y"), w: d($0, "w"), h: d($0, "h"),
                 hidden: ($0["hidden"] as? Bool) ?? false)
        }
        iw = d(body, "iw"); ih = d(body, "ih"); sx = d(body, "sx"); sy = d(body, "sy")
        let vv = body["vv"] as? [String: Any] ?? [:]
        vvx = d(vv, "x"); vvy = d(vv, "y"); vvw = d(vv, "w"); vvh = d(vv, "h"); vvpl = d(vv, "pl"); vvpt = d(vv, "pt")
    }

    var dict: [String: Any] {
        var m: [String: Any] = ["seq": seq, "t": t, "reason": reason, "iw": iw, "ih": ih, "sx": sx, "sy": sy,
                                "vv": ["x": vvx, "y": vvy, "w": vvw, "h": vvh, "pl": vvpl, "pt": vvpt]]
        if let s = main { m["main"] = ["x": s.x, "y": s.y, "w": s.w, "h": s.h, "hidden": s.hidden] }
        return m
    }
}

// The native thin strip on top of the sub-browser: real host and a lock. Plugins cannot remove it.
final class DomainStrip: UIView {
    static let height: CGFloat = 16
    private let label = UILabel()
    private let progress = UIView()
    private var fraction: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.93, alpha: 1)
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = UIColor(white: 0.25, alpha: 1)
        label.textAlignment = .center
        addSubview(label)
        progress.backgroundColor = .systemBlue
        addSubview(progress)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(url: URL?) {
        let text = NSMutableAttributedString()
        let secure = url?.scheme == "https"
        if let image = UIImage(systemName: secure ? "lock.fill" : "exclamationmark.triangle.fill") {
            let a = NSTextAttachment(image: image.withTintColor(secure ? .darkGray : .systemOrange))
            a.bounds = CGRect(x: 0, y: -1, width: 8, height: 9)
            text.append(NSAttributedString(attachment: a))
            text.append(NSAttributedString(string: " "))
        }
        var host = url?.host ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if let scheme = url?.scheme, scheme != "https", scheme != "http" { host = "\(scheme)://\(host)" }
        text.append(NSAttributedString(string: host.isEmpty ? "—" : host))
        label.attributedText = text
    }

    func set(progress value: Double, loading: Bool) {
        fraction = loading ? value : 0
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
        progress.frame = CGRect(x: 0, y: bounds.height - 1.5, width: bounds.width * fraction, height: 1.5)
    }
}

// The native view the app puts over <web-surface>. Holds the strip and the page that is shown.
final class SurfaceContainer: UIView {
    let strip = DomainStrip()
    var showsStrip = true { didSet { strip.isHidden = !showsStrip; setNeedsLayout() } }
    private(set) var page: Tab?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .white
        clipsToBounds = true
        addSubview(strip)
    }
    required init?(coder: NSCoder) { fatalError() }

    var pageFrame: CGRect {
        let top = showsStrip ? DomainStrip.height : 0
        return CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    func setPage(_ tab: Tab?) {
        if let old = page, old.webView.superview === self { old.webView.removeFromSuperview() }
        page = tab
        if let tab {
            tab.webView.frame = pageFrame
            insertSubview(tab.webView, belowSubview: strip)
            strip.set(url: tab.webView.url)
            strip.set(progress: tab.webView.estimatedProgress, loading: tab.webView.isLoading)
        } else {
            strip.set(url: nil)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        strip.frame = CGRect(x: 0, y: 0, width: bounds.width, height: DomainStrip.height)
        page?.webView.frame = pageFrame
    }
}

@MainActor
final class Tab: NSObject {
    let id: Int
    let webView: WKWebView
    var opener: Int?
    var kvo: [NSKeyValueObservation] = []
    var favicon: Data?
    var faviconURL: String?
    var faviconVersion = 0
    var thumb: Data?
    var thumbVersion = 0
    // Scroll direction tracking.
    var lastY: CGFloat = 0
    var accum: CGFloat = 0
    var dir = "top"
    var scrollKVO = 0
    var rawSign = 0
    var rawFlips = 0
    var dirEvents = 0
    var kvoCounts: [String: Int] = [:]

    init(id: Int, webView: WKWebView) {
        self.id = id
        self.webView = webView
    }

    var state: [String: Any] {
        ["id": id, "url": webView.url?.absoluteString ?? "", "title": webView.title ?? "",
         "progress": webView.estimatedProgress, "loading": webView.isLoading,
         "canGoBack": webView.canGoBack, "canGoForward": webView.canGoForward,
         "favicon": favicon != nil ? "/api/favicon/\(id)?v=\(faviconVersion)" : "",
         "opener": opener ?? -1]
    }
}

// Stand-in for the operation logic (QuickJS in the real design): a JS engine on its own thread.
// Requests from the UI and events to the UI pass through it once.
final class LogicHop: @unchecked Sendable {
    private let queue = DispatchQueue(label: "logic")
    private var context: JSContextBox?

    init() {
        queue.sync { context = JSContextBox() }
    }

    func pass(_ json: String, _ done: @escaping @MainActor (String) -> Void) {
        queue.async {
            let out = self.context?.handle(json) ?? json
            DispatchQueue.main.async { MainActor.assumeIsolated { done(out) } }
        }
    }
}
