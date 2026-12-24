import UIKit
import WebKit

@MainActor
final class ProbeViewController: UIViewController {
    let config: ProbeConfig
    let rec = Recorder.shared
    let appWorld = WKContentWorld.world(name: "indium-app")
    var uiWebView: WKWebView!
    var uiScheme: UISchemeHandler!
    var pageScheme: PageSchemeHandler!
    let surface = SurfaceContainer()
    let bgHolder = UIView()
    var tabs: [Tab] = []
    var nextTabId = 1
    var current: Tab? { surface.page }
    let logic = LogicHop()
    let tabContent = WKUserContentController()
    let tabStore = WKWebsiteDataStore.nonPersistent()
    var pinned: [NSLayoutConstraint] = []
    var allowedOrientations: UIInterfaceOrientationMask = .allButUpsideDown
    var autoPopups = UserDefaults.standard.string(forKey: "autoPopups") == "1"

    // Measurement state.
    var lastReport: SurfaceReport?
    var reportsReceived = 0
    var hopMs: [Double] = []
    var reportLog: [[String: Any]] = []
    var recordReports = false
    var uiEventsOpened = 0
    var newWindowLog: [[String: Any]] = []
    var closeLog: [[String: Any]] = []
    var tabMessages: [[String: Any]] = []
    var emitted: [String: Int] = [:]
    var throttled = 0
    var lastProgressEmit: [Int: Double] = [:]
    var pendingProgress: Set<Int> = []
    var transitionStart: Double = 0
    var transitionEnd: Double = 0
    var keyboardLog: [[String: Any]] = []
    var onEvent: ((String, [String: Any]) -> Void)?
    lazy var hopEvents = config.hop
    var transitions: [[String: Any]] = []
    var performLog: [[String: Any]] = []
    var onPong: ((Int) -> Void)?
    let focusFix = UserDefaults.standard.string(forKey: "focusFix") == "1"
    let fadeHide = UserDefaults.standard.string(forKey: "fadeHide") == "1"
    var fading = false

    init(config: ProbeConfig) {
        self.config = config
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { allowedOrientations }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        bgHolder.frame = view.bounds
        bgHolder.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        bgHolder.isUserInteractionEnabled = false
        bgHolder.isHidden = config.background == "hidden"
        view.addSubview(bgHolder)
        let resources = Bundle.main.resourceURL!.appendingPathComponent("WebRoot")
        uiScheme = UISchemeHandler(root: resources.appendingPathComponent("ui"))
        uiScheme.vc = self
        pageScheme = PageSchemeHandler(root: resources.appendingPathComponent("pages"))
        setupUIWebView(resources)
        setupTabContent(resources)
        installSurface()
        observeKeyboard()
        var cd = config.dict
        cd["trackerSync"] = UserDefaults.standard.string(forKey: "trackerSync") ?? "1"
        cd["ovorder"] = UserDefaults.standard.string(forKey: "ovorder") ?? "hide-first"
        cd["delayHide"] = UserDefaults.standard.string(forKey: "delayHide") ?? "0"
        for k in ["fadeHide", "ovSampler", "focusFix", "closeorder"] { cd[k] = UserDefaults.standard.string(forKey: k) ?? "-" }
        rec.set("config", cd)
        rec.set("device", ["system": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                           "model": UIDevice.current.model, "screen": UIScreen.main.bounds, "scale": UIScreen.main.scale,
                           "maxFPS": UIScreen.main.maximumFramesPerSecond])
        let first = makeTab()
        first.webView.load(URLRequest(url: URL(string: "probe://a.test/home.html")!))
        show(first)
        if !config.scenario.isEmpty {
            let s = Scenarios(vc: self)
            Task { await s.run(config.scenario) }
        }
    }

    // MARK: UI region

    func setupUIWebView(_ resources: URL) {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(uiScheme, forURLScheme: "ext")
        cfg.websiteDataStore = .nonPersistent()
        let tracker = (try? String(contentsOf: resources.appendingPathComponent("app/tracker.js"), encoding: .utf8)) ?? ""
        let ucc = cfg.userContentController
        // The tracker lives in the app's own world: the plugin page never sees window.webkit.
        let sync = UserDefaults.standard.string(forKey: "trackerSync") ?? "1"
        let delayHide = UserDefaults.standard.string(forKey: "delayHide") == "1"
        ucc.addUserScript(WKUserScript(source: "window.__indiumTrackerSync = \(sync == "1"); window.__indiumDelayHide = \(delayHide);",
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true, in: appWorld))
        ucc.addUserScript(WKUserScript(source: tracker, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: appWorld))
        ucc.add(self, contentWorld: appWorld, name: "track")
        ucc.addScriptMessageHandler(self, contentWorld: appWorld, name: "app")
        let wv = WKWebView(frame: view.bounds, configuration: cfg)
        wv.isInspectable = true
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        var constraints = [wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                           wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                           wv.topAnchor.constraint(equalTo: view.topAnchor)]
        if config.keyboard == "native" {
            view.keyboardLayoutGuide.usesBottomSafeArea = false
            constraints.append(wv.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor))
        } else {
            constraints.append(wv.bottomAnchor.constraint(equalTo: view.bottomAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        uiWebView = wv
        wv.load(URLRequest(url: URL(string: "ext://browser-download/ui/index.html?\(config.uiQuery)")!))
    }

    func setupTabContent(_ resources: URL) {
        let script = (try? String(contentsOf: resources.appendingPathComponent("app/tabworld.js"), encoding: .utf8)) ?? ""
        tabContent.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: appWorld))
        tabContent.add(self, contentWorld: appWorld, name: "tab")
    }

    func installSurface() {
        surface.showsStrip = config.strip
        surface.isHidden = true
        switch config.mode {
        case "scroll":
            uiWebView.scrollView.addSubview(surface)
        case "pinned":
            view.addSubview(surface)
            surface.translatesAutoresizingMaskIntoConstraints = false
            pinned = [surface.topAnchor.constraint(equalTo: uiWebView.topAnchor),
                      surface.leadingAnchor.constraint(equalTo: uiWebView.leadingAnchor),
                      uiWebView.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
                      uiWebView.bottomAnchor.constraint(equalTo: surface.bottomAnchor)]
            NSLayoutConstraint.activate(pinned)
        default:
            view.addSubview(surface)
        }
    }

    func apply(_ r: SurfaceReport) {
        lastReport = r
        guard let s = r.main else { surface.isHidden = true; return }
        if s.hidden != surface.isHidden {
            rec.log("surface-visibility", ["hidden": s.hidden, "reason": r.reason, "seq": r.seq, "jsT": r.t, "fading": fading,
                                           "animationsEnabled": UIView.areAnimationsEnabled, "disableActions": CATransaction.disableActions()])
        }
        if fadeHide, s.hidden, !surface.isHidden, !fading {
            // Fade out instead of vanishing: the plugin's page under it may need a frame or two to show
            // its new content, and the fade covers that gap.
            fading = true
            UIView.animate(withDuration: 0.15, animations: { self.surface.alpha = 0 }) { _ in
                self.fading = false
                if self.lastReport?.main?.hidden ?? true { self.surface.isHidden = true }
                self.surface.alpha = 1
            }
        } else if !fading || !s.hidden {
            surface.layer.removeAllAnimations()
            surface.alpha = 1
            fading = false
            surface.isHidden = s.hidden
        }
        // A hidden placeholder reports a zero rect; keep the last frame so a fade-out stays in place.
        if s.hidden { return }
        switch config.mode {
        case "scroll":
            surface.frame = CGRect(x: s.x + r.layoutX, y: s.y + r.layoutY, width: s.w, height: s.h)
        case "pinned":
            pinned[0].constant = s.y
            pinned[1].constant = s.x
            pinned[2].constant = r.iw - s.x - s.w
            pinned[3].constant = r.ih - s.y - s.h
            view.layoutIfNeeded()
        default:
            // getBoundingClientRect is relative to the layout viewport, which sits at (scrollX, scrollY) in the
            // document; the scroll view shows the document from contentOffset. When the keyboard makes WebKit
            // scroll the page, the two differ (subtracting visualViewport.offsetTop was wrong there).
            let off = uiWebView.scrollView.contentOffset
            surface.frame = CGRect(x: uiWebView.frame.minX + s.x + r.sx - off.x, y: uiWebView.frame.minY + s.y + r.sy - off.y,
                                   width: s.w, height: s.h)
        }
    }

    // Where the overlay actually is, in the root view.
    var surfaceVisual: CGRect {
        let layer = surface.layer.presentation() ?? surface.layer
        return surface.superview?.layer.convert(layer.frame, to: view.layer) ?? .zero
    }

    // MARK: Tabs (the "page" objects)

    func tabConfiguration() -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = tabStore
        c.userContentController = tabContent
        c.setURLSchemeHandler(pageScheme, forURLScheme: "probe")
        c.preferences.javaScriptCanOpenWindowsAutomatically = autoPopups
        c.allowsInlineMediaPlayback = true
        return c
    }

    @discardableResult
    func makeTab(configuration: WKWebViewConfiguration? = nil, opener: Tab? = nil) -> Tab {
        let frame = surface.pageFrame.width > 10 ? surface.pageFrame : CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.height - 120)
        let wv = WKWebView(frame: frame, configuration: configuration ?? tabConfiguration())
        wv.isInspectable = true
        wv.allowsBackForwardNavigationGestures = true
        wv.navigationDelegate = self
        wv.uiDelegate = self
        let tab = Tab(id: nextTabId, webView: wv)
        nextTabId += 1
        tab.opener = opener?.id
        observe(tab)
        tabs.append(tab)
        return tab
    }

    func tab(for webView: WKWebView?) -> Tab? { tabs.first { $0.webView === webView } }
    func tab(id: Int?) -> Tab? { id.flatMap { id in tabs.first { $0.id == id } } }

    // page.show(surface): put the page on the placeholder; the previous one goes to the background, alive.
    func show(_ tab: Tab?) {
        let old = surface.page
        if old === tab { return }
        surface.setPage(tab)
        if let old { park(old) }
        rec.log("show", ["tab": tab?.id ?? -1, "old": old?.id ?? -1])
        emitTabs()
    }

    func park(_ tab: Tab) {
        switch config.background {
        case "detach":
            tab.webView.removeFromSuperview()
        default:
            tab.webView.frame = surface.pageFrame
            bgHolder.addSubview(tab.webView)
        }
    }

    func close(_ tab: Tab) {
        if surface.page === tab { surface.setPage(nil) }
        tab.webView.removeFromSuperview()
        tab.kvo.removeAll()
        tab.webView.navigationDelegate = nil
        tab.webView.uiDelegate = nil
        tabs.removeAll { $0 === tab }
        rec.log("close", ["tab": tab.id])
        emitTabs()
    }

    func observe(_ tab: Tab) {
        let wv = tab.webView
        func count(_ key: String) { tab.kvoCounts[key, default: 0] += 1 }
        tab.kvo = [
            wv.observe(\.estimatedProgress) { [weak self] _, _ in
                MainActor.assumeIsolated { count("progress"); self?.progressChanged(tab) }
            },
            wv.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { count("title"); self?.emitTab(tab) } },
            wv.observe(\.url) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    count("url")
                    if self?.surface.page === tab { self?.surface.strip.set(url: wv.url) }
                    self?.emitTab(tab)
                }
            },
            wv.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { count("loading"); self?.progressChanged(tab, force: true) } },
            wv.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { count("canGoBack"); self?.emitTab(tab) } },
            wv.observe(\.canGoForward) { [weak self] _, _ in MainActor.assumeIsolated { count("canGoForward"); self?.emitTab(tab) } },
            wv.scrollView.observe(\.contentOffset) { [weak self] _, _ in MainActor.assumeIsolated { self?.scrolled(tab) } },
        ]
    }

    // Progress changes often; the app sends at most one every 100 ms per tab (design: "the app limits how often").
    func progressChanged(_ tab: Tab, force: Bool = false) {
        if surface.page === tab { surface.strip.set(progress: tab.webView.estimatedProgress, loading: tab.webView.isLoading) }
        let now = nowMs()
        let last = lastProgressEmit[tab.id] ?? 0
        if force || now - last >= 100 {
            lastProgressEmit[tab.id] = now
            pendingProgress.remove(tab.id)
            emitTab(tab)
        } else {
            throttled += 1
            if !pendingProgress.contains(tab.id) {
                pendingProgress.insert(tab.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + (100 - (now - last)) / 1000) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.pendingProgress.contains(tab.id) else { return }
                        self.pendingProgress.remove(tab.id)
                        self.lastProgressEmit[tab.id] = nowMs()
                        self.emitTab(tab)
                    }
                }
            }
        }
    }

    var scrollFilter = true
    var scrollSamples: [[String: Any]] = []
    var recordScroll = false

    // Scroll direction for collapsing the toolbar. Only finger-driven movement inside the content counts.
    func scrolled(_ tab: Tab) {
        let sv = tab.webView.scrollView
        let y = sv.contentOffset.y + sv.adjustedContentInset.top
        let maxY = max(0, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.top + sv.adjustedContentInset.bottom)
        let dy = y - tab.lastY
        tab.lastY = y
        tab.scrollKVO += 1
        let sign = dy > 0 ? 1 : (dy < 0 ? -1 : 0)
        if sign != 0 && tab.rawSign != 0 && sign != tab.rawSign { tab.rawFlips += 1 }
        if sign != 0 { tab.rawSign = sign }
        if recordScroll {
            scrollSamples.append(["t": nowMs(), "y": y, "dy": dy, "tracking": sv.isTracking, "decel": sv.isDecelerating, "max": maxY])
        }
        guard surface.page === tab else { return }
        if y <= 0 {
            if tab.dir != "top" { tab.dir = "top"; tab.accum = 0; tab.dirEvents += 1; emit("scroll", ["tab": tab.id, "dir": "top", "y": y]) }
            return
        }
        if scrollFilter && (y > maxY || !(sv.isTracking || sv.isDecelerating)) { return }
        if (dy > 0) == (tab.accum > 0) { tab.accum += dy } else { tab.accum = dy }
        var newDir = tab.dir
        if tab.accum > 24 { newDir = "down" } else if tab.accum < -24 { newDir = "up" }
        if newDir != tab.dir {
            tab.dir = newDir
            tab.dirEvents += 1
            emit("scroll", ["tab": tab.id, "dir": newDir, "y": y])
        }
    }

    // MARK: Events to the UI (stand-in for server-sent events from the logic)

    func emit(_ type: String, _ fields: [String: Any]) {
        var e = fields
        e["type"] = type
        e["nt"] = nowMs()
        emitted[type, default: 0] += 1
        onEvent?(type, e)
        guard let data = try? JSONSerialization.data(withJSONObject: rec.clean(e)),
              let json = String(data: data, encoding: .utf8) else { return }
        if hopEvents {
            logic.pass(json) { [weak self] out in self?.uiScheme.push(out) }
        } else {
            uiScheme.push(json)
        }
    }

    func emitTab(_ tab: Tab) { emit("tab", ["tab": tab.state]) }
    func emitTabs() { emit("tabs", ["tabs": tabs.map(\.state), "current": current?.id ?? -1]) }

    func eventsOpened() {
        uiEventsOpened += 1
        rec.log("events-opened", ["n": uiEventsOpened])
        emitTabs()
    }

    // MARK: Requests from the UI page (/api/...)

    func handleAPI(task: WKURLSchemeTask, url: URL, body: Data) {
        let path = url.path
        let query = url.query ?? ""
        let hop = query.contains("hop=0") ? false : (query.contains("hop=1") ? true : config.hop)
        if path.hasPrefix("/api/thumb/") {
            let id = Int(path.dropFirst("/api/thumb/".count)) ?? -1
            if let data = tab(id: id)?.thumb { uiScheme.respond(task, type: "image/jpeg", data: data) }
            else { uiScheme.respond(task, status: 404, type: "text/plain", data: Data()) }
            return
        }
        if path.hasPrefix("/api/favicon/") {
            let id = Int(path.dropFirst("/api/favicon/".count)) ?? -1
            if let data = tab(id: id)?.favicon { uiScheme.respond(task, type: "image/png", data: data) }
            else { uiScheme.respond(task, status: 404, type: "text/plain", data: Data()) }
            return
        }
        if path == "/api/log" {
            let m = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            rec.log("ui", m)
            onEvent?("ui-log", m)
            uiScheme.respondJSON(task, ["ok": true])
            return
        }
        let json = String(data: body, encoding: .utf8) ?? "{}"
        let run: (String) -> Void = { [weak self] input in
            guard let self else { return }
            self.perform(input) { result in self.uiScheme.respondJSON(task, result) }
        }
        if hop { logic.pass(json, run) } else { run(json) }
    }

    func resolve(_ text: String) -> URL {
        let s = text.trimmingCharacters(in: .whitespaces)
        if let u = URL(string: s), let scheme = u.scheme, ["http", "https", "probe"].contains(scheme) { return u }
        if s.contains("."), !s.contains(" "), let u = URL(string: "https://" + s) { return u }
        var c = URLComponents(string: "https://duckduckgo.com/")!
        c.queryItems = [URLQueryItem(name: "q", value: s)]
        return c.url!
    }

    func perform(_ json: String, done: @escaping ([String: Any]) -> Void) {
        guard let m = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let op = m["op"] as? String else { done(["error": "bad request"]); return }
        let target = tab(id: m["tab"] as? Int) ?? current
        if op != "ping" { performLog.append(["t": nowMs(), "op": op, "logicSeq": m["logicSeq"] ?? -1]) }
        switch op {
        case "ping":
            done(["ok": true, "nt": nowMs()])
        case "pong":
            onPong?((m["id"] as? Int) ?? -1)
            done(["ok": true])
        case "navigate":
            if let s = m["url"] as? String, let target { target.webView.load(URLRequest(url: resolve(s))) }
            done(["ok": true])
        case "back": target?.webView.goBack(); done(["ok": true])
        case "forward": target?.webView.goForward(); done(["ok": true])
        case "reload": target?.webView.reload(); done(["ok": true])
        case "stop": target?.webView.stopLoading(); done(["ok": true])
        case "newTab":
            let t = makeTab()
            if let s = m["url"] as? String { t.webView.load(URLRequest(url: resolve(s))) }
            emitTabs()
            done(["tab": t.id])
        case "show":
            show(tab(id: m["tab"] as? Int))
            done(["ok": true, "current": current?.id ?? -1])
        case "close":
            if let t = tab(id: m["tab"] as? Int) { close(t) }
            done(["ok": true])
        case "snapshot":
            let width = (m["width"] as? NSNumber)?.doubleValue ?? 160
            Task {
                var list: [[String: Any]] = []
                for t in self.tabs { list.append(await self.snapshot(t, width: width)) }
                self.rec.log("snapshot-done", ["n": list.count])
                done(["tabs": list])
            }
        case "state":
            done(["tabs": tabs.map(\.state), "current": current?.id ?? -1])
        default:
            done(["error": "unknown op \(op)"])
        }
    }

    // page.snapshot({ width })
    func snapshot(_ tab: Tab, width: Double, afterScreenUpdates: Bool = false) async -> [String: Any] {
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = NSNumber(value: width)
        cfg.afterScreenUpdates = afterScreenUpdates
        let t0 = CACurrentMediaTime()
        let inWindow = tab.webView.window != nil
        do {
            let image = try await tab.webView.takeSnapshot(configuration: cfg)
            let t1 = CACurrentMediaTime()
            let jpeg = image.jpegData(compressionQuality: 0.7)
            let t2 = CACurrentMediaTime()
            tab.thumb = jpeg
            tab.thumbVersion += 1
            return ["tab": tab.id, "ok": true, "ms": (t1 - t0) * 1000, "encodeMs": (t2 - t1) * 1000,
                    "bytes": jpeg?.count ?? 0, "px": [image.size.width * image.scale, image.size.height * image.scale],
                    "look": imageLook(image), "inWindow": inWindow, "hidden": tab.webView.isHidden || (tab.webView.superview?.isHidden ?? false),
                    "thumb": "/api/thumb/\(tab.id)?v=\(tab.thumbVersion)", "title": tab.webView.title ?? ""]
        } catch {
            return ["tab": tab.id, "ok": false, "error": "\(error)", "ms": (CACurrentMediaTime() - t0) * 1000, "inWindow": inWindow]
        }
    }

    // Mean colour and spread of a small version of the image, to tell blank from real.
    func imageLook(_ image: UIImage) -> [String: Any] {
        guard let cg = image.cgImage else { return [:] }
        let w = 16, h = 16
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = [0.0, 0.0, 0.0], sq = 0.0
        for i in 0..<(w * h) {
            for c in 0..<3 { sum[c] += Double(px[i * 4 + c]) }
        }
        let mean = sum.map { $0 / Double(w * h) }
        for i in 0..<(w * h) {
            for c in 0..<3 { let d = Double(px[i * 4 + c]) - mean[c]; sq += d * d }
        }
        let sd = (sq / Double(w * h * 3)).squareRoot()
        return ["rgb": mean.map { Int($0) }, "sd": sd]
    }

    func fetchFavicon(_ tab: Tab) {
        tab.webView.evaluateJavaScript("window.__favicon ? window.__favicon() : ''", in: nil, in: appWorld) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, case .success(let value) = result, let s = value as? String, let url = URL(string: s) else { return }
                if tab.faviconURL == s, tab.favicon != nil { return }
                tab.faviconURL = s
                let started = nowMs()
                if url.scheme == "probe" {
                    let color: UIColor = (url.host ?? "").hasPrefix("a") ? .systemIndigo : .systemTeal
                    tab.favicon = PageSchemeHandler.png(color: color, label: String((url.host ?? "?").prefix(1)).uppercased())
                    tab.faviconVersion += 1
                    self.rec.log("favicon", ["tab": tab.id, "url": s, "ms": nowMs() - started, "bytes": tab.favicon?.count ?? 0])
                    self.emitTab(tab)
                    return
                }
                URLSession.shared.dataTask(with: url) { data, response, _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            let ok = (response as? HTTPURLResponse)?.statusCode == 200 && (data?.count ?? 0) > 0
                            self.rec.log("favicon", ["tab": tab.id, "url": s, "ok": ok, "ms": nowMs() - started, "bytes": data?.count ?? 0])
                            guard ok, let data else { return }
                            tab.favicon = data
                            tab.faviconVersion += 1
                            self.emitTab(tab)
                        }
                    }
                }.resume()
            }
        }
    }

    // MARK: Keyboard and rotation logging

    func observeKeyboard() {
        let names: [(Notification.Name, String)] = [
            (UIResponder.keyboardWillShowNotification, "willShow"), (UIResponder.keyboardDidShowNotification, "didShow"),
            (UIResponder.keyboardWillHideNotification, "willHide"), (UIResponder.keyboardDidHideNotification, "didHide"),
        ]
        for (name, tag) in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let end = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
                let duration = n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0
                MainActor.assumeIsolated { self?.keyboardEvent(tag, end: end, duration: duration) }
            }
        }
    }

    func keyboardEvent(_ tag: String, end: CGRect, duration: Double) {
        let entry: [String: Any] = ["event": tag, "t": nowMs(), "end": end, "duration": duration, "state": stateSnapshot()]
        keyboardLog.append(entry)
        rec.log("kbd", entry)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let later: [String: Any] = ["event": tag + "+800ms", "t": nowMs(), "state": self.stateSnapshot()]
                self.keyboardLog.append(later)
                self.rec.log("kbd", later)
            }
        }
    }

    func stateSnapshot() -> [String: Any] {
        let sv = uiWebView.scrollView
        var s: [String: Any] = ["uiFrame": uiWebView.frame, "uiOffset": [sv.contentOffset.x, sv.contentOffset.y],
                                "uiInset": [sv.contentInset.top, sv.contentInset.bottom],
                                "uiAdjustedInset": [sv.adjustedContentInset.top, sv.adjustedContentInset.bottom],
                                "uiContentSize": [sv.contentSize.width, sv.contentSize.height],
                                "overlay": surfaceVisual, "overlayHidden": surface.isHidden]
        if let r = lastReport { s["report"] = r.dict }
        if let tab = current {
            let tsv = tab.webView.scrollView
            s["tabOffset"] = [tsv.contentOffset.x, tsv.contentOffset.y]
            s["tabAdjustedInset"] = [tsv.adjustedContentInset.top, tsv.adjustedContentInset.bottom]
        }
        return s
    }

    func rotate(_ mask: UIInterfaceOrientationMask) {
        allowedOrientations = mask
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self] error in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.rec.log("rotate-error", ["error": "\(error)"]) } }
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        transitionStart = nowMs()
        let index = transitions.count
        transitions.append(["start": transitionStart, "size": [size.width, size.height], "duration": coordinator.transitionDuration * 1000])
        rec.log("transition-start", ["size": [size.width, size.height], "duration": coordinator.transitionDuration])
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.transitionEnd = nowMs()
                self.transitions[index]["end"] = self.transitionEnd
                self.rec.log("transition-end", [:])
            }
        }
    }
}

// MARK: - Script messages

extension ProbeViewController: WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        let received = nowMs()
        guard let body = message.body as? [String: Any] else { return }
        if message.name == "track" {
            if let kind = body["kind"] as? String {
                rec.log("ui-" + kind, body)
                onEvent?("ui-" + kind, body)
                if focusFix, kind == "focus", (body["type"] as? String) == "in" {
                    // The UI page took focus: make the tab page let go of its focused element.
                    current?.webView.evaluateJavaScript("document.activeElement && document.activeElement.blur(); 0", in: nil, in: appWorld)
                }
                return
            }
            guard let r = SurfaceReport(body) else { return }
            reportsReceived += 1
            hopMs.append(received - r.t)
            apply(r)
            if recordReports {
                reportLog.append(["seq": r.seq, "jsT": r.t, "nativeT": received, "appliedT": nowMs(), "reason": r.reason,
                                  "y": r.main?.y ?? -1, "h": r.main?.h ?? -1, "x": r.main?.x ?? -1, "w": r.main?.w ?? -1,
                                  "sy": r.sy, "vvy": r.vvy, "iw": r.iw, "ih": r.ih, "overlay": surfaceVisual])
            }
        } else if message.name == "tab" {
            var m = body
            m["tab"] = tab(for: message.webView)?.id ?? -1
            m["received"] = received
            tabMessages.append(m)
            if focusFix, (body["kind"] as? String) == "focus", (body["type"] as? String) == "in" {
                // A field in the page took focus: the UI page's field must let go, or tapping it again
                // will not bring the keyboard back (WebKit thinks it is still focused).
                uiWebView.evaluateJavaScript("document.activeElement && document.activeElement.blur(); 0", in: nil, in: appWorld)
            }
            rec.log("tab-" + (body["kind"] as? String ?? "?"), m)
            onEvent?("tab-" + (body["kind"] as? String ?? "?"), m)
        }
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        replyHandler(["nt": nowMs()], nil)
    }
}

// MARK: - Navigation and new windows

extension ProbeViewController: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let tab = tab(for: webView) else { return }
        rec.log("didFinish", ["tab": tab.id, "url": webView.url?.absoluteString ?? ""])
        onEvent?("didFinish", ["tab": tab.id])
        fetchFavicon(tab)
        emitTab(tab)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        rec.log("didFail", ["tab": tab(for: webView)?.id ?? -1, "error": "\(error)"])
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        rec.log("didFailProvisional", ["tab": tab(for: webView)?.id ?? -1, "error": "\(error)"])
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        rec.log("processTerminated", ["tab": tab(for: webView)?.id ?? -1])
    }

    // newWindow: create the page right here (WebKit needs it returned synchronously) and hand it to the UI.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let opener = tab(for: webView)
        let request = action.request
        let source: WKFrameInfo? = action.sourceFrame
        let info: [String: Any] = [
            "t": nowMs(), "opener": opener?.id ?? -1, "url": request.url?.absoluteString ?? "",
            "method": request.httpMethod ?? "", "bodyBytes": request.httpBody?.count ?? -1,
            "hasBodyStream": request.httpBodyStream != nil, "navigationType": action.navigationType.rawValue,
            "targetFrameNil": action.targetFrame == nil, "source": source?.request.url?.absoluteString ?? "",
            "features": ["width": windowFeatures.width ?? -1, "height": windowFeatures.height ?? -1,
                         "toolbars": windowFeatures.toolbarsVisibility ?? -1],
        ]
        newWindowLog.append(info)
        rec.log("createWebView", info)
        let tab = makeTab(configuration: configuration, opener: opener)
        emit("newWindow", ["tab": tab.id, "opener": opener?.id ?? -1, "url": request.url?.absoluteString ?? "",
                           "method": request.httpMethod ?? "GET"])
        emitTabs()
        return tab.webView
    }

    // closed: the page called window.close(). The plugin decides (here: the UI calls close).
    func webViewDidClose(_ webView: WKWebView) {
        guard let tab = tab(for: webView) else { return }
        let entry: [String: Any] = ["t": nowMs(), "tab": tab.id, "opener": tab.opener ?? -1]
        closeLog.append(entry)
        rec.log("didClose", entry)
        emit("closed", ["tab": tab.id, "opener": tab.opener ?? -1])
    }
}
