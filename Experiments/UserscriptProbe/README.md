# UserscriptProbe

油猴腳本相容層要靠的 WebKit 行為（`docs/architecture-next.md` 第 14 節「油猴腳本的相容」）。
macOS 的 WKWebView，不開視窗；和 iOS 同一套 WebKit。

```
swift probe.swift
```

測的東西（網頁設了 `style-src 'self'`、`script-src` 只收 nonce 的 CSP）：

- 自己的 world 插 `<style>`、`adoptedStyleSheets`、inline style，哪些有效（`GM_addStyle`）。
- 自己的 world 看不看得到網頁的變數；插 `<script>` 會不會被擋（`unsafeWindow`）。
- 網頁 world 的 user script 是不是在網頁腳本之前跑、受不受 CSP 限制。
- 網頁能不能列出 `webkit.messageHandlers` 的名稱。
- 回覆型的通道在兩個 world 都能不能用。
- 同一個 web view 換掉 user script 之後，下一次載入是不是生效（同步 `GM_getValue` 的快照）。

結果在 `results/`。
