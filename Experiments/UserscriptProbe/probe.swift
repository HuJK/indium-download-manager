// UserscriptProbe: WebKit behaviour a userscript (GM_*) layer depends on (plan section 14, userscript compatibility).
// Run: swift probe.swift   (macOS WKWebView, no window; same WebKit as iOS)
import AppKit
import WebKit

let page = """
<!doctype html><html><head>
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-abc'; style-src 'self'">
<script nonce="abc">window.pageSecret = 42; window.pageLog = [];
try { window.pageHandlerKeys = JSON.stringify({keys: Object.keys(webkit.messageHandlers), names: Object.getOwnPropertyNames(webkit.messageHandlers), forin: (() => { const a=[]; for (const k in webkit.messageHandlers) a.push(k); return a; })()}); } catch (e) { window.pageHandlerKeys = 'error ' + e; }
try { window.pageGuess = typeof webkit.messageHandlers.gm_secret_9f3a; } catch (e) { window.pageGuess = 'error ' + e; }
</script></head><body><div id="t">hello</div></body></html>
"""

final class Reply: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        replyHandler("native got: \(m.body) world=\(m.world.name ?? "page")", nil)
    }
}
final class Nav: NSObject, WKNavigationDelegate {
    var done: (() -> Void)?
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { done?() }
}

let iso = WKContentWorld.world(name: "indium:spike")
let ucc = WKUserContentController()
ucc.addScriptMessageHandler(Reply(), contentWorld: iso, name: "gm")
ucc.addScriptMessageHandler(Reply(), contentWorld: .page, name: "gm_secret_9f3a")
// Isolated world, document end: GM_addStyle three ways, page globals, inserted <script>, reply channel.
ucc.addUserScript(WKUserScript(source: """
window.isoLog = {};
isoLog.seesPageSecret = typeof window.pageSecret;
const s = document.createElement('style'); s.textContent = '#t { color: rgb(255, 0, 0); }'; document.head.appendChild(s);
const sheet = new CSSStyleSheet(); sheet.replaceSync('#t { background-color: rgb(0, 128, 0); }');
document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
document.getElementById('t').style.fontSize = '31px';
const sc = document.createElement('script'); sc.textContent = 'window.injectedByIso = true;'; document.documentElement.appendChild(sc);
window.webkit.messageHandlers.gm.postMessage('ping').then(r => { document.body.dataset.reply = r; });
document.body.dataset.isoLog = JSON.stringify(isoLog);
""", injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: iso))
// Page world, document start: runs before the page's own scripts? bypasses CSP?
ucc.addUserScript(WKUserScript(source: """
window.pageWorldUserScriptRan = true;
window.beforePageScript = (typeof window.pageSecret === 'undefined');
const h = window.webkit.messageHandlers.gm_secret_9f3a; const post = h.postMessage.bind(h);
post('from page world').then(r => { document.documentElement.dataset.pageReply = r; });
""", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))

let config = WKWebViewConfiguration(); config.userContentController = ucc
let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
let nav = Nav(); web.navigationDelegate = nav

func eval(_ js: String, _ k: @escaping (String) -> Void) {
    web.evaluateJavaScript(js) { r, e in k(e.map { "error \($0)" } ?? "\(r ?? "nil")") }
}
let probe = """
(() => { const t = document.getElementById('t'), cs = getComputedStyle(t); return JSON.stringify({
  styleElement_color: cs.color, adoptedSheet_background: cs.backgroundColor, inlineStyle_fontSize: cs.fontSize,
  isoLog: document.body.dataset.isoLog, injectedScriptByIso: window.injectedByIso === true,
  pageWorldUserScriptRan: window.pageWorldUserScriptRan === true, ranBeforePageScripts: window.beforePageScript,
  isoReply: document.body.dataset.reply, pageReply: document.documentElement.dataset.pageReply,
  pageSeesHandlerNames: window.pageHandlerKeys, pageCanGuessHandler: window.pageGuess }); })()
"""
var step = 0
nav.done = {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
        step += 1
        if step == 1 {
            eval(probe) { print("LOAD 1:", $0)
                // Snapshot refresh: replace user scripts on the same web view, then reload.
                ucc.removeAllUserScripts()
                ucc.addUserScript(WKUserScript(source: "window.snapshot = 'v2';", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
                web.loadHTMLString(page, baseURL: URL(string: "https://example.test/")!)
            }
        } else {
            eval("JSON.stringify({snapshot: window.snapshot ?? null, oldScriptGone: window.pageWorldUserScriptRan !== true})") {
                print("LOAD 2 (scripts replaced):", $0); exit(0)
            }
        }
    }
}
web.loadHTMLString(page, baseURL: URL(string: "https://example.test/")!)
DispatchQueue.main.asyncAfter(deadline: .now() + 20) { print("timeout"); exit(1) }
NSApplication.shared.setActivationPolicy(.prohibited)
RunLoop.main.run()
