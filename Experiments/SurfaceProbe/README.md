# SurfaceProbe：子瀏覽器區塊實驗

2026-12-20 決定把「網頁下載」改寫成普通插件 BrowserDownload：網址列、上一頁下一頁、新分頁、分頁管理用插件自己的網頁做，
真正顯示網頁的地方用子瀏覽器區塊（app 把原生 WKWebView 疊在插件網頁裡的 `<web-surface>` 上）。
這個實驗回答 `docs/architecture-next.md` 第 10 節「子瀏覽器區塊」、「BrowserDownload」和「給插件的接口」第 8 點「用插件做瀏覽器」留下的問題：這樣做得出有分頁的瀏覽器嗎？

**結論：做得到。** 前提是 app 處理好四件事，插件幾乎不用操心：

1. 佔位元素要收起來時，app 晚 2 格才把原生頁面拿掉。
2. 兩個網頁之間的焦點由 app 處理。
3. 網址列在下方時，鍵盤出來由 app 把介面區縮到鍵盤上面。
4. 介面區最好不要捲動；真的要捲，原生頁面要放進介面區的捲動層。

其餘草案的接口（`page.show`、`newWindow` 交出頁面、`closed`、`snapshot`、滑動返回、`scroll`）都實際跑過，可以照做。

> 所有數字都是 **iPhone Air 模擬器（iOS 27.2，60 Hz，420×912 pt @3x）跑在 Mac 上** 量的。真機、iOS 17/18/26、120 Hz 都沒驗證，見最後「沒有驗證的」。

## 目錄

- [實驗怎麼做](#實驗怎麼做)
- [結果總表](#結果總表)
- [各項細節](#各項細節)
- [對草案接口的建議](#對草案接口的建議)
- [沒有驗證的](#沒有驗證的)
- [怎麼跑](#怎麼跑)

## 實驗怎麼做

一個獨立的小 app（`project.yml` 用 xcodegen），結構照草案：

```
介面區：一個 WKWebView 載入 ext://browser-download/（WebRoot/ui/）
  ├─ 插件的網頁：網址列、上一頁、下一頁、重新整理、＋、分頁數、分頁總覽、<web-surface name="main">
  ├─ app 的追蹤腳本（WebRoot/app/tracker.js）在 app 自己的 content world，回報佔位元素的位置
  └─ 對自己來源 fetch /api/...（WKURLSchemeHandler，有 CSP）；事件用一條串流回應（代替 server-sent events）
操作邏輯：JavaScriptCore 跑在另一條執行緒，代替 QuickJS，用來量「多一跳」的成本
網頁區：每個分頁一個 WKWebView，疊在佔位元素上；切換分頁就是換掉疊上去的那個（page.show）
```

- 疊的方法有三種（`-mode`）：
  - `overlay`：原生頁面是介面區的兄弟 view，frame 照 JS 回報的位置設。
  - `scroll`：原生頁面放進介面區 WKWebView 的 `scrollView`，用文件座標。
  - `pinned`：Auto Layout 釘在介面區上，邊距照 JS 回報的數字。
- 測試頁面大多是本機的（`probe://a.test`、`probe://b.test`，由 app 的 scheme handler 提供，`/echo` 會記下 POST 的內容）。真實網站只用在一般瀏覽和記憶體測試。
- **怎麼看有沒有對齊：** 佔位元素塗成洋紅色（#ff00ff）。原生頁面沒蓋好，洋紅色就會露出來。用 `simctl io recordVideo` 錄影，再用 `tools/analyze-video.swift` 逐格數洋紅色的像素。

## 結果總表

| # | 項目 | 結果 |
|---|---|---|
| 1 | 位置同步：固定版面 | **可以**。工具列收合動畫（CSS transition 200 ms）每格都有回報，影片 0 格露出洋紅色 |
| 1 | 位置同步：介面區捲動 | `overlay` **慢 2–3 格**（拖曳時中位數差 26.7 pt）；原生頁面放進介面區捲動層（`scroll`）**0 格** |
| 1 | 位置同步：旋轉 | 佔位元素沒有 CSS 動畫時 **0 格露出**，新位置在旋轉開始後 22–26 ms 到；有動畫時旋轉過程中會露出 |
| 1 | 收起佔位元素（開分頁總覽） | 直接收會**閃 1–2 格**洋紅色（44 次裡 43 次）；app 晚 2 格才拿掉原生頁面就 **0 次**（8 次） |
| 2 | 鍵盤：網址列在上方 | **可以**，介面區不位移，0 格露出 |
| 2 | 鍵盤：網址列在下方 | 只用 `visualViewport` **不行**：WebKit 把整個介面區往上捲 388 pt，不是縮小版面。app 把介面區縮到鍵盤上面，加上編輯時收起佔位元素：**0 格露出** |
| 3 | 介面區和頁面之間切換焦點 | app 不處理會**壞**（點回網址列叫不出鍵盤）；app 在 focusin 時讓另一邊 blur 就**正常** |
| 4 | 新視窗 | `window.open`、`target=_blank`、`rel=opener`、POST 表單都**可以**；opener 的 `postMessage` 雙向通；POST 內容有送到（27 bytes）；`window.close()` 會觸發 `webViewDidClose`；沒有使用者操作的 `window.open` 被 WebKit 擋掉 |
| 5 | `takeSnapshot` 縮圖 | **快**：每頁 2–37 ms，7 頁合計 49–146 ms；沒顯示過、不在畫面上的頁面也拍得到 |
| 6 | 進度、標題、圖示、能否前進後退 | **可以**。進度由 app 限頻 100 ms；圖示要由 app 提供網址（CSP 擋外部圖片） |
| 6 | 滑動返回 | **可以**（`allowsBackForwardNavigationGestures`，模擬器上實際從左緣滑） |
| 6 | 捲動方向、收起工具列 | **夠順**。手指滑 3 次只出 3 個事件（down、up、top），回彈不會多出事件，影片 0 格露出 |
| 7 | 10 個分頁的記憶體 | 每個分頁大約 **100 MB**（各自一個網頁 process），10 頁合計 1.18 GB（模擬器的算法） |
| 8 | 網域細條 | 16 pt 夠看；可以順便放原生的載入進度線。網址列在下方又讓 WebKit 捲動介面區時，細條會被推出畫面 |
| — | 介面區 ⇄ 操作邏輯多一跳 | fetch 來回 0.14–0.16 ms，經過 JavaScriptCore 那一跳是 0.15–0.17 ms：**多一跳只多 0.01–0.02 ms** |
| — | `page.show` 切換分頁 | 1.7–6.4 ms，影片裡直接從舊頁換到新頁，沒有空白格 |

## 各項細節

### 1. 位置同步

追蹤腳本在 app 自己的 content world，插件的網頁看不到 `window.webkit`（有確認）。

腳本在這些時候量一次 `getBoundingClientRect()`：
- 捲動、resize、`visualViewport` 變化；
- transition 和 animation；
- MutationObserver、ResizeObserver。

量完之後的 0.3–1.2 秒內，每格（requestAnimationFrame）再量一次。資料沒變就不送。JS 送出到 app 設好位置大約 1.5 ms。

**固定版面（推薦）**：工具列固定，佔位元素 `position: fixed` 填滿剩下的空間，介面區本身不捲動。
- 工具列收合動畫：每個方向 12 次回報，差不多一格一次，JS 到 app 套用 2–4 ms。
- 影片每次動畫 15 格，**0 格露出洋紅色**。也就是說，佔位元素用 CSS 動畫改大小，原生頁面跟得上。

**介面區會捲動時**（`-layout scroll`，介面區上下有插件自己的內容）：

| 方法 | 拖曳式捲動 | 動畫捲動 | 影片 |
|---|---|---|---|
| `overlay`（兄弟 view，JS 回報位置） | 慢 3 格，中位數差 26.7 pt，最多 39 pt | 慢 2 格，最多 69.7 pt | 274 格裡 185 格露出 |
| `scroll`（放進介面區的 `scrollView`） | 0 格 | 0 格 | 0 格（只有一格 1 像素的雜訊） |

![overlay 模式跟不上捲動](screenshots/06-scroll-overlay-lag.png)

草案說「捲動時位置會慢一格」，實際是 2–3 格。但是把原生頁面放進介面區 WKWebView 的 `scrollView` 子 view 裡，就完全不會慢，因為兩者由同一個捲動層一起移動。

**旋轉**（`requestGeometryUpdate`，直轉橫、橫轉直）：

| 佔位元素 | 結果 |
|---|---|
| 沒有 CSS 動畫 | 新位置在旋轉開始後 22–26 ms 到。`overlay` 和 `pinned` 都是 0 格露出（只有 1 像素的雜訊） |
| 有 CSS 動畫（`top`/`bottom` 300 ms） | 旋轉開始後約 220 ms 才對齊。過程中有露出：`overlay` 11 格（一條細邊），`pinned` 20 格（最多 9 列像素） |

旋轉過程中，系統自己的旋轉動畫本來就會把 WKWebView 的內容拉扭（每個 app 都一樣）。

![旋轉時佔位元素有 CSS 動畫](screenshots/07-rotate-with-css-transition.png)

**收起佔位元素**（打開分頁總覽時，原生頁面要讓開）：

| 做法 | 閃洋紅色 |
|---|---|
| 插件收起佔位元素、畫總覽，app 收到回報就馬上拿掉原生頁面 | 44 次裡 43 次閃 1–2 格（整個頁面區） |
| 同上，但回報只在 requestAnimationFrame 送 | 還是閃（1 次） |
| **app 晚 2 格（兩次 requestAnimationFrame）才拿掉原生頁面** | 8 次 0 閃 |
| app 讓原生頁面 150 ms 淡出 | 5 次 0 閃（看起來像交叉淡入） |
| 插件先把總覽畫好，等兩格再收起佔位元素 | 4 次 0 閃 |

原因：腳本回報（script message）比 WebKit 把這一格畫好交給系統還早到 app。app 馬上拿掉原生頁面，螢幕上的介面區卻還是舊的那一格，就露出佔位元素。

這件事應該由 app 處理，不要讓每個插件自己記得「先畫再收」。

![直接收起：第 2 格整片洋紅](screenshots/04-overview-flash-hidefirst.png)

![app 讓原生頁面淡出](screenshots/05-overview-fadehide.png)

**從總覽回到分頁**（點縮圖，顯示另一個分頁）：兩種順序都試了，各跑 2 次。
- 先打開佔位元素再 `show`；
- 先 `show` 再打開佔位元素。

兩種都是從總覽直接換成選到的分頁：沒有洋紅色，也沒有閃一下舊分頁。

### 2. 鍵盤

**網址列在上方**：鍵盤出來時，`visualViewport` 高度從 912 變 524，介面區沒有捲動，佔位元素和原生頁面都不用動，0 格露出。

![網址列在上方](screenshots/08-kbd-top.png)

**網址列在下方，交給 WebKit**（`-keyboard web`）：
- WebKit 沒有縮小介面區的版面，而是把整個介面區往上捲 388 pt。這時 `scrollY`、`visualViewport.offsetTop` 都是 388，`innerHeight` 還是 912。
- 用 `innerHeight - vv.height - vv.offsetTop` 算鍵盤高度會得到 0，所以「用 `visualViewport` 把下方工具列推到鍵盤上」**沒有作用**。工具列本來就被 WebKit 捲上來了。
- 原生頁面要跟著整個介面區上移（位置要用 `scrollY` 和介面區的 contentOffset 算，不能只看 `visualViewport`）。對齊了，但整個畫面上移 388 pt，頁面上半部和網域細條都被推出螢幕。

![網址列在下方、交給 WebKit：整個版面被推上去](screenshots/09-kbd-bottom-web.png)

**網址列在下方，app 把介面區縮到鍵盤上面**（`-keyboard native`）：
- app 用 `keyboardLayoutGuide` 縮介面區。最後的狀態是對的：沒有捲動，佔位元素變矮。
- 但鍵盤升起的動畫裡，WebKit 先捲了一下，介面區才縮小，有 **17 格（約 240 ms）** 對不齊。

![介面區縮小時的鍵盤動畫](screenshots/10-kbd-bottom-native-anim.png)

**加上「編輯網址時收起佔位元素」**（`-collapseOnEdit 1`，Safari 也是這樣，編輯時整頁顯示建議清單）：

| 鍵盤 | 結果 |
|---|---|
| `native` | 鍵盤升起、收下整段 **0 格露出**（105 格） |
| `web` | 編輯時正常；按完成、鍵盤收下時，WebKit 把介面區捲回來的那 340 ms，螢幕最上方（狀態列後面）露出 34 pt 的佔位元素 |

![推薦：介面區縮到鍵盤上面＋編輯時收起佔位元素](screenshots/11-kbd-bottom-native-collapse.png)

![交給 WebKit 時，鍵盤收下的過程](screenshots/13-kbd-bottom-web-collapse-dismiss.png)

`-keyboard native` 時，點頁面裡的輸入框也正常：介面區縮小，網址列在鍵盤上面，輸入框看得到（[截圖](screenshots/12-kbd-bottom-native-pageinput.png)）。

### 3. 焦點

兩個 WKWebView 各有自己的焦點。

**app 不處理時：**
- 從網址列點到頁面裡的輸入框：鍵盤留著，只換類型。但介面區只收到 window 的 blur，沒有 focusout，網址列仍然是 `activeElement`。
- 再點回網址列：鍵盤收起來，網址列有選取範圍卻沒有鍵盤，再點一次也沒用。

![點回網址列叫不出鍵盤](screenshots/14-focus-bug-no-keyboard.png)

**app 處理後**（`-focusFix 1`）：一邊收到 focusin，app 就在另一邊（用 app 的 content world）把 `document.activeElement` blur 掉。
- 兩個方向都正常。
- 鍵盤留著、換類型。
- 介面區也收到 focusout。

這件事插件做不到（插件碰不到頁面），要由 app 做，不需要接口。

### 4. 新視窗

設定是 `javaScriptCanOpenWindowsAutomatically = false`。

app 在 `createWebViewWith` 裡，用 WebKit 給的 configuration 當場建立新頁面並回傳，再發 `newWindow` 事件給介面區。介面區決定 `show`（新分頁）或 `close`（擋掉）。

| 情況 | 結果 |
|---|---|
| `window.open` | 建立；`show` 成新分頁；opener 的 `postMessage` 收到，回覆也收到；`window.close()` 觸發 `webViewDidClose` → 介面區關掉它、回到原頁；原頁看到 `closed = true` |
| `target=_blank` | 建立，沒有 opener（noopener）；`window.close()` 照樣觸發 `webViewDidClose` |
| `target=_blank rel=opener` | 有 opener，`postMessage` 通 |
| `target=_blank` 的 POST 表單 | `createWebViewWith` 拿到的 request 是 POST、27 bytes。新頁面送出時 body 在 `httpBody`（不是 stream），頁面顯示 `POST greeting=hello&token=abc123` |
| 1.5 秒後才 `window.open`（沒有使用者操作） | WebKit 擋掉，`createWebViewWith` 不會被叫 |
| `window.open(..., 'noopener')` | 建立，沒有 opener |
| 介面區收到後馬上 `close`（擋掉） | 原頁看到 `closed = true` |
| 開彈出視窗時原頁退到背景（從 view 拿下來） | `postMessage` 照樣通 |
| **真的用手指點** `window.open` 的按鈕 | 和腳本點的結果一樣（[截圖](screenshots/15-popup-real-tap.png)） |

`navigationAction.navigationType` 對 `window.open` 是 -1（other），`targetFrame` 是 nil。

WebKit 要求 `createWebViewWith` 同步回傳。回傳之後，介面區再花幾毫秒決定要不要顯示，這樣沒問題。

### 5. 縮圖

`takeSnapshot`（`WKSnapshotConfiguration.snapshotWidth`），JPEG 編碼：

| 項目 | 數字 |
|---|---|
| 每頁 | 2–37 ms；編碼 1–11 ms（第一次 73 ms） |
| 7 頁 | 合計 49–146 ms |
| 總覽從按下到圖片全部載完 | 99 ms |
| 寬 180 pt | 540×1003 px（3 倍），127 KB |
| 寬 90 pt | 43 KB |
| 寬 360 pt | 305 KB，編碼 36 ms |
| 目前顯示中的頁面，`afterScreenUpdates = true` | 20 ms |

- 從沒顯示過、從 view 拿下來的頁面也拍得到。
- 縮圖由 app 用 `ext://.../api/thumb/<頁面>` 提供給介面區，不經過操作邏輯傳 base64。

![分頁總覽](screenshots/01-overview.png)

### 6. 導覽狀態、手勢、捲動事件

用 KVO 觀察 `estimatedProgress`、`title`、`url`、`isLoading`、`canGoBack`、`canGoForward`。

| 情況 | 數字 |
|---|---|
| 慢慢載入的頁面 | progress 10 次、title 3 次、loading 2 次。送給介面區 17 次，限頻（100 ms）擋掉 2 次 |
| 真實的維基百科頁面 | progress 7 次、title 2 次，送 13 次 |
| 按上一頁 | 介面區點按鈕到 app 1.0 ms；app 呼叫 `goBack` 到 `canGoForward` 的 KVO 16 ms；再到介面區按鈕亮起約 8 ms |

**圖示：**
- app 在頁面裡（app 的 content world）讀 `<link rel=icon>`，自己下載（維基百科是 2734 bytes），再用 `ext://.../api/favicon/<頁面>` 給介面區。
- 介面區直接載外部圖片會被 CSP 擋（有收到 `securitypolicyviolation`）。

![真實網站：網址列、圖示、網域細條](screenshots/02-navstate-real.png)

**滑動返回**：`allowsBackForwardNavigationGestures = true`。在模擬器上從左緣往右滑，頁面回到上一頁，前進按鈕亮起。原生頁面蓋在介面區上面，手勢直接給它，不用插件做任何事。

**捲動方向**：
- 觀察分頁 WKWebView 的 `scrollView.contentOffset`，累積超過 24 pt 才算一個方向。
- 只算手指拖曳或慣性中的移動，超出內容範圍（回彈）的不算。到頂端時送 `top`。
- 程式捲動時，KVO 一秒約 76 次，原始方向只翻轉 1 次，送出 2 個事件。第一個事件在開始捲動後 132 ms。
- 手指滑 3 次（往下、往上、快速甩回頂端）剛好 3 個事件：`down`、`up`、`top`，事件到介面區不到 2 ms。
- 介面區收起、打開工具列，影片 291 格 0 格露出。

### 7. 記憶體

10 個真實網站：維基百科、Apple、GitHub、MDN、Hacker News、BBC、WebKit、Python、W3C、維基百科。背景分頁從 view 拿下來，數字是 macOS 的 `footprint` 量模擬器裡的 process：

| 分頁數 | app | GPU | Networking | 網頁 process | 合計 |
|---|---|---|---|---|---|
| 0（只有介面區） | 20 MB | 53 MB | 46 MB | 1 個，61 MB | 180 MB |
| 1 | 20 | 55 | 50 | 2 個，156 | 281 MB |
| 5 | 23 | 63 | 53 | 6 個，543 | 682 MB |
| 10 | 26 | 64 | 46 | 11 個，1043 | 1179 MB |

- 每個分頁一個網頁 process，各 60–186 MB，平均約 100 MB。
- 過程中沒有 process 被收掉。
- 這是模擬器的算法，真機會不同（沒驗證）。草案說「頁面數有上限、背景頁面可以丟掉內容（`discarded`）」，這個數字支持要這樣做。

### 8. 網域細條

- 原生的細條高 16 pt，在子瀏覽器區塊最上緣。
- 顯示鎖頭或警告圖示加網域，例如鎖頭加 `en.wikipedia.org`；`probe://` 這種不是 HTTPS 的顯示警告。
- 細條下緣有一條 1.5 pt 的原生載入進度線。

和插件的網址列一起看，網域會出現兩次，但細條很小，不太佔位置（截圖 02、03）。

工具列收起時細條留著（防偽要求），在狀態列下面。唯一的問題是網址列在下方又交給 WebKit 處理鍵盤時，細條會跟著整個介面區被推出螢幕。這也是要用 `-keyboard native` 的理由之一。

![網域細條](screenshots/03-domain-strip.png)

### 介面區 ⇄ 操作邏輯的延遲

都是 300 次平均，或由原生計時的來回。

| 路徑 | 時間 |
|---|---|
| script message 來回（參考） | 0.103 ms |
| 介面區 fetch 自己的來源，app 直接回 | 0.14–0.16 ms |
| 同上，經過 JavaScriptCore 那一跳 | 0.15–0.17 ms |
| 那一跳本身 | 中位數 0.016 ms |
| app 發事件 → 介面區收到 → fetch 回 app（沒有那一跳） | 中位數 0.14 ms |
| 同上（有那一跳） | 中位數 0.15 ms |

結論：多一跳只多 0.01–0.02 ms。和一格的 16.7 ms 比可以不計。真機會慢幾倍，但應該還是遠小於一格（沒驗證）。

用一條持續的 fetch 回應（NDJSON）送事件，在 `WKURLSchemeHandler` 上可以用。`EventSource` 在自訂 scheme 上能不能用沒試。

## 對草案接口的建議

對應 `docs/architecture-next.md` 第 10 節「子瀏覽器區塊」和第 8 點「做分頁還缺的接口」。

### 要改的說法

| 草案現在寫的 | 改成 |
|---|---|
| 「捲動時位置會慢一格，佔位元素最好是固定位置」 | 介面區捲動時，原生頁面當兄弟 view 會**慢 2–3 格**。改成：app 把原生頁面放進介面區的捲動層，就**不會慢**；固定版面加 CSS 動畫收工具列也跟得上。仍然建議固定版面 |
| 「網址列放下方要用 `visualViewport` 跟著鍵盤移，要實驗」 | `visualViewport` **沒用**：WebKit 是把整個介面區捲上去，不是縮小版面。改成：app 提供「鍵盤出來時把介面區縮到鍵盤上面」，網址列在下方的插件要用它，而且編輯時收起佔位元素 |
| 「打開總覽時要先把頁面從佔位元素拿下來，或把佔位元素收起來」 | 照做會閃 1–2 格。改成：**app 在佔位元素消失（hidden、`display:none`、大小為 0、從 DOM 移除）或 `page.show(null)` 時，晚 2 格才拿掉原生頁面**（或淡出 150 ms）。插件不用管順序 |
| 「切換分頁的動畫用縮圖在介面區做，做完再 `show`」 | `show` 本身 1.7–6.4 ms，沒有空白格，可以直接用 |

### 接口

| 接口 | 建議 |
|---|---|
| `page.show(surface)` | 照草案，已驗證。原本在上面的頁面從 view 拿下來，照樣執行、能 `postMessage`、能拍縮圖。加 `page.show(null)` 或 `surface.clear()` 讓佔位元素空著（例如總覽時），適用上面「晚 2 格」的規則。`web.open` 不給 `surface` 就是背景頁面，從沒顯示過也能用 |
| `newWindow` 交出頁面 | 照草案（`"web": { "windows": "tabs" }`），已驗證：opener、雙向 `postMessage`、POST 表單內容都在，`close` 就是擋掉。事件建議帶 `{ page, opener, url, method }`。`method` 讓插件知道這頁不能「重新載入一次」：POST 表單只有這次 request 帶著 body。沒有使用者操作的彈出視窗 WebKit 已經擋掉 |
| `closed` | 照草案，已驗證，來自 `webViewDidClose`（有 opener、沒有 opener 的 `target=_blank` 都會來）。事件帶 `{ page, opener }`。app 已經把頁面從佔位元素拿下來，插件決定接著顯示哪一頁（例如 opener） |
| `page.snapshot({ width })` | 照草案，很快。建議加 `scale`（預設 2，3 倍的 540 px 對總覽太大）和 `quality`。回傳 `{ url, width, height }`，`url` 是 app 提供的 `ext://` 網址，不要經過操作邏輯傳 base64。背景頁面也拍得到 |
| `favicon` | 只能給 app 提供的網址（介面區的 CSP 擋外部圖片，這是對的）。app 從頁面讀出 `<link rel=icon>`、自己下載 |
| `progress` | 在 `navigation` 事件裡，app 限頻 100 ms。網域細條自己有原生進度線，插件可以不畫 |
| `web.open({ gestures })` | `backForward`（滑動返回）已驗證，開了就能用。`refresh`（下拉重新整理）沒試 |
| `scroll` 事件 | 已驗證夠順。建議 `{ page, dir: "up" \| "down" \| "top" }`；app 只算手指和慣性、不算回彈，累積 24 pt 才送。插件收到就用 CSS 動畫改工具列和佔位元素，原生頁面跟得上 |
| 鍵盤（新的，宣告或 `ui` 設定） | 例如 `"ui": { "keyboard": "resize" \| "pan" }`。`resize`：app 把介面區縮到鍵盤上面，網址列在下方用這個。`pan`：WebKit 預設，網址列在上方用這個就好 |

### app 自己要做的（不需要接口）

- 追蹤腳本放在 app 自己的 content world。
- 焦點：一邊 focusin 時，另一邊 blur。
- 佔位元素消失時晚 2 格才拿掉原生頁面。
- 介面區會捲動時，原生頁面放進它的 `scrollView`。
- 鍵盤出來時，算原生頁面位置要用介面區的 contentOffset 加上 `scrollY`，不能只看 `visualViewport.offsetTop`（實驗中途算錯過一次）。
- 寫給插件作者的建議：
  - 旋轉時不要讓佔位元素的大小有 CSS 動畫。可以只在收工具列時加 transition；或者 app 在旋轉期間替它關掉（沒試）。
  - 網址列在上方最簡單；放在下方就要用 `keyboard: "resize"`，而且編輯時收起佔位元素。
  - 每個插件的頁面數要有上限，背景頁面要能 `discarded`（每頁約 100 MB）。

## 沒有驗證的

- **真機**：所有延遲、記憶體、動畫格數都是模擬器跑在 Mac 上的數字。120 Hz（ProMotion）的一格只有 8.3 ms，「慢 2–3 格」在真機上可能不同。
- **其他 iOS 版本**：只跑了 iOS 27.2。專案最低是 iOS 17.0，iOS 17、18、26 都沒跑。
- **iPad**：分割畫面、Stage Manager、外接鍵盤、橫向的鍵盤都沒試（這個實驗只做 iPhone）。
- **沒試的功能**：下拉重新整理、原生頁面上的長按選單、文字選取、在頁面中尋找。
- **VoiceOver**：兩個 WKWebView 疊在一起，朗讀順序沒試。
- **process 被收掉**：網頁 process 被系統收掉（`webViewWebContentProcessDidTerminate`）、`discarded` 再重新載入、用 `interactionState` 還原上一頁紀錄，都沒做。
- **背景頁面放很久**：從 view 拿下來的頁面放幾分鐘以上，計時器會不會被降速，沒量。
- **`scroll` 模式**：「原生頁面放進介面區捲動層」只用程式捲動量過，沒用手指捲介面區。這做法依賴 WKWebView 的 `scrollView` 可以放別的子 view；目前正常，但 WebKit 以後改內部結構可能受影響。
- **真實網站的彈出視窗登入和付款**（OAuth 之類）：只用本機測試頁驗證 opener 和 POST。
- **`EventSource`** 在自訂 scheme 上能不能用。
- **淡出做法（`-fadeHide`）**：只看了沒有洋紅色，沒看手感。

## 怎麼跑

需要 xcodegen、Xcode，以及名為 iPhone Air 的模擬器（UDID 寫在 `tools/` 裡，可以用 `PROBE_UDID` 換）。

```sh
cd Experiments/SurfaceProbe
export PROBE_DERIVED_DATA=/某個/不在這個資料夾裡/的路徑
tools/build.sh                                   # xcodegen + xcodebuild
python3 -I tools/run.py NAME [--video] [--timeout 120] -- -scenario overview -delayHide 1
```

`--` 後面每個參數要分開傳。zsh 的 `$args` 不會自動拆字，曾經因此整批跑成預設設定。

`run.py` 會安裝、啟動、等 app 跑完，再把結果放到 `results/NAME/`：`report-*.json`、`live.jsonl`、`run.json`，有 `--video` 時還有 `video.mp4`。app 要截圖或量記憶體時，會在 Documents 放 `host-*` 檔案，由 `run.py` 處理。

逐格數洋紅色的工具要先編譯：

```sh
swiftc -O tools/analyze-video.swift -o /tmp/analyze-video
/tmp/analyze-video results/NAME/video.mp4 out.json [x,y ...]   # x,y：要記錄顏色的像素
```

**啟動參數**（都是 `-名稱 值`）：

| 參數 | 值 | 說明 |
|---|---|---|
| `-scenario` | `bridge` `scroll` `collapse` `rotate` `newwindow` `snapshot` `navstate` `switch` `scrollevents` `memory` `overview` `idle` `all` | 自動跑的項目，可以用逗號接多個；`all` 是 bridge 到 scrollevents 七項；不給就是手動操作 |
| `-mode` | `overlay`（預設）`scroll` `pinned` | 原生頁面怎麼疊 |
| `-layout` | `fixed`（預設）`scroll` | 介面區固定或會捲動 |
| `-urlbar` | `top`（預設）`bottom` | 網址列位置 |
| `-keyboard` | `web`（預設）`native` | `native`：app 把介面區縮到鍵盤上面 |
| `-vv` | `1`（預設）`0` | 介面區用 `visualViewport` 移下方工具列 |
| `-collapseOnEdit` | `0`（預設）`1` | 編輯網址時收起佔位元素、顯示建議清單 |
| `-strip` | `1`（預設）`0` | 網域細條 |
| `-hop` | `1`（預設）`0` | 請求和事件經過 JavaScriptCore 那一跳 |
| `-background` | `detach`（預設）`hidden` `behind` | 背景分頁放哪（結果都是用 `detach` 量的） |
| `-transition` | `1`（預設）`0` | 佔位元素和工具列的 CSS 動畫 |
| `-trackerSync` | `1`（預設）`0` | 事件發生時馬上回報，或只在 requestAnimationFrame 回報 |
| `-delayHide` | `0`（預設）`1` | 佔位元素消失時 app 晚 2 格才拿掉原生頁面 |
| `-fadeHide` | `0`（預設）`1` | 改成淡出 150 ms |
| `-ovorder` | `hide-first`（預設）`draw-first` | 插件開總覽的順序 |
| `-closeorder` | `unhide-first`（預設）`show-first` | 插件關總覽的順序 |
| `-focusFix` | `0`（預設）`1` | app 處理兩個網頁之間的焦點 |
| `-autoPopups` | `0`（預設）`1` | `javaScriptCanOpenWindowsAutomatically` |
| `-sites` | 預設真實網站，`local` | `memory` 用哪些網站 |

**檔案：**

| 路徑 | 內容 |
|---|---|
| `Sources/Controller.swift` | 介面區、分頁、疊放、鍵盤、焦點、介面區的 API |
| `Sources/Surface.swift` | 回報解析、網域細條、分頁、JavaScriptCore 那一跳 |
| `Sources/Schemes.swift` | `ext://`（介面區，有 CSP）和 `probe://`（測試頁）的 scheme handler |
| `Sources/Scenarios.swift` | 自動跑的項目 |
| `WebRoot/app/` | app 的追蹤腳本、分頁裡 app 的腳本 |
| `WebRoot/ui/` | 插件的網頁（網址列、分頁總覽） |
| `WebRoot/pages/` | 測試頁 |
| `results/` | 每次跑的原始結果；`interactive/` 是手動操作的截圖、紀錄和影片 |
| `screenshots/` | 這份說明用的截圖 |
