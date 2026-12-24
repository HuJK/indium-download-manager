import UIKit
import WebKit

// Samples once per display frame.
@MainActor
final class Sampler: NSObject {
    private var link: CADisplayLink?
    var samples: [[String: Any]] = []
    let probe: () -> [String: Any]
    var onTick: (() -> Void)?

    init(_ probe: @escaping () -> [String: Any]) { self.probe = probe }

    func start() {
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() { link?.invalidate(); link = nil }

    @objc func tick(_ l: CADisplayLink) {
        onTick?()
        var s = probe()
        s["t"] = nowMs()
        samples.append(s)
    }
}

@MainActor
final class Scenarios {
    let vc: ProbeViewController
    let rec = Recorder.shared

    init(vc: ProbeViewController) { self.vc = vc }

    // MARK: helpers

    func sleep(_ ms: Int) async { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }

    @discardableResult
    func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end {
            if cond() { return true }
            await sleep(15)
        }
        return cond()
    }

    func ui(_ js: String) async -> Any? {
        do { return try await vc.uiWebView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page) }
        catch { rec.log("ui-js-error", ["js": js, "error": "\(error)"]); return nil }
    }

    func uiApp(_ js: String) async -> Any? {
        do { return try await vc.uiWebView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: vc.appWorld) }
        catch { rec.log("ui-js-error", ["js": js, "error": "\(error)"]); return nil }
    }

    func page(_ tab: Tab, _ js: String) async -> Any? {
        do { return try await tab.webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page) }
        catch { rec.log("page-js-error", ["js": js, "error": "\(error)"]); return nil }
    }

    // evaluateJavaScript, the call the app would use to "click for the user".
    func evaluate(_ tab: Tab, _ js: String) async -> Any? {
        await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            tab.webView.evaluateJavaScript(js) { value, _ in c.resume(returning: value) }
        }
    }

    func load(_ tab: Tab, _ url: String, timeout: Double = 15) async -> Bool {
        tab.webView.load(URLRequest(url: URL(string: url)!))
        await sleep(50)
        return await waitUntil(timeout) { !tab.webView.isLoading }
    }

    // Lets the host script take a screenshot or measure memory: create a marker, wait until it is gone.
    func host(_ marker: String, timeout: Double = 20) async {
        let url = rec.documents.appendingPathComponent("host-\(marker)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        rec.log("host-marker", ["name": marker])
        await waitUntil(timeout) { !FileManager.default.fileExists(atPath: url.path) }
        try? FileManager.default.removeItem(at: url)
    }

    func phase(_ name: String, _ edge: String) {
        rec.log("phase", ["name": name, "edge": edge])
        var p = rec.report["phases"] as? [[String: Any]] ?? []
        p.append(["name": name, "edge": edge, "t": nowMs()])
        rec.report["phases"] = p
    }

    func run(_ name: String) async {
        let pending = rec.documents.appendingPathComponent("pending")
        await waitUntil(15) { self.vc.uiEventsOpened > 0 && self.vc.lastReport != nil && self.vc.current?.webView.isLoading == false }
        await sleep(800)
        rec.set("startedAt", nowMs())
        let names = name == "all" ? ["bridge", "collapse", "newwindow", "snapshot", "navstate", "switch", "scrollevents"]
                                  : name.split(separator: ",").map(String.init)
        for n in names {
            phase(n, "start")
            switch n {
            case "bridge": await bridge()
            case "scroll": await scrollSync()
            case "collapse": await collapse()
            case "rotate": await rotation()
            case "newwindow": await newWindows()
            case "snapshot": await snapshots()
            case "navstate": await navState()
            case "switch": await switching()
            case "scrollevents": await scrollEvents()
            case "memory": await memory()
            case "overview": await overview()
            case "idle": await sleep(Int(UserDefaults.standard.string(forKey: "idleMs") ?? "3000") ?? 3000)
            default: rec.log("unknown-scenario", ["name": n])
            }
            phase(n, "end")
            await sleep(300)
        }
        rec.set("hopMs", Stats.of(vc.hopMs))
        rec.set("reportsReceived", vc.reportsReceived)
        rec.set("footprintMB", footprintMB())
        rec.write(name)
        try? FileManager.default.removeItem(at: pending)
        print("SCENARIO DONE \(name)")
    }

    // MARK: 1. bridge latency

    func bridge() async {
        var out: [String: Any] = [:]
        let n = 300
        // Averages over n sequential calls (the page clock is coarsened to 1 ms).
        out["scriptMessageRoundTripAvgMs"] = await uiApp("return await window.__appBench(\(n))") ?? "nil"
        out["fetchRoundTripNoHopAvgMs"] = await ui("return await window.__probe.benchFetch(\(n), 0)") ?? "nil"
        out["fetchRoundTripWithLogicHopAvgMs"] = await ui("return await window.__probe.benchFetch(\(n), 1)") ?? "nil"
        out["fetchRoundTripNoHopAvgMs_again"] = await ui("return await window.__probe.benchFetch(\(n), 0)") ?? "nil"
        out["fetchRoundTripWithLogicHopAvgMs_again"] = await ui("return await window.__probe.benchFetch(\(n), 1)") ?? "nil"
        // Logic hop alone, measured natively.
        var hop: [Double] = []
        for _ in 0..<n {
            let t0 = CACurrentMediaTime()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                vc.logic.pass("{\"op\":\"ping\"}") { _ in c.resume() }
            }
            hop.append((CACurrentMediaTime() - t0) * 1000)
        }
        out["logicHopAloneMs"] = Stats.of(hop)
        // Event to the UI and a fetch back (ping-pong), timed natively; with and without the hop on the event.
        let saved = vc.hopEvents
        for viaHop in [false, true, false, true] {
            vc.hopEvents = viaHop
            var rtt: [Double] = []
            for i in 0..<100 {
                let t0 = CACurrentMediaTime()
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    var resumed = false
                    vc.onPong = { id in if id == i && !resumed { resumed = true; c.resume() } }
                    vc.emit("ping", ["id": i])
                }
                rtt.append((CACurrentMediaTime() - t0) * 1000)
            }
            let key = viaHop ? "eventThenFetchBackWithHopMs" : "eventThenFetchBackNoHopMs"
            if out[key] == nil { out[key] = Stats.of(rtt) } else { out[key + "_again"] = Stats.of(rtt) }
        }
        vc.onPong = nil
        vc.hopEvents = saved
        rec.set("bridge", out)
    }

    // MARK: 2. position sync while the UI page scrolls (layout=scroll)

    func scrollSync() async {
        let sv = vc.uiWebView.scrollView
        sv.contentOffset = .zero
        await sleep(500)
        guard let r0 = vc.lastReport, let m0 = r0.main else { rec.set("scroll", ["error": "no report"]); return }
        let docY = m0.y + r0.layoutY
        let webTop = Double(vc.uiWebView.frame.minY)
        var result: [String: Any] = ["docY": docY, "mode": vc.config.mode, "layout": vc.config.layout]

        func analyse(_ samples: [[String: Any]]) -> [String: Any] {
            let oy = samples.map { ($0["oy"] as? Double) ?? 0 }
            let truth = samples.map { ($0["truth"] as? Double) ?? 0 }
            let moving = zip(truth.dropFirst(), truth).map { abs($0 - $1) > 0.01 }
            var mis: [Double] = []
            for i in 1..<oy.count where moving[i - 1] { mis.append(abs(oy[i] - truth[i])) }
            var best = (shift: 0, err: Double.infinity)
            for shift in 0...12 {
                var e = 0.0, c = 0
                for i in shift..<oy.count { e += abs(oy[i] - truth[i - shift]); c += 1 }
                if c > 0, e / Double(c) < best.err { best = (shift, e / Double(c)) }
            }
            let dts = zip(samples.dropFirst(), samples).map { (($0["t"] as? Double) ?? 0) - (($1["t"] as? Double) ?? 0) }
            return ["frames": samples.count, "movingFrames": mis.count, "misalignPx": Stats.of(mis),
                    "framesOff": mis.filter { $0 > 1 }.count, "bestLagFrames": best.shift, "residualPx": best.err,
                    "frameMs": Stats.of(dts)]
        }

        // (a) finger-like drag: offset set every frame, two cycles of a 300 pt swing.
        vc.recordReports = true
        vc.reportLog = []
        let start = CACurrentMediaTime()
        let sampler = Sampler { [unowned vc] in
            let off = Double(sv.contentOffset.y)
            return ["oy": Double(vc.surfaceVisual.minY), "off": off, "truth": docY - off + webTop]
        }
        sampler.onTick = {
            let t = CACurrentMediaTime() - start
            let y = 300 * (1 - cos(2 * .pi * min(t, 2.4) / 1.2)) / 2
            sv.contentOffset = CGPoint(x: 0, y: y)
        }
        sampler.start()
        await sleep(2700)
        sampler.stop()
        result["drag"] = analyse(sampler.samples)
        let hop = vc.reportLog.compactMap { r -> Double? in
            guard let a = r["nativeT"] as? Double, let b = r["jsT"] as? Double else { return nil }
            return a - b
        }
        result["dragReports"] = vc.reportLog.count
        result["dragJsToNativeMs"] = Stats.of(hop)
        // How late JS sees the scroll: when did native set the offset JS reported?
        var seen: [Double] = []
        for r in vc.reportLog {
            guard let sy = r["sy"] as? Double, let jsT = r["jsT"] as? Double, sy > 1, sy < 299 else { continue }
            if let s = sampler.samples.last(where: { (($0["t"] as? Double) ?? .infinity) <= jsT && abs((($0["off"] as? Double) ?? -999) - sy) < 0.6 }),
               let st = s["t"] as? Double {
                seen.append(jsT - st)
            }
        }
        result["jsSeesScrollAfterMs"] = Stats.of(seen)
        await sleep(400)

        // (b) animated programmatic scroll (UIKit animation, like a momentum scroll).
        vc.reportLog = []
        let s2 = Sampler { [unowned vc] in
            let off = Double(sv.contentOffset.y)
            return ["oy": Double(vc.surfaceVisual.minY), "off": off, "truth": docY - off + webTop]
        }
        s2.start()
        sv.setContentOffset(CGPoint(x: 0, y: 400), animated: true)
        await sleep(900)
        sv.setContentOffset(.zero, animated: true)
        await sleep(900)
        s2.stop()
        result["animated"] = analyse(s2.samples)
        vc.recordReports = false
        rec.set("scroll", result)
    }

    // MARK: 3. UI animation: toolbar collapse moves the placeholder

    func collapse() async {
        var result: [String: Any] = ["transition": vc.config.transition, "mode": vc.config.mode]
        for round in 0..<2 {
            vc.recordReports = true
            vc.reportLog = []
            let sampler = Sampler { [unowned vc] in
                let o = vc.surfaceVisual
                return ["oy": Double(o.minY), "oh": Double(o.height)]
            }
            sampler.start()
            let y0 = vc.lastReport?.main?.y ?? 0
            let t0 = nowMs()
            vc.emit("scroll", ["tab": vc.current?.id ?? -1, "dir": "down", "y": 100])
            await sleep(700)
            let t1 = nowMs()
            vc.emit("scroll", ["tab": vc.current?.id ?? -1, "dir": "up", "y": 50])
            await sleep(700)
            sampler.stop()
            func leg(_ from: Double, _ to: Double) -> [String: Any] {
                let reps = vc.reportLog.filter { (($0["jsT"] as? Double) ?? 0) >= from && (($0["jsT"] as? Double) ?? 0) < to }
                let moving = reps.filter { (($0["y"] as? Double) ?? y0) != y0 || from > t0 }
                let lag = reps.compactMap { r -> Double? in
                    guard let a = r["appliedT"] as? Double, let b = r["jsT"] as? Double else { return nil }
                    return a - b
                }
                let ys = reps.compactMap { $0["y"] as? Double }
                var distinct: [Double] = []
                for y in ys where distinct.last != y { distinct.append(y) }
                let firstJs = reps.first?["jsT"] as? Double ?? 0
                let lastJs = reps.last?["jsT"] as? Double ?? 0
                return ["reports": reps.count, "distinctPositions": distinct.count, "positions": distinct.map { ($0 * 10).rounded() / 10 },
                        "emitToFirstReportMs": firstJs - from, "firstToLastReportMs": lastJs - firstJs,
                        "jsToAppliedMs": Stats.of(lag), "moving": moving.count]
            }
            result["round\(round)"] = ["down": leg(t0, t1), "up": leg(t1, t1 + 700),
                                        "frames": sampler.samples.count]
            vc.recordReports = false
            await sleep(300)
        }
        rec.set("collapse", result)
    }

    // MARK: 4. rotation

    func rotation() async {
        var result: [String: Any] = ["mode": vc.config.mode]
        for (label, mask) in [("toLandscape", UIInterfaceOrientationMask.landscapeRight), ("toPortrait", .portrait)] {
            vc.recordReports = true
            vc.reportLog = []
            let before = vc.transitions.count
            let sampler = Sampler { [unowned vc] in
                let o = vc.surfaceVisual
                let w = (vc.uiWebView.layer.presentation() ?? vc.uiWebView.layer).frame
                return ["o": o, "web": w]
            }
            sampler.start()
            vc.rotate(mask)
            await sleep(2200)
            sampler.stop()
            await host("rot-\(label)")
            let tr = vc.transitions.count > before ? vc.transitions[before] : [:]
            let start = tr["start"] as? Double ?? 0
            let end = tr["end"] as? Double ?? 0
            let reps = vc.reportLog
            let finalIw = reps.last?["iw"] as? Double ?? 0
            let firstNew = reps.first { (($0["iw"] as? Double) ?? 0) == finalIw }
            let lastChange = reps.last?["jsT"] as? Double ?? 0
            // Final overlay vs final placeholder.
            let finalOverlay = vc.surfaceVisual
            var expected = CGRect.zero
            if let r = vc.lastReport, let m = r.main {
                expected = CGRect(x: m.x - r.vvx, y: m.y - r.vvy + Double(vc.uiWebView.frame.minY), width: m.w, height: m.h)
            }
            // Frames in which the overlay size differs from the web view's animated size by the bar insets.
            result[label] = ["transitionMs": end - start, "uikitDuration": tr["duration"] ?? 0,
                             "firstReportWithNewWidthAfterStartMs": ((firstNew?["jsT"] as? Double) ?? 0) - start,
                             "lastReportAfterStartMs": lastChange - start,
                             "lastReportAfterAnimationEndMs": lastChange - end,
                             "reports": reps.count, "finalOverlay": finalOverlay, "finalExpected": expected,
                             "aligned": abs(finalOverlay.minY - expected.minY) < 1 && abs(finalOverlay.height - expected.height) < 1,
                             "samples": sampler.samples.count,
                             "timeline": reps.prefix(40).map { ["dt": (($0["jsT"] as? Double) ?? 0) - start, "applied": (($0["appliedT"] as? Double) ?? 0) - start,
                                                                "iw": $0["iw"] ?? 0, "y": $0["y"] ?? 0, "h": $0["h"] ?? 0, "w": $0["w"] ?? 0, "reason": $0["reason"] ?? ""] },
                             "overlayFrames": sampler.samples.enumerated().compactMap { i, s -> [String: Any]? in
                                 guard i % 3 == 0, let o = s["o"] as? CGRect, let w = s["web"] as? CGRect, let t = s["t"] as? Double else { return nil }
                                 return ["dt": t - start, "o": [o.minX, o.minY, o.width, o.height].map { ($0 * 10).rounded() / 10 },
                                         "web": [w.width, w.height].map { ($0 * 10).rounded() / 10 }]
                             }]
            vc.recordReports = false
            await sleep(400)
        }
        rec.set("rotate", result)
    }

    // MARK: 5. new windows

    func newWindows() async {
        guard let opener = vc.current else { return }
        _ = await load(opener, "probe://a.test/home.html")
        await sleep(300)
        var result: [String: Any] = ["javaScriptCanOpenWindowsAutomatically": vc.autoPopups]

        func trigger(_ name: String, _ js: String, useEvaluate: Bool = true, wait: Double = 3) async -> Tab? {
            if vc.current !== opener { vc.show(opener); await sleep(200) }
            let before = vc.newWindowLog.count
            let ret: Any? = useEvaluate ? await evaluate(opener, js) : await page(opener, js)
            let made = await waitUntil(wait) { self.vc.newWindowLog.count > before }
            var entry: [String: Any] = ["created": made, "jsReturn": ret.map { "\($0)" } ?? "nil"]
            var tab: Tab?
            if made, let info = vc.newWindowLog.last {
                entry["request"] = info
                tab = vc.tabs.last
                if let tab {
                    entry["shownAsTab"] = await waitUntil(2) { self.vc.current === tab }
                    _ = await waitUntil(5) { !tab.webView.isLoading && tab.webView.url != nil }
                    await sleep(300)
                    entry["url"] = tab.webView.url?.absoluteString ?? ""
                    entry["hasOpener"] = await page(tab, "return !!window.opener") ?? "?"
                }
            }
            result[name] = entry
            return tab
        }

        func closeFromPage(_ name: String, _ tab: Tab) async {
            let before = vc.closeLog.count
            _ = await evaluate(tab, "window.close(); true")
            let called = await waitUntil(2) { self.vc.closeLog.count > before }
            let removed = await waitUntil(2) { !self.vc.tabs.contains(tab) }
            var e = result[name] as? [String: Any] ?? [:]
            e["windowCloseReachedDidClose"] = called
            e["uiClosedTab"] = removed
            e["backToOpener"] = vc.current === opener
            result[name] = e
            if !removed { vc.close(tab) }
            vc.show(opener)
            await sleep(200)
        }

        // a) window.open from a script the app runs (evaluateJavaScript).
        _ = await page(opener, "window.__received = []; return true")
        if let popup = await trigger("windowOpen", "openPopup(); window.__openReturned") {
            await sleep(400)
            var e = result["windowOpen"] as? [String: Any] ?? [:]
            e["openerReceived"] = await page(opener, "return JSON.stringify(window.__received)") ?? ""
            e["popupGotReply"] = await page(popup, "return JSON.stringify(window.__replies)") ?? ""
            result["windowOpen"] = e
            await closeFromPage("windowOpen", popup)
            var e2 = result["windowOpen"] as? [String: Any] ?? [:]
            e2["openerSeesClosed"] = await page(opener, "return window.__popup ? window.__popup.closed : null") ?? "nil"
            result["windowOpen"] = e2
        }
        // b) target=_blank link (implies noopener).
        if let t = await trigger("blankLink", "document.getElementById('blank').click(); true") {
            await closeFromPage("blankLink", t)
        }
        // c) target=_blank rel=opener.
        _ = await page(opener, "window.__received = []; return true")
        if let t = await trigger("blankRelOpener", "document.getElementById('blankopener').click(); true") {
            await sleep(300)
            var e = result["blankRelOpener"] as? [String: Any] ?? [:]
            e["openerReceived"] = await page(opener, "return JSON.stringify(window.__received)") ?? ""
            result["blankRelOpener"] = e
            await closeFromPage("blankRelOpener", t)
        }
        // d) POST form with target=_blank.
        let echoBefore = vc.pageScheme.echoLog.count
        if let t = await trigger("postForm", "document.getElementById('postform').submit(); true") {
            var e = result["postForm"] as? [String: Any] ?? [:]
            e["schemeHandlerSaw"] = vc.pageScheme.echoLog.count > echoBefore ? vc.pageScheme.echoLog.last! : ["none": true]
            e["pageShows"] = await page(t, "return document.getElementById('method').textContent + ' ' + document.getElementById('body').textContent") ?? ""
            result["postForm"] = e
            await closeFromPage("postForm", t)
        }
        // e) window.open 1.5 s later, no user gesture left.
        _ = await trigger("lateWindowOpen", "document.getElementById('openlater').click(); true", wait: 3.5)
        if let t = vc.tabs.last, t !== opener, (result["lateWindowOpen"] as? [String: Any])?["created"] as? Bool == true { vc.close(t); vc.show(opener) }
        // f) window.open with noopener.
        if let t = await trigger("noopener", "document.getElementById('noopener').click(); true") {
            await closeFromPage("noopener", t)
        }
        // g) callAsyncJavaScript instead of evaluateJavaScript: is it a user gesture too?
        if let t = await trigger("windowOpenViaCallAsync", "openPopup(); return window.__openReturned", useEvaluate: false) {
            vc.close(t); vc.show(opener)
        }
        // h) the plugin declines: the UI closes the page it was handed right away.
        _ = await ui("window.__declineNext = true; return true")
        _ = await page(opener, "window.__popup = null; return true")
        let beforeDecline = vc.tabs.count
        _ = await evaluate(opener, "openPopup(); window.__openReturned")
        await sleep(1200)
        result["declined"] = ["tabsAfter": vc.tabs.count, "tabsBefore": beforeDecline,
                              "openerSeesClosed": await page(opener, "return window.__popup ? window.__popup.closed : null") ?? "nil",
                              "currentIsOpener": vc.current === opener]
        // i) user-like tap path: same as (a) but through the link tap is in the interactive notes.
        result["closeLog"] = vc.closeLog
        rec.set("newwindow", result)
    }

    // MARK: 6. snapshots

    func snapshots() async {
        var result: [String: Any] = [:]
        let urls = ["probe://a.test/color?c=e74c3c&n=red", "probe://a.test/color?c=27ae60&n=green",
                    "probe://a.test/color?c=2e86de&n=blue", "probe://a.test/heavy.html", "probe://a.test/long.html",
                    "probe://b.test/popup.html?via=snapshot"]
        var made: [Tab] = []
        for u in urls {
            let t = vc.makeTab()
            t.webView.load(URLRequest(url: URL(string: u)!))
            made.append(t)
        }
        vc.emitTabs()
        await waitUntil(15) { made.allSatisfy { !$0.webView.isLoading } }
        await sleep(500)
        let first = vc.current!

        func round(_ label: String) async {
            var list: [[String: Any]] = []
            let t0 = CACurrentMediaTime()
            for t in vc.tabs { list.append(await vc.snapshot(t, width: 180)) }
            result[label] = ["tabs": list, "totalMs": (CACurrentMediaTime() - t0) * 1000]
        }
        // Never shown, not in a window.
        await round("neverShownDetached")
        // Shown once each, then back in the background.
        for t in made { vc.show(t); await sleep(350) }
        vc.show(first)
        await sleep(400)
        await round(vc.config.background == "detach" ? "shownOnceDetached" : "shownOnce-\(vc.config.background)")
        // Current tab with afterScreenUpdates.
        let t1 = CACurrentMediaTime()
        let after = await vc.snapshot(first, width: 180, afterScreenUpdates: true)
        result["currentAfterScreenUpdates"] = after
        result["currentAfterScreenUpdatesWallMs"] = (CACurrentMediaTime() - t1) * 1000
        // Bigger thumbnails cost.
        var widths: [[String: Any]] = []
        for w in [90.0, 180, 360] {
            let r = await vc.snapshot(first, width: w)
            widths.append(["width": w, "ms": r["ms"] ?? 0, "encodeMs": r["encodeMs"] ?? 0, "bytes": r["bytes"] ?? 0])
        }
        result["widths"] = widths
        // The whole overview path through the UI page.
        result["overviewViaUI"] = await ui("return await window.__probe.openOverview()") ?? "nil"
        await sleep(600)
        await host("overview")
        _ = await ui("window.__probe.closeOverview(); return true")
        await sleep(300)
        rec.set("snapshot", result)
    }

    func overview() async {
        // Fills 10 tabs with real-looking pages and opens the overview for a screenshot.
        let urls = ["probe://a.test/color?c=e74c3c&n=red", "probe://a.test/heavy.html", "probe://a.test/long.html",
                    "probe://b.test/popup.html?via=overview", "probe://a.test/color?c=27ae60&n=green", "probe://a.test/slow.html"]
        for u in urls { let t = vc.makeTab(); t.webView.load(URLRequest(url: URL(string: u)!)); vc.show(t); await sleep(500) }
        await sleep(1500)
        let sampler = Sampler { [unowned vc] in
            let p = vc.surface.layer.presentation()
            return ["hidden": vc.surface.isHidden, "alpha": Double(p?.opacity ?? -1), "frame": vc.surfaceVisual,
                    "index": vc.view.subviews.firstIndex(of: vc.surface) ?? -1, "webIndex": vc.view.subviews.firstIndex(of: vc.uiWebView) ?? -1,
                    "pageInSurface": vc.current?.webView.superview === vc.surface]
        }
        if UserDefaults.standard.string(forKey: "ovSampler") != "0" { sampler.start() }
        let r = await ui("return await window.__probe.openOverview()")
        await sleep(300)
        sampler.stop()
        rec.set("overviewSamples", sampler.samples)
        rec.set("overview", r ?? "nil")
        await sleep(800)
        rec.set("overviewOverlayHiddenAfter800ms", vc.surface.isHidden)
        await host("overview")
        // Leave the overview by picking the first tab (not the current one), like tapping its thumbnail.
        await sleep(400)
        let target = vc.tabs.first!.id
        rec.log("overview-close", ["target": target, "from": vc.current?.id ?? -1])
        _ = await ui("window.__probe.closeOverview(\(target)); return true")
        await sleep(1000)
        rec.set("afterClose", ["current": vc.current?.id ?? -1, "overlayHidden": vc.surface.isHidden])
    }

    // MARK: 7. navigation state

    func navState() async {
        guard let tab = vc.current else { return }
        var result: [String: Any] = [:]
        var uiTabEvents = 0
        var kvoBack: Double = 0
        vc.onEvent = { type, e in
            if type == "tab", let t = e["tab"] as? [String: Any], (t["id"] as? Int) == tab.id {
                uiTabEvents += 1
                if (t["canGoForward"] as? Bool) == true, kvoBack == 0 { kvoBack = nowMs() }
            }
        }
        tab.kvoCounts = [:]
        vc.throttled = 0
        let t0 = nowMs()
        _ = await load(tab, "probe://a.test/slow.html")
        await sleep(600)
        result["slowPage"] = ["kvo": tab.kvoCounts, "tabEventsSent": uiTabEvents, "progressThrottled": vc.throttled,
                              "loadMs": nowMs() - t0 - 600, "ui": await ui("return window.__probe.state()") ?? "nil",
                              "favicon": tab.faviconURL ?? ""]
        await host("navstate-slow")
        // Back button in the UI -> page.back() -> canGoForward event -> UI button enabled.
        _ = await load(tab, "probe://a.test/long.html")
        await sleep(400)
        let uiBefore = await ui("return window.__probe.state()")
        let performBefore = vc.performLog.count
        kvoBack = 0
        let c0 = nowMs()
        _ = await ui("window.__probe.click('back'); return true")
        var uiFwdAt: Double = 0
        let deadline = CACurrentMediaTime() + 3
        while CACurrentMediaTime() < deadline {
            if let s = await ui("return window.__probe.state()") as? [String: Any], (s["fwd"] as? Bool) == true { uiFwdAt = nowMs(); break }
            await sleep(5)
        }
        let performAt = vc.performLog.count > performBefore ? (vc.performLog[performBefore]["t"] as? Double ?? 0) : 0
        result["backButton"] = ["uiBefore": uiBefore ?? "nil", "clickToNativeMs": performAt - c0,
                                "nativeToCanGoForwardKVOms": kvoBack - performAt,
                                "kvoToUIShowsMs(poll)": uiFwdAt - kvoBack, "totalMs(poll)": uiFwdAt - c0]
        vc.onEvent = nil
        // A real site, for progress/title/favicon (general browsing check).
        tab.kvoCounts = [:]
        uiTabEvents = 0
        vc.onEvent = { type, e in
            if type == "tab", let t = e["tab"] as? [String: Any], (t["id"] as? Int) == tab.id { uiTabEvents += 1 }
        }
        let r0 = nowMs()
        let ok = await load(tab, "https://en.wikipedia.org/wiki/WebKit", timeout: 20)
        await sleep(1500)
        result["realSite"] = ["loaded": ok, "error": tab.webView.url == nil, "ms": nowMs() - r0 - 1500, "kvo": tab.kvoCounts,
                              "tabEventsSent": uiTabEvents, "title": tab.webView.title ?? "", "favicon": tab.faviconURL ?? "",
                              "faviconBytes": tab.favicon?.count ?? 0, "ui": await ui("return window.__probe.state()") ?? "nil"]
        vc.onEvent = nil
        await host("navstate-real")
        // CSP: the UI page cannot load a third-party image directly.
        var csp = false
        vc.onEvent = { type, e in if type == "ui-log", (e["what"] as? String) == "csp-violation" { csp = true } }
        _ = await ui("window.__probe.tryExternalImage('https://en.wikipedia.org/static/favicon/wikipedia.ico'); return true")
        await waitUntil(3) { csp }
        result["uiDirectExternalImageBlockedByCSP"] = csp
        vc.onEvent = nil
        rec.set("navstate", result)
    }

    // MARK: page.show switching

    func switching() async {
        var made: [Tab] = []
        for c in ["e74c3c", "27ae60", "2e86de"] {
            let t = vc.makeTab()
            t.webView.load(URLRequest(url: URL(string: "probe://a.test/color?c=\(c)&n=\(c)")!))
            made.append(t)
        }
        await waitUntil(10) { made.allSatisfy { !$0.webView.isLoading } }
        for t in made { vc.show(t); await sleep(300) }
        var times: [Double] = []
        var log: [[String: Any]] = []
        for i in 0..<12 {
            let t = made[i % 3]
            let t0 = CACurrentMediaTime()
            vc.show(t)
            times.append((CACurrentMediaTime() - t0) * 1000)
            log.append(["t": nowMs(), "tab": t.id])
            await sleep(300)
        }
        rec.set("switch", ["showCallMs": Stats.of(times), "log": log, "background": vc.config.background])
    }

    // MARK: scroll direction events from the page -> toolbar collapse

    func scrollEvents() async {
        guard let tab = vc.current else { return }
        _ = await load(tab, "probe://a.test/long.html")
        await sleep(400)
        vc.scrollFilter = false   // programmatic scrolling is never "tracking"
        vc.recordScroll = true
        vc.scrollSamples = []
        vc.recordReports = true
        vc.reportLog = []
        var emits: [[String: Any]] = []
        var uiGot: [[String: Any]] = []
        vc.onEvent = { type, e in
            if type == "scroll" { emits.append(["t": nowMs(), "dir": e["dir"] ?? ""]) }
            if type == "ui-log", (e["what"] as? String) == "scroll-received" { uiGot.append(["t": e["t"] ?? 0, "dir": e["dir"] ?? "", "lat": e["lat"] ?? 0]) }
        }
        let sv = tab.webView.scrollView
        let start = CACurrentMediaTime()
        let sampler = Sampler { [:] }
        // Down 900 pt in 1.2 s, hold, up 300 pt in 0.6 s.
        sampler.onTick = {
            let t = CACurrentMediaTime() - start
            var y: Double
            if t < 1.2 { y = 900 * (1 - cos(.pi * t / 1.2)) / 2 } else if t < 1.8 { y = 900 } else if t < 2.4 { y = 900 - 300 * (1 - cos(.pi * (t - 1.8) / 0.6)) / 2 } else { y = 600 }
            sv.contentOffset = CGPoint(x: 0, y: y - Double(sv.adjustedContentInset.top))
        }
        sampler.start()
        await sleep(3000)
        sampler.stop()
        await sleep(300)
        let dur = ((vc.scrollSamples.last?["t"] as? Double) ?? 0) - ((vc.scrollSamples.first?["t"] as? Double) ?? 0)
        let moves = vc.reportLog.compactMap { $0["y"] as? Double }
        do {
            var r: [String: Any] = ["kvoCallbacks": vc.scrollSamples.count, "durationMs": dur,
                                    "kvoPerSecond": dur > 0 ? Double(vc.scrollSamples.count) / dur * 1000 : 0,
                                    "rawDirectionFlips": tab.rawFlips, "directionEvents": emits, "uiReceived": uiGot,
                                    "placeholderTopValues": Array(Set(moves.map { ($0 * 10).rounded() / 10 })).sorted().prefix(30).map { $0 }]
            if let firstEmit = emits.first?["t"] as? Double {
                r["firstEmitAfterStartMs"] = firstEmit - (vc.scrollSamples.first?["t"] as? Double ?? firstEmit)
            }
            rec.set("scrollevents", r)
        }
        vc.onEvent = nil
        vc.recordScroll = false
        vc.recordReports = false
        vc.scrollFilter = true
    }

    // MARK: memory with 10 tabs

    func memory() async {
        let local = UserDefaults.standard.string(forKey: "sites") == "local"
        let real = ["https://en.wikipedia.org/wiki/WebKit", "https://www.apple.com/", "https://github.com/WebKit/WebKit",
                    "https://developer.mozilla.org/en-US/docs/Web/API/Window/open", "https://news.ycombinator.com/",
                    "https://www.bbc.com/news", "https://webkit.org/", "https://www.python.org/",
                    "https://www.w3.org/TR/css-2023/", "https://en.wikipedia.org/wiki/Safari_(web_browser)"]
        let urls = local ? Array(repeating: "probe://a.test/heavy.html", count: 10) : real
        var log: [[String: Any]] = []
        if let first = vc.current { vc.close(first) }
        await sleep(500)
        await host("mem-0")
        log.append(["tabs": 0, "appMB": footprintMB()])
        for (i, u) in urls.enumerated() {
            let t = vc.makeTab()
            vc.show(t)
            let t0 = nowMs()
            let ok = await load(t, u, timeout: 20)
            await sleep(1500)
            log.append(["tabs": i + 1, "url": u, "loaded": ok, "ms": nowMs() - t0 - 1500, "appMB": footprintMB(),
                        "title": t.webView.title ?? ""])
            if [1, 5, 10].contains(i + 1) { await sleep(2000); await host("mem-\(i + 1)") }
        }
        rec.set("memory", ["sites": local ? "local heavy.html" : "real", "steps": log, "background": vc.config.background])
    }
}
