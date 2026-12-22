import Foundation
import WebKit
import DMCore

/// A plugin's page scripts as WebKit user scripts (plan section 10): the host browser's own
/// `operation.scripts`, and those of the script plugins it lets run (plan section 14, 油猴腳本的相容).
/// WebKit adds user scripts to every page of a web view, so each one checks its rules itself, with
/// the same rules as `PluginPageScript.applies(to:)` (`MatchPattern`, `URLGlob`).
enum BrowserScripts {
    /// The world the scripts run in: their own (the default), or the page's (`web.script: "page"`).
    /// Every plugin has its own world, so a host and the scripts it lets in cannot reach each other.
    static func world(for plugin: InstalledPlugin) -> WKContentWorld {
        plugin.manifest.operation?.permissions.web?.script == "page"
            ? .page : .world(name: "indium:" + plugin.id)
    }

    /// Whether a script talks to the app: grants that go through it, or, in its own world, messages
    /// between its copies (Tampermonkey's message passing needs no grant).
    static func needsChannel(_ plugin: InstalledPlugin) -> Bool {
        guard let info = plugin.manifest.userscript else { return false }
        return UserscriptConversion.needsBridge(info.grants) || world(for: plugin) != .page
    }

    /// A userscript's way to the app (`UserscriptChannel`): the handler's name in its world, and the
    /// values its pages start with (`GM_getValue` is synchronous).
    struct Channel {
        var name: String
        var values: [String: String]
    }

    static func userScripts(for plugin: InstalledPlugin, channel: Channel? = nil) -> [WKUserScript] {
        sources(for: plugin, channel: channel).compactMap { item in
            item.script.runAt == "menu" ? nil
                : WKUserScript(source: item.source, injectionTime: item.atEnd ? .atDocumentEnd : .atDocumentStart,
                               forMainFrameOnly: item.script.frames != "all", in: world(for: plugin))
        }
    }

    /// A `@run-at context-menu` script, to run once on the page the 「腳本」 menu was opened on.
    static func menuSource(for plugin: InstalledPlugin, channel: Channel?) -> String? {
        sources(for: plugin, channel: channel, menu: true).first { $0.script.runAt == "menu" }?.source
    }

    /// Each page script's code (with its rules check and, for a userscript, its `GM_*`), and whether
    /// it goes in at the document's end.
    static func sources(for plugin: InstalledPlugin, channel: Channel?, menu: Bool = false)
        -> [(script: PluginPageScript, source: String, atEnd: Bool)] {
        let world = world(for: plugin)
        let root = plugin.directory.standardizedFileURL.path + "/"
        func file(_ relative: String) -> URL? {
            let file = plugin.directory.appendingPathComponent(relative).standardizedFileURL
            // Only files inside the plugin's own folder.
            return file.path.hasPrefix(root) ? file : nil
        }
        func read(_ relative: String) -> String? { file(relative).flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
        let prelude = plugin.manifest.userscript.map { info in
            userscriptPrelude(plugin: plugin, info: info, channel: channel,
                              resources: resources(info) { file($0).flatMap { try? Data(contentsOf: $0) } })
        } ?? ""
        // A page-world script with a channel starts with the document even when it runs at the end:
        // what it keeps from the page's built-in objects is taken before the page's own scripts run.
        let early = channel != nil && world == .page && !menu
        return (plugin.manifest.operation?.scripts ?? []).compactMap { script in
            guard let source = read(script.file), let rules = rulesJSON(script) else { return nil }
            let requires = (script.requires ?? []).compactMap(read).joined(separator: "\n;\n")
            if plugin.manifest.userscript?.unwrap == true {
                // `@unwrap` (Tampermonkey): the page's world, no `GM_*`, no function around the script,
                // so its top-level `var` and functions become the page's globals. Only the rules check
                // is around it, in a block.
                let unwrapped = """
                if ((() => {
                \(matcher)
                return __indiumApplies(\(rules), location.href);
                })()) {
                \(requires)
                ;
                \(source)
                }
                """
                return (script, unwrapped, script.runAt != "start")
            }
            let deferred = early && script.runAt == "end"
            let wrapped = """
            (() => {
            \(matcher)
            if (!__indiumApplies(\(rules), location.href)) return;
            \(prelude)
            const __indiumRun = () => {
            (function () {
            \(requires)
            \(source)
            }).call(window);
            };
            \(deferred ? "if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', __indiumRun, { once: true }); else __indiumRun();" : "__indiumRun();")
            })();
            """
            return (script, wrapped, script.runAt == "end" && !early)
        }
    }

    /// The script's rules for `__indiumApplies`; globs go as the regular expressions `URLGlob` made.
    static func rulesJSON(_ script: PluginPageScript) -> String? {
        let rules: [String: [String]] = [
            "matches": script.matches,
            "includes": (script.includes ?? []).compactMap { URLGlob($0)?.regex },
            "excludes": (script.excludes ?? []).compactMap { URLGlob($0)?.regex },
            "excludeMatches": script.excludeMatches ?? [],
        ]
        return json(rules)
    }

    /// The pinned `@resource` files (name → type and base64), up to `UserscriptRules.maxResourceBytes`.
    static func resources(_ info: UserscriptCompat, read: (String) -> Data?) -> [String: [String: String]] {
        var out: [String: [String: String]] = [:]
        var total = 0
        for (name, url) in info.resources.sorted(by: { $0.key < $1.key }) {
            guard let data = read(UserscriptConversion.resourceFile(for: url)) else { continue }
            total += data.count
            if total > UserscriptRules.maxResourceBytes { break }
            out[name] = ["mime": UserscriptRules.mimeType(forResource: url), "data": data.base64EncodedString()]
        }
        return out
    }

    static func json(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// What a userscript gets. Without a channel: `GM_info`, `GM_addStyle` (through
    /// `adoptedStyleSheets`, which a page's CSP does not block; a `<style>` element is the fallback),
    /// `GM_addElement`, `GM_log`, `GM_getResourceText` / `GM_getResourceURL`, `GM.*` for those and
    /// `unsafeWindow` (the page's `window` only in the page's world). With a channel, the granted
    /// `GM_*` that go through the app too (`bridge`).
    static func userscriptPrelude(plugin: InstalledPlugin, info: UserscriptCompat, channel: Channel?,
                                  resources: [String: [String: String]]) -> String {
        let script = plugin.manifest.attachedScripts.first
        let object: [String: Any] = [
            "script": [
                "name": info.name, "namespace": info.namespace ?? "", "version": info.version ?? "",
                "description": info.description ?? "", "author": info.author ?? "",
                "matches": script?.matches ?? [], "includes": script?.includes ?? [], "excludes": script?.excludes ?? [],
                "runAt": info.runAt ?? "document-idle", "grant": info.grants,
                "resources": info.resources.sorted(by: { $0.key < $1.key }).map { ["name": $0.key, "url": $0.value] },
                "options": [String: String](),
            ] as [String: Any],
            "scriptMetaStr": info.metaBlock,
            "scriptHandler": "Indium",
            "version": BuildFlavor.appVersion,
            "injectInto": world(for: plugin) == .page ? "page" : "content",
            "platform": ["os": "ios"],
        ]
        var code = core
            .replacingOccurrences(of: "__INDIUM_INFO__", with: json(object) ?? "{}")
            .replacingOccurrences(of: "__INDIUM_RESOURCES__", with: json(resources) ?? "{}")
        let grants = Set(info.grants)
        var members = [
            "info: GM_info", "addStyle: async (css) => GM_addStyle(css)", "addElement: async (...a) => GM_addElement(...a)",
            "getResourceText: async (n) => GM_getResourceText(n)", "getResourceUrl: async (n) => GM_getResourceURL(n)",
            "getResourceURL: async (n) => GM_getResourceURL(n)",
        ]
        if let channel {
            code += bridge
                .replacingOccurrences(of: "__INDIUM_CHANNEL__", with: json([channel.name]).map { String($0.dropFirst().dropLast()) } ?? "''")
                .replacingOccurrences(of: "__INDIUM_VALUES__", with: json(channel.values) ?? "{}")
                .replacingOccurrences(of: "__INDIUM_POLL__", with: grants.isDisjoint(with: UserscriptConversion.storageGrants) ? "false" : "true")
            for export in exports where !grants.isDisjoint(with: export.grants) {
                code += "\n" + export.declarations
                members += export.members
            }
            // Only in its own world: in the page's, the page would hold the wrapped postMessage.
            if world(for: plugin) != .page { code += "\n__gm.messaging();" }
        }
        code += "\nconst GM = Object.freeze({ " + members.joined(separator: ", ") + " });\nconst unsafeWindow = window;\n"
        return code
    }

    /// The `GM_*` names and `GM.*` members each group of grants brings (with a channel).
    static let exports: [(grants: Set<String>, declarations: String, members: [String])] = [
        (UserscriptConversion.storageGrants, """
         const GM_getValue = __gm.getValue, GM_setValue = __gm.setValue, GM_deleteValue = __gm.deleteValue;
         const GM_listValues = __gm.listValues, GM_getValues = __gm.getValues, GM_setValues = __gm.setValues;
         const GM_deleteValues = __gm.deleteValues;
         const GM_addValueChangeListener = __gm.addValueChangeListener, GM_removeValueChangeListener = __gm.removeValueChangeListener;
         """, ["getValue: async (k, d) => __gm.getValue(k, d)", "setValue: async (k, v) => __gm.setValue(k, v)",
               "deleteValue: async (k) => __gm.deleteValue(k)", "listValues: async () => __gm.listValues()",
               "getValues: async (k) => __gm.getValues(k)", "setValues: async (v) => __gm.setValues(v)",
               "deleteValues: async (k) => __gm.deleteValues(k)",
               "addValueChangeListener: async (k, f) => __gm.addValueChangeListener(k, f)",
               "removeValueChangeListener: async (i) => __gm.removeValueChangeListener(i)"]),
        (UserscriptConversion.requestGrants, "const GM_xmlhttpRequest = __gm.xmlhttpRequest;",
         ["xmlHttpRequest: __gm.xmlHttpRequestPromise", "xmlhttpRequest: __gm.xmlHttpRequestPromise"]),
        (UserscriptConversion.downloadGrants, "const GM_download = __gm.download;", ["download: __gm.downloadPromise"]),
        (UserscriptConversion.tabGrants, "const GM_openInTab = __gm.openInTab;", ["openInTab: __gm.openInTab"]),
        (UserscriptConversion.menuGrants,
         "const GM_registerMenuCommand = __gm.registerMenuCommand, GM_unregisterMenuCommand = __gm.unregisterMenuCommand;",
         ["registerMenuCommand: __gm.registerMenuCommand", "unregisterMenuCommand: __gm.unregisterMenuCommand"]),
        (UserscriptConversion.notificationGrants, "const GM_notification = __gm.notification;",
         ["notification: __gm.notificationPromise"]),
        (UserscriptConversion.clipboardGrants, "const GM_setClipboard = __gm.setClipboard;",
         ["setClipboard: async (d, i) => __gm.setClipboard(d, i)"]),
        (UserscriptConversion.cookieGrants, "const GM_cookie = __gm.cookie;", ["cookie: __gm.cookiePromise"]),
        (UserscriptConversion.audioGrants, "const GM_audio = __gm.audio; __gm.audioStart();", ["audio: __gm.audioPromise"]),
        (UserscriptConversion.tabDataGrants,
         "const GM_getTab = __gm.getTab, GM_saveTab = __gm.saveTab, GM_getTabs = __gm.getTabs;",
         ["getTab: () => new Promise((r) => __gm.getTab(r))", "saveTab: (t) => new Promise((r) => __gm.saveTab(t, r))",
          "getTabs: () => new Promise((r) => __gm.getTabs(r))"]),
        // The script's own tab. In the page's world the page could call these too: they only close
        // or show the tab the page itself is in.
        (["window.close"], "window.close = __gm.closeSelf;", []),
        (["window.focus"], "window.focus = __gm.focusSelf;", []),
        (["window.onurlchange"], "window.onurlchange = null; __gm.watchURL();", []),
    ]

    /// Every userscript: no app needed.
    static let core = #"""
    const GM_info = Object.freeze(__INDIUM_INFO__);
    const __indiumResources = __INDIUM_RESOURCES__;
    const GM_addStyle = (css) => {
      try {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(String(css));
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
        return { sheet, remove() { document.adoptedStyleSheets = document.adoptedStyleSheets.filter((s) => s !== sheet); } };
      } catch (e) {
        const style = document.createElement('style');
        style.textContent = String(css);
        (document.head || document.documentElement).appendChild(style);
        return style;
      }
    };
    const GM_addElement = (a, b, c) => {
      let parent = a, tag = b, attrs = c;
      if (typeof a === 'string') { parent = null; tag = a; attrs = b; }
      const el = document.createElement(String(tag));
      for (const [k, v] of Object.entries(attrs || {})) {
        if (k === 'textContent') el.textContent = String(v); else el.setAttribute(k, String(v));
      }
      const head = ['script', 'style', 'link', 'meta'].includes(String(tag).toLowerCase());
      (parent || (head ? document.head : document.body) || document.documentElement).appendChild(el);
      return el;
    };
    const GM_log = (...args) => console.log('[' + GM_info.script.name + ']', ...args);
    const GM_getResourceText = (name) => {
      const r = __indiumResources[name];
      if (!r) return null;
      const s = atob(r.data), a = new Uint8Array(s.length);
      for (let i = 0; i < s.length; i++) a[i] = s.charCodeAt(i);
      return new TextDecoder().decode(a);
    };
    const GM_getResourceURL = (name) => {
      const r = __indiumResources[name];
      return r ? 'data:' + r.mime + ';base64,' + r.data : null;
    };
    """#

    /// The `GM_*` that go through the app (`UserscriptChannel`). In the page's world the page could
    /// change built-in objects later, so what this uses is taken when the script starts (before the
    /// page's scripts) and kept in this closure; nothing is put on `window`.
    static let bridge = #"""
    const __gm = (() => {
      const W = window, S = JSON.stringify, J = JSON.parse, Obj = Object, Prom = Promise;
      const keysOf = Obj.keys, create = Obj.create, defProp = Obj.defineProperty, isArray = Array.isArray;
      const U8 = Uint8Array, BlobC = Blob, TD = TextDecoder, TE = TextEncoder, URLC = URL, DP = DOMParser;
      const Resp = W.Response, FD = W.FormData, USP = W.URLSearchParams, AB = ArrayBuffer, isView = AB.isView;
      const DocC = W.Document, XS = W.XMLSerializer, fromCC = String.fromCharCode;
      const setT = W.setTimeout.bind(W), atobF = W.atob.bind(W), btoaF = W.btoa.bind(W);
      const logError = W.console.error.bind(W.console), nav = W.navigator, loc = W.location;
      const ch = W.webkit && W.webkit.messageHandlers ? W.webkit.messageHandlers[__INDIUM_CHANNEL__] : undefined;
      const postTo = ch ? Function.prototype.call.bind(ch.postMessage, ch) : null;
      const instance = 'i' + Math.random().toString(36).slice(2) + Date.now().toString(36);
      const call = async (cmd, args) => {
        if (!postTo) throw new Error('Indium: no channel to the app');
        const text = await postTo(S({ cmd, instance, args: args === undefined ? null : args }));
        return text == null ? null : J(text);
      };
      const absolute = (url) => new URLC(String(url), loc.href).href;
      const stringHeaders = (h) => {
        const out = create(null);
        if (h && typeof h === 'object') { const ks = keysOf(h); for (let i = 0; i < ks.length; i++) out[ks[i]] = String(h[ks[i]]); }
        return out;
      };

      // Events from the app (value changes in other tabs, menu taps, closed tabs): one waiting `poll`.
      const handlers = create(null);
      let polling = false;
      const startPoll = () => {
        if (polling || !postTo) return;
        polling = true;
        (async () => {
          let failures = 0;
          for (;;) {
            let reply;
            try { reply = await call('poll'); failures = 0; } catch (e) {
              if (++failures > 5) { polling = false; return; }
              await new Prom((r) => setT(r, 2000));
              continue;
            }
            const events = (reply && reply.events) || [];
            for (let i = 0; i < events.length; i++) {
              const h = handlers[events[i].type];
              if (h) { try { h(events[i]); } catch (e) { logError(e); } }
            }
            if (reply && reply.stop) { polling = false; return; }
          }
        })();
      };

      // Values: the snapshot the page started with, kept current by this page and the app.
      const store = create(null);
      { const init = __INDIUM_VALUES__, ks = keysOf(init); for (let i = 0; i < ks.length; i++) store[ks[i]] = init[ks[i]]; }
      const listeners = create(null);
      let listenerSeq = 0;
      const parse = (t) => (t == null ? undefined : J(t));
      const fire = (key, oldText, newText, remote) => {
        const ids = keysOf(listeners);
        for (let i = 0; i < ids.length; i++) {
          const l = listeners[ids[i]];
          if (!l || l.key !== key) continue;
          try { l.cb(key, parse(oldText), parse(newText), remote); } catch (e) { logError(e); }
        }
      };
      const setMany = (changes) => {
        const sent = create(null), ks = keysOf(changes);
        let any = false;
        for (let i = 0; i < ks.length; i++) {
          const k = ks[i], t = changes[k], old = store[k];
          if (t === null) { if (old === undefined) continue; delete store[k]; } else { if (old === t) continue; store[k] = t; }
          sent[k] = t; any = true;
          fire(k, old, t, false);
        }
        if (any) call('setValues', { values: sent }).catch(logError);
      };
      const toText = (v) => { const t = S(v); return t === undefined ? null : t; };
      handlers.value = (ev) => {
        const old = store[ev.key];
        if (ev.value == null) delete store[ev.key]; else store[ev.key] = ev.value;
        fire(ev.key, old, ev.value, true);
      };
      const getValue = (key, def) => { const t = store[String(key)]; return t === undefined ? def : J(t); };
      const getValues = (arg) => {
        const out = {};
        if (isArray(arg)) {
          for (let i = 0; i < arg.length; i++) { const k = String(arg[i]), t = store[k]; if (t !== undefined) out[k] = J(t); }
        } else if (arg && typeof arg === 'object') {
          const ks = keysOf(arg); for (let i = 0; i < ks.length; i++) out[ks[i]] = getValue(ks[i], arg[ks[i]]);
        }
        return out;
      };
      const setValue = (k, v) => { const c = create(null); c[String(k)] = toText(v); setMany(c); };
      const setValues = (o) => {
        const c = create(null), ks = keysOf(o || {});
        for (let i = 0; i < ks.length; i++) c[ks[i]] = toText(o[ks[i]]);
        setMany(c);
      };
      const deleteValues = (a) => { const c = create(null); for (let i = 0; i < (a || []).length; i++) c[String(a[i])] = null; setMany(c); };
      if (__INDIUM_POLL__) startPoll();

      // GM_xmlhttpRequest: the app makes the request (host browser's cookies, @connect only).
      let xhrSeq = 0;
      const toBase64 = (bytes) => {
        let s = '';
        for (let i = 0; i < bytes.length; i += 0x8000) s += fromCC.apply(null, bytes.subarray(i, i + 0x8000));
        return btoaF(s);
      };
      const fromBase64 = (b64) => {
        const s = atobF(b64 || ''), a = new U8(s.length);
        for (let i = 0; i < s.length; i++) a[i] = s.charCodeAt(i);
        return a;
      };
      const hasHeader = (h, name) => { const ks = keysOf(h); for (let i = 0; i < ks.length; i++) if (ks[i].toLowerCase() === name) return true; return false; };
      const multipart = async (fd, headers) => {
        const boundary = '----IndiumFormBoundary' + Math.random().toString(36).slice(2);
        const enc = new TE(), parts = [], entries = [];
        const esc = (s) => String(s).replace(/"/g, '%22').replace(/\r?\n/g, ' ');
        fd.forEach((value, name) => { entries.push([name, value]); });
        for (let i = 0; i < entries.length; i++) {
          const [name, value] = entries[i];
          if (value instanceof BlobC) {
            parts.push(enc.encode('--' + boundary + '\r\nContent-Disposition: form-data; name="' + esc(name) + '"; filename="'
              + esc(value.name || 'blob') + '"\r\nContent-Type: ' + (value.type || 'application/octet-stream') + '\r\n\r\n'));
            parts.push(new U8(await value.arrayBuffer()), enc.encode('\r\n'));
          } else {
            parts.push(enc.encode('--' + boundary + '\r\nContent-Disposition: form-data; name="' + esc(name) + '"\r\n\r\n' + value + '\r\n'));
          }
        }
        parts.push(enc.encode('--' + boundary + '--\r\n'));
        let size = 0; for (let i = 0; i < parts.length; i++) size += parts[i].length;
        const all = new U8(size); let at = 0;
        for (let i = 0; i < parts.length; i++) { all.set(parts[i], at); at += parts[i].length; }
        if (!hasHeader(headers, 'content-type')) headers['Content-Type'] = 'multipart/form-data; boundary=' + boundary;
        return { base64: toBase64(all) };
      };
      const encodeBody = async (data, binary, headers) => {
        if (data == null) return null;
        if (typeof data === 'string') {
          if (binary) { try { return { base64: btoaF(data) }; } catch (e) { /* not bytes: send as text */ } }
          return { text: data };
        }
        if (USP && data instanceof USP) {
          if (!hasHeader(headers, 'content-type')) headers['Content-Type'] = 'application/x-www-form-urlencoded;charset=UTF-8';
          return { text: data.toString() };
        }
        if (FD && data instanceof FD) return multipart(data, headers);
        if (data instanceof BlobC) {
          if (data.type && !hasHeader(headers, 'content-type')) headers['Content-Type'] = data.type;
          return { base64: toBase64(new U8(await data.arrayBuffer())) };
        }
        if (data instanceof AB) return { base64: toBase64(new U8(data)) };
        if (isView(data)) return { base64: toBase64(new U8(data.buffer, data.byteOffset, data.byteLength)) };
        if (DocC && data instanceof DocC && XS) return { text: new XS().serializeToString(data) };
        return { text: String(data) };
      };
      const headerValue = (text, name) => {
        const lines = String(text || '').split('\r\n');
        for (let i = 0; i < lines.length; i++) {
          const at = lines[i].indexOf(':');
          if (at > 0 && lines[i].slice(0, at).trim().toLowerCase() === name) return lines[i].slice(at + 1).trim();
        }
        return '';
      };
      const decode = (bytes, type) => {
        const m = /charset\s*=\s*"?([^";\s]+)/i.exec(type || '');
        try { return new TD(m ? m[1] : 'utf-8').decode(bytes); } catch (e) { return new TD().decode(bytes); }
      };
      const makeResponse = (d, r, bytes) => {
        const type = d.overrideMimeType ? String(d.overrideMimeType) : headerValue(r.headers, 'content-type');
        const rt = String(d.responseType || '').toLowerCase();
        let text, built = false, value;
        const getText = () => (text === undefined ? (text = decode(bytes, type)) : text);
        const res = { readyState: 4, status: r.status, statusText: r.statusText, responseHeaders: r.headers,
                      finalUrl: r.finalUrl, context: d.context };
        defProp(res, 'responseText', { get: getText, enumerable: true });
        defProp(res, 'response', { enumerable: true, get: () => {
          if (built) return value;
          built = true;
          if (rt === 'arraybuffer') value = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
          else if (rt === 'blob') value = new BlobC([bytes], { type: headerValue(r.headers, 'content-type') });
          else if (rt === 'json') { try { value = J(getText()); } catch (e) { value = undefined; } }
          else if (rt === 'document') {
            try { value = new DP().parseFromString(getText(), /html/i.test(type) || !/xml/i.test(type) ? 'text/html' : 'text/xml'); } catch (e) { value = null; }
          } else if (rt === 'stream') value = Resp ? new Resp(bytes).body : null;
          else value = getText();
          return value;
        } });
        defProp(res, 'responseXML', { enumerable: true, get: () => {
          try { return new DP().parseFromString(getText(), /html/i.test(type) ? 'text/html' : 'text/xml'); } catch (e) { return null; }
        } });
        return res;
      };
      // Responses that come in pieces (`events`): by request id.
      const live = create(null);
      handlers.xhr = (ev) => { const f = live[ev.id]; if (f) f(ev); };
      const xmlhttpRequest = (details, settle) => {
        const d = details || {};
        const id = String(++xhrSeq);
        let finished = false;
        const cb = (name, arg) => { const f = d[name]; if (typeof f === 'function') { try { f.call(d, arg); } catch (e) { logError(e); } } };
        const blank = (state) => ({ readyState: state, status: 0, statusText: '', responseHeaders: '', finalUrl: '',
                                   response: null, responseText: '', responseXML: null, context: d.context });
        const fail = (kind, message) => {
          if (finished) return;
          finished = true;
          delete live[id];
          const res = blank(4);
          res.error = message;
          cb('onreadystatechange', res);
          cb(kind === 'timeout' ? 'ontimeout' : kind === 'abort' ? 'onabort' : 'onerror', res);
          cb('onloadend', res);
          if (settle) settle(kind, res);
        };
        const rt = String(d.responseType || '').toLowerCase();
        const stream = rt === 'stream';
        const succeed = (res, bytes) => {
          if (finished) return;
          finished = true;
          cb('onreadystatechange', res);
          cb('onprogress', { readyState: 4, status: res.status, loaded: bytes, total: bytes, lengthComputable: true,
                             position: bytes, totalSize: bytes, done: bytes });
          cb('onload', res);
          cb('onloadend', res);
          if (settle) settle(null, res);
        };
        // A Blob, or a blob: or data: URL, is read here: it never leaves the page.
        const local = async (src) => {
          let blob = src;
          if (!(src instanceof BlobC)) { const r = await W.fetch(src); blob = await r.blob(); }
          const bytes = new U8(await blob.arrayBuffer());
          return [makeResponse(d, { status: 200, statusText: 'OK', finalUrl: src instanceof BlobC ? '' : String(src),
                                    headers: 'content-type: ' + (blob.type || 'application/octet-stream') }, bytes), bytes.length];
        };
        (async () => {
          let url;
          if (d.url instanceof BlobC || /^(blob|data):/i.test(String(d.url))) {
            cb('onloadstart', blank(1));
            try { const [res, n] = await local(d.url instanceof BlobC ? d.url : String(d.url)); succeed(res, n); }
            catch (e) { fail('error', String(e && e.message || e)); }
            return;
          }
          try { url = absolute(d.url); } catch (e) { fail('error', 'Invalid URL'); return; }
          const headers = stringHeaders(d.headers);
          let body;
          try { body = await encodeBody(d.data, d.binary, headers); } catch (e) { fail('error', String(e && e.message || e)); return; }
          if (!stream) { cb('onloadstart', blank(1)); cb('onreadystatechange', blank(1)); }
          // Head and progress while it comes: only when the script listens (or wants a stream).
          const events = stream || typeof d.onprogress === 'function' || typeof d.onreadystatechange === 'function';
          let controller = null, head = null, streamed = null;
          if (events) {
            live[id] = (ev) => {
              if (finished) return;
              if (ev.phase === 'head') {
                head = ev;
                const res = { readyState: 2, status: ev.status, statusText: ev.statusText, responseHeaders: ev.headers,
                              finalUrl: ev.finalUrl, context: d.context, response: null, responseText: '' };
                if (stream && W.ReadableStream) {
                  streamed = res.response = new W.ReadableStream({ start(c) { controller = c; } });
                  res.readyState = 3;
                  cb('onloadstart', res);
                }
                cb('onreadystatechange', res);
              } else if (ev.phase === 'progress') {
                if (controller && ev.chunk) { try { controller.enqueue(fromBase64(ev.chunk)); } catch (e) { /* closed */ } }
                const total = ev.total > 0 ? ev.total : 0;
                cb('onprogress', { readyState: 3, status: head ? head.status : 0, loaded: ev.loaded, total,
                                   lengthComputable: total > 0, position: ev.loaded, totalSize: total, done: ev.loaded,
                                   context: d.context });
              } else if (ev.phase === 'end') {
                delete live[id];
                if (ev.error) { if (controller) { try { controller.error(new Error(ev.message || ev.error)); } catch (e) {} } fail(ev.error, ev.message || ev.error); return; }
                if (controller) { try { controller.close(); } catch (e) {} }
                finished = true;
                // The same stream (now holding everything) for `onload` and the promise.
                const res = { readyState: 4, status: ev.status, statusText: ev.statusText, responseHeaders: ev.headers,
                              finalUrl: ev.finalUrl, context: d.context, response: streamed, responseText: '' };
                cb('onreadystatechange', res);
                cb('onload', res);
                cb('onloadend', res);
                if (settle) settle(null, res);
              }
            };
            startPoll();
          }
          let r;
          try {
            r = await call('xhr', { id, method: d.method ? String(d.method) : 'GET', url, headers, body,
                                    timeout: +d.timeout || 0, anonymous: !!d.anonymous,
                                    user: d.user == null ? null : String(d.user), password: d.password == null ? null : String(d.password),
                                    redirect: d.redirect ? String(d.redirect) : null, cookie: d.cookie == null ? null : String(d.cookie),
                                    nocache: !!d.nocache, revalidate: !!d.revalidate, userAgent: nav.userAgent, events, stream });
          } catch (e) { delete live[id]; fail('error', String(e && e.message || e)); return; }
          if (r.stream) return; // the end comes as an event, after the last piece
          delete live[id];
          if (finished) return;
          if (r.error) { fail(r.error, r.message || r.error); return; }
          const bytes = fromBase64(r.body);
          succeed(makeResponse(d, r, bytes), bytes.length);
        })();
        return { abort() { if (finished) return; call('abort', { id }).catch(() => {}); fail('abort', 'aborted'); } };
      };
      const xmlHttpRequestPromise = (details) => {
        let handle;
        const p = new Prom((resolve, reject) => { handle = xmlhttpRequest(details, (kind, res) => (kind ? reject(res) : resolve(res))); });
        p.abort = () => handle.abort();
        return p;
      };

      // GM_download: a download task, handled like the host browser's own downloads. `onload` when
      // the file is there; `onprogress` meanwhile. A Blob or File is saved as it is.
      const downloads = create(null);
      let downloadSeq = 0;
      handlers.download = (ev) => { const f = downloads[ev.id]; if (f) f(ev); };
      const download = (a, b, settle) => {
        const d = typeof a === 'string' ? { url: a, name: b } : (a || {});
        const id = String(++downloadSeq);
        let over = false;
        const cb = (name, arg) => { const f = d[name]; if (typeof f === 'function') { try { f.call(d, arg); } catch (e) { logError(e); } } };
        const done = (name, arg) => { if (over) return; over = true; delete downloads[id]; cb(name, arg); if (settle) settle(name === 'onload' ? null : arg); };
        downloads[id] = (ev) => {
          if (ev.state === 'progress') cb('onprogress', { loaded: ev.loaded, total: ev.total, lengthComputable: ev.total > 0 });
          else if (ev.state === 'load') done('onload', {});
          else done('onerror', { error: ev.error || 'not_succeeded', details: ev.message || '' });
        };
        (async () => {
          const args = { id, name: d.name == null ? null : String(d.name), headers: stringHeaders(d.headers), userAgent: nav.userAgent,
                         saveAs: !!d.saveAs || d.conflictAction === 'prompt', url: '' };
          // A Blob or File, or a blob: or data: URL, is read here (the page may revoke it any moment).
          const local = d.url instanceof BlobC || /^(blob|data):/i.test(String(d.url));
          if (local) {
            let blob = d.url;
            try { if (!(blob instanceof BlobC)) blob = await (await W.fetch(String(d.url))).blob(); }
            catch (e) { done('onerror', { error: 'not_succeeded', details: String(e && e.message || e) }); return; }
            args.data = toBase64(new U8(await blob.arrayBuffer()));
            args.mime = blob.type || null;
            if (args.name == null && blob.name) args.name = String(blob.name);
          } else {
            try { args.url = absolute(d.url); } catch (e) { done('onerror', { error: 'not_succeeded', details: 'Invalid URL' }); return; }
          }
          try {
            const r = await call('download', args);
            if (r && r.error) done('onerror', { error: r.error, details: r.message || '' });
            else if (r && r.handedOn) done('onload', {}); // the user or a torrent takes it from here
            else startPoll();
          } catch (e) { done('onerror', { error: 'not_succeeded', details: String(e && e.message || e) }); }
        })();
        return { abort() {
          if (over) return;
          call('abortDownload', { id }).catch(() => {});
          done('onerror', { error: 'aborted', details: 'aborted' });
        } };
      };
      const downloadPromise = (a, b) => {
        let handle;
        const p = new Prom((resolve, reject) => { handle = download(a, b, (err) => (err ? reject(err) : resolve())); });
        p.abort = () => handle.abort();
        return p;
      };

      // GM_openInTab: a tab in the host browser (its `web.navigate` still decides).
      const tabs = create(null);
      handlers.tabClosed = (ev) => {
        const t = tabs[ev.tab];
        if (!t) return;
        delete tabs[ev.tab];
        t.closed = true;
        if (typeof t.onclose === 'function') { try { t.onclose(); } catch (e) { logError(e); } }
      };
      const openInTab = (url, options) => {
        const o = typeof options === 'boolean' ? { active: !options } : (options || {});
        const active = o.active !== undefined ? !!o.active : o.loadInBackground !== undefined ? !o.loadInBackground : options === undefined;
        let tabID = null, closeWanted = false;
        const handle = { closed: false, onclose: null, close() {
          if (handle.closed) return;
          if (tabID) call('closeTab', { tab: tabID }).catch(logError); else closeWanted = true;
        } };
        let target;
        try { target = absolute(url); } catch (e) { handle.closed = true; return handle; }
        (async () => {
          try {
            const r = await call('openTab', { url: target, active, insert: o.insert !== false, setParent: o.setParent !== false,
                                              incognito: !!o.incognito });
            if (r && r.error) { handle.closed = true; logError(new Error(r.message || r.error)); return; }
            tabID = r.tab;
            tabs[tabID] = handle;
            startPoll();
            if (closeWanted) handle.close();
          } catch (e) { handle.closed = true; logError(e); }
        })();
        return handle;
      };

      // GM_registerMenuCommand: items in the browser's 「腳本」 menu while this page is open.
      const menus = create(null);
      let menuSeq = 0;
      handlers.menu = (ev) => { const f = menus[ev.id]; if (typeof f === 'function') f(); };
      const registerMenuCommand = (caption, fn, options) => {
        const o = typeof options === 'string' ? { accessKey: options } : (options || {});
        const id = o.id != null ? String(o.id) : String(++menuSeq);
        menus[id] = fn;
        call('menu', { op: 'register', id, caption: String(caption), title: o.title == null ? null : String(o.title) }).catch(logError);
        startPoll();
        return id;
      };
      const unregisterMenuCommand = (id) => {
        delete menus[String(id)];
        call('menu', { op: 'unregister', id: String(id) }).catch(logError);
      };

      // GM_notification: the app's banner. GM_setClipboard: the system clipboard.
      const notes = create(null);
      let noteSeq = 0;
      handlers.notification = (ev) => {
        const det = notes[ev.id];
        if (!det) return;
        if (ev.event === 'click') {
          if (typeof det.onclick === 'function') { try { det.onclick(); } catch (e) { logError(e); } }
          return;
        }
        delete notes[ev.id];
        if (typeof det.ondone === 'function') { try { det.ondone(!!ev.clicked); } catch (e) { logError(e); } }
        if (det.__settle) det.__settle(!!ev.clicked);
      };
      const notification = (a, b, c, d, settle) => {
        const det = a && typeof a === 'object' ? a : { text: a, title: b, image: c, onclick: d };
        const id = det.tag != null ? 't' + String(det.tag) : String(++noteSeq);
        notes[id] = { onclick: det.onclick, ondone: det.ondone, __settle: settle };
        startPoll();
        call('notify', { id, text: det.text == null ? '' : String(det.text), title: det.title == null ? null : String(det.title),
                         clickable: typeof det.onclick === 'function',
                         url: (() => { try { return det.url == null ? null : absolute(det.url); } catch (e) { return null; } })(),
                         highlight: !!det.highlight, timeout: +det.timeout > 0 ? +det.timeout : null })
          .catch((e) => { logError(e); delete notes[id]; if (settle) settle(false); });
      };
      const notificationPromise = (a, b, c, d) => new Prom((resolve) => notification(a, b, c, d, resolve));
      const setClipboard = (data, info, cb) => {
        const type = typeof info === 'string' ? info : (info && (info.type || info.mimetype)) || 'text';
        const p = call('clipboard', { data: String(data), type: /html/i.test(type) ? 'html' : 'text' });
        p.then(() => { if (typeof cb === 'function') cb(); }, logError);
        return p;
      };

      // GM_getTab / GM_saveTab / GM_getTabs: kept by the app for this script while the tab is open.
      const later = (cb, v) => { if (typeof cb === 'function') { try { cb(v); } catch (e) { logError(e); } } };
      const getTab = (cb) => {
        call('getTab').then((r) => later(cb, r && r.data != null ? J(r.data) : {}), (e) => { logError(e); later(cb, {}); });
      };
      const saveTab = (tab, cb) => {
        const text = S(tab === undefined ? {} : tab);
        call('saveTab', { data: text === undefined ? '{}' : text }).then(() => later(cb), (e) => { logError(e); later(cb); });
      };
      const getTabs = (cb) => {
        call('getTabs').then((r) => {
          const out = {}, tabs = (r && r.tabs) || {}, ks = keysOf(tabs);
          for (let i = 0; i < ks.length; i++) { try { out[ks[i]] = J(tabs[ks[i]]); } catch (e) { /* skip */ } }
          later(cb, out);
        }, (e) => { logError(e); later(cb, {}); });
      };

      // GM_cookie: the cookies of the site the script runs on, as the browser's pages have them (a
      // login the app keeps is not among them). list(details, cb(cookies, error)), set/delete(details, cb(error)).
      const cookieDetails = (d) => {
        const out = {};
        if (d && typeof d === 'object') {
          const ks = ['url', 'domain', 'name', 'path', 'value', 'sameSite'];
          for (let i = 0; i < ks.length; i++) if (d[ks[i]] != null) out[ks[i]] = String(d[ks[i]]);
          if (d.secure != null) out.secure = !!d.secure;
          if (d.httpOnly != null) out.httpOnly = !!d.httpOnly;
          if (d.expirationDate != null) out.expirationDate = Number(d.expirationDate);
        }
        if (out.url) out.url = absolute(out.url);
        return out;
      };
      const cookieRun = (action, d) => call('cookie', { action, details: cookieDetails(d) });
      const failText = (e) => String((e && e.message) || e);
      const settle2 = (cb, a, b) => { if (typeof cb === 'function') { try { cb(a, b); } catch (e) { logError(e); } } };
      const cookie = Obj.freeze({
        list: (d, cb) => { cookieRun('list', d).then((r) => settle2(cb, (r && r.cookies) || [], undefined), (e) => settle2(cb, [], failText(e))); },
        set: (d, cb) => { cookieRun('set', d).then(() => later(cb, undefined), (e) => later(cb, failText(e))); },
        delete: (d, cb) => { cookieRun('delete', d).then(() => later(cb, undefined), (e) => later(cb, failText(e))); },
      });
      const cookiePromise = Obj.freeze({
        list: (d) => cookieRun('list', d).then((r) => (r && r.cookies) || []),
        set: (d) => cookieRun('set', d).then(() => undefined),
        delete: (d) => cookieRun('delete', d).then(() => undefined),
      });

      // Messages between this script's copies (Tampermonkey 5.6's message passing):
      // window.postMessage(data, 'tampermonkey:*' | 'tampermonkey:<id>' | 'tampermonkey:self'), heard as
      // 'tampermonkey:message' with event.data and event.source. Only in the script's own world and only
      // between copies of this script (Tampermonkey: any script); the app passes them on, best effort.
      const msgType = 'tampermonkey:message', msgPrefix = 'tampermonkey:';
      const msgListeners = [];
      let msgListening = false;
      const EventM = W.Event;
      const deliver = (data, source) => {
        const ev = new EventM(msgType);
        defProp(ev, 'data', { value: data, enumerable: true });
        defProp(ev, 'source', { value: source, enumerable: true });
        const list = msgListeners.slice();
        for (let i = 0; i < list.length; i++) {
          const l = list[i];
          if (l.once) { const k = msgListeners.indexOf(l); if (k >= 0) msgListeners.splice(k, 1); }
          try { if (typeof l.fn === 'function') l.fn.call(W, ev); else l.fn.handleEvent(ev); } catch (e) { logError(e); }
        }
      };
      handlers.message = (ev) => {
        let data;
        try { data = J(ev.data); } catch (e) { return; }
        deliver(data, msgPrefix + ev.source);
      };
      const isWindow = (t) => t == null || t === W;
      const messaging = () => {
        const post = W.postMessage, add = W.addEventListener, remove = W.removeEventListener;
        W.postMessage = function (data, target) {
          if (typeof target === 'string' && target.slice(0, msgPrefix.length) === msgPrefix) {
            const to = target.slice(msgPrefix.length), text = S(data);
            if (text === undefined) throw new TypeError('Indium: the message must be JSON');
            if (to === 'self') { deliver(J(text), msgPrefix + instance); return; }
            call('message', { to, data: text }).catch(logError);
            return;
          }
          return post.apply(isWindow(this) ? W : this, arguments);
        };
        W.addEventListener = function (type, fn, options) {
          if (String(type) === msgType && isWindow(this)) {
            if (!fn || (typeof fn !== 'function' && typeof fn.handleEvent !== 'function')) return;
            if (msgListeners.some((l) => l.fn === fn)) return;
            msgListeners.push({ fn, once: !!(options && typeof options === 'object' && options.once) });
            if (!msgListening) { msgListening = true; call('message', { listen: true }).catch(logError); startPoll(); }
            return;
          }
          return add.apply(isWindow(this) ? W : this, arguments);
        };
        W.removeEventListener = function (type, fn) {
          if (String(type) === msgType && isWindow(this)) {
            const k = msgListeners.findIndex((l) => l.fn === fn);
            if (k >= 0) msgListeners.splice(k, 1);
            return;
          }
          return remove.apply(isWindow(this) ? W : this, arguments);
        };
      };

      // GM_audio: the tab's mute state, which the app keeps per tab. iOS has no tab mute an app may use,
      // so every copy of a script with GM_audio mutes the <video>/<audio> of its own page while the tab is
      // muted (and gives them back as they were); isAudible: the tab plays media.
      const audioListeners = [];
      let tabMuted = false, checkTimer = 0;
      const ownMuted = new WeakMap();
      const muteOne = (el, on) => {
        if (on) { if (!ownMuted.has(el)) ownMuted.set(el, el.muted); el.muted = true; }
        else if (ownMuted.has(el)) { el.muted = ownMuted.get(el); ownMuted.delete(el); }
      };
      const muteAll = (on) => {
        const list = W.document.querySelectorAll('video, audio');
        for (let i = 0; i < list.length; i++) muteOne(list[i], on);
      };
      const isMedia = (t) => !!t && (t.tagName === 'VIDEO' || t.tagName === 'AUDIO');
      const askAudible = () => {
        if (checkTimer) return;
        checkTimer = setT(() => { checkTimer = 0; call('audio', { action: 'check' }).catch(logError); }, 400);
      };
      const audioStart = () => {
        const doc = W.document;
        const started = (e) => {
          if (!isMedia(e.target)) return;
          if (tabMuted && !e.target.muted) muteOne(e.target, true);
          if (audioListeners.length) askAudible();
        };
        const stopped = (e) => { if (isMedia(e.target) && audioListeners.length) askAudible(); };
        ['loadstart', 'play', 'playing', 'volumechange'].forEach((t) => doc.addEventListener(t, started, true));
        ['pause', 'ended', 'emptied'].forEach((t) => doc.addEventListener(t, stopped, true));
        call('audio', { action: 'start' }).then((r) => { if (r && r.muted) { tabMuted = true; muteAll(true); } }, logError);
        startPoll();
      };
      handlers.audio = (ev) => {
        const info = {};
        if ('muted' in ev) { tabMuted = !!ev.muted; muteAll(tabMuted); info.muted = ev.muted; }
        if ('audible' in ev) info.audible = !!ev.audible;
        const list = audioListeners.slice();
        for (let i = 0; i < list.length; i++) { try { list[i](info); } catch (e) { logError(e); } }
      };
      const setMute = (d) => call('audio', { action: 'setMute', isMuted: !!(d && d.isMuted) });
      const audio = Obj.freeze({
        setMute: (d, cb) => { setMute(d).then(() => later(cb, undefined), (e) => later(cb, failText(e))); },
        getState: (cb) => { call('audio', { action: 'getState' }).then((r) => later(cb, r || undefined), (e) => { logError(e); later(cb, undefined); }); },
        addStateChangeListener: (fn, cb) => {
          if (typeof fn !== 'function') { later(cb, 'GM_audio: the listener is not a function'); return; }
          if (!audioListeners.includes(fn)) audioListeners.push(fn);
          askAudible();
          later(cb, undefined);
        },
        removeStateChangeListener: (fn, cb) => {
          const k = audioListeners.indexOf(fn);
          if (k >= 0) audioListeners.splice(k, 1);
          later(cb, undefined);
        },
      });
      const audioPromise = Obj.freeze({
        setMute: (d) => setMute(d).then(() => undefined),
        getState: () => call('audio', { action: 'getState' }),
        addStateChangeListener: (fn) => new Prom((res, rej) => audio.addStateChangeListener(fn, (e) => (e ? rej(e) : res()))),
        removeStateChangeListener: (fn) => new Prom((res) => audio.removeStateChangeListener(fn, () => res())),
      });

      // window.close / window.focus: the tab the script runs in. window.onurlchange: the app tells
      // when the tab's address changes without a new page (history.pushState, the hash).
      const closeSelf = () => { call('closeSelf').catch(logError); };
      const focusSelf = () => { call('focusSelf').catch(logError); };
      const EventC = W.Event, dispatch = W.dispatchEvent.bind(W);
      handlers.urlchange = (ev) => {
        const info = new EventC('urlchange');
        defProp(info, 'url', { value: String(ev.url), enumerable: true });
        try { dispatch(info); } catch (e) { logError(e); }
        if (typeof W.onurlchange === 'function') { try { W.onurlchange(info); } catch (e) { logError(e); } }
      };
      const watchURL = () => startPoll();

      return Obj.freeze({
        getTab, saveTab, getTabs, closeSelf, focusSelf, watchURL, cookie, cookiePromise,
        messaging, audio, audioPromise, audioStart,
        getValue, setValue, deleteValue: (k) => deleteValues([k]), listValues: () => keysOf(store), getValues, setValues, deleteValues,
        addValueChangeListener: (key, cb) => { const id = ++listenerSeq; listeners[id] = { key: String(key), cb }; startPoll(); return id; },
        removeValueChangeListener: (id) => { delete listeners[id]; },
        xmlhttpRequest: (d) => xmlhttpRequest(d), xmlHttpRequestPromise, download: (a, b) => download(a, b), downloadPromise,
        openInTab, registerMenuCommand, unregisterMenuCommand,
        notification: (a, b, c, d) => notification(a, b, c, d), notificationPromise, setClipboard,
      });
    })();
    """#

    static let matcher = #"""
    const __indiumMatch = (p, u) => {
      const s = u.protocol.slice(0, -1).toLowerCase();
      if (p === '<all_urls>') return ['http', 'https', 'ftp', 'file'].includes(s);
      const i = p.indexOf('://'); if (i < 0) return false;
      const ps = p.slice(0, i).toLowerCase(), rest = p.slice(i + 3), sl = rest.indexOf('/');
      const ph = (sl < 0 ? rest : rest.slice(0, sl)).toLowerCase();
      let pp = sl < 0 ? '/*' : rest.slice(sl);
      if (ps === '*') { if (s !== 'http' && s !== 'https') return false; } else if (ps !== s) return false;
      const h = u.hostname.toLowerCase();
      if (ph !== '*') {
        if (ph.startsWith('*.')) { const d = ph.slice(2); if (!(h === d || h.endsWith('.' + d))) return false; }
        else if (ph !== h) return false;
      }
      let t = u.pathname;
      if (pp.includes('?')) t += '?' + u.search.slice(1);
      if (!t.endsWith('/')) t += '/';
      if (!pp.endsWith('*') && !pp.endsWith('/')) pp += '/';
      const re = new RegExp('^' + pp.split('*').map((x) => x.replace(/[.+?^${}()|[\]\\]/g, '\\$&')).join('.*') + '$');
      return re.test(t);
    };
    const __indiumApplies = (rules, href) => {
      let u; try { u = new URL(href); } catch (e) { return false; }
      const glob = (r) => { try { return new RegExp(r, 'i').test(href); } catch (e) { return false; } };
      if (!(rules.matches.some((p) => __indiumMatch(p, u)) || rules.includes.some(glob))) return false;
      return !(rules.excludes.some(glob) || rules.excludeMatches.some((p) => __indiumMatch(p, u)));
    };
    """#
}
