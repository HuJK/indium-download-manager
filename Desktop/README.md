# 桌面版的 app（Windows、Linux）

藍本是 Mac 版（`App/Mac`、`App/UI`）。使用者定的（2026-12-26）：畫面用 Compose Multiplatform 加
[compose-macos-26-ui](https://github.com/NucleusFramework/compose-macos-26-ui)（MIT），要和 Mac 版長得一樣或很像；
元件有問題時先查是誰的錯，是那個庫的錯就 fork 出來修，app 改用我們的 fork。

```
App/（Kotlin）      畫面。收到什麼就畫什麼，使用者做的事送回去
   │  JSON：Core.call（Swift 到 Kotlin）、Core.send（Kotlin 到 Swift）
Core/（Swift）      Indium.exe：Bridge、Screens、Commands、DesktopPlatform（Platform）、Surroundings
   │
Packages/DMApp      共用的 app（連結進 Core/，和 Apple 的 target 一樣直接編），外殼是 DesktopShell
```

這份文件補的，還沒確認：

- **程式本身是 Swift 的**（`Indium.exe`），在自己的行程裡啟動 Java 給畫面用。這樣第一條執行緒就是 Swift 的主執行緒，
  `@MainActor` 和 `Thread.isMainThread` 才會對；由 Java 啟動的話不會。
  Windows 的安裝檔裡它是 `indium_app.dll`，由很小的 `Indium.exe` 載入到同一個行程（`Windows/README.md`）。
- **畫面有自己的執行緒**，所以兩邊都不等對方：Kotlin 送出去的事沒有回傳值，Swift 送來的內容排到畫面的執行緒上才換。
  唯一的例外是查文字（`Core.text`），任何執行緒都能查。
- 每個畫面是一個值（`Core/Sources/Indium/Screens.swift`、`App/…/Values.kt`），讀到的東西變了就重算，內容不同才送，最多每 80 毫秒一次。
- 視窗按鈕在右上角，照 Windows 的習慣。Mac 選單列裡的功能放在工具列的「⋯」和側欄最下面的「設定」。
- 設定、防火牆、來源、插件的頁面和新增下載的表單由 Swift 描述成一列一列（`Core/…/Pages`，從 Android 線拿來的），Kotlin 只有一份程式把它畫成 Mac 的樣子
  （`ui/Form.kt`）。加一個設定只要改 Swift。
- 關掉主視窗就是結束程式；有下載在跑會先問（和 Mac 的「結束」一樣），下次開啟會接著抓。
- 英文字型用 Inter（OFL）。蘋果的字型和 SF Symbols 不能用在別的系統；圖示用 Lucide，和 Android 線同一張表（`ui/Symbols.kt`）。

- 再開一次程式不會有第二個：東西交給正在跑的那個，它到前面來。
- 欄寬、欄的順序、藏起來的欄和視窗大小會記住；視窗位置不記（換了螢幕可能會開在看不到的地方）。
- 通知用系統匣的圖示發，通知在的時候才有。工作列的進度條變黃表示有事要使用者處理。
- 沒有網頁引擎的時候（沒有先跑 `Windows/scripts/get-webview2.sh` 等腳本就編），要用到網頁的插件會說「這個版本不支援」。
- 網頁引擎有的地方用 `HAS_WEB` 編（Linux 一定有）。Windows 的是 `Packages/DMWebView2`，做法見 `Windows/README.md`。

## 元件庫的問題，和現在怎麼處理

| 問題 | 誰的 | 處理 |
|---|---|---|
| Esc 不會關選單和對話框 | Nucleus（視窗庫，2.5.2 和 3.0 都是） | 在我們的視窗裡接上（`ui/Keys.kt`），不用 fork |
| 選單的文字不用視窗的字型 | compose-macos-26-ui | 我們放進去的文字自己指定（`ui/Kit.kt`） |
| 側欄的項目沒有數字、表格是卡片的樣子 | 沒有這個功能 | 自己畫（`MainWindow.kt`、`TaskTable.kt`） |
| 按鍵時焦點剛好切走（Alt+Tab、Win 鍵），或輸入法剛好有反應，視窗就永遠卡死 | Nucleus 2.5.2 裡的 tao（只有 Windows） | 用 2.5.18（`App/build.gradle.kts`）；元件庫自己要的是 2.5.2 |
| 程式正忙時按 `Ctrl+N`，常常只當成 N（`Ctrl+V` 等也是） | Nucleus 2.5.18（只有 Windows）：處理按鍵時才問 Ctrl 現在還有沒有按著 | 它問的那個函式換成我們的（`Core` 的 `java.c`：`indium_window_keys`），不用 fork |
| 貼上後馬上打字，貼上的不見；打字後馬上按退格，沒有作用（電腦忙時一般手速也會） | Compose 的 `BasicTextField`：下一個按鍵從已經畫出來的內容接著算 | 貼上和退格由我們寫進去，畫好之前按的鍵先收著（`ui/Keys.kt` 的 `Early`、`ui/Kit.kt` 的 `Field`） |
| 網頁裡打不出字（只有 Linux）；網址列打的字也進到網頁裡 | Nucleus 2.5.18 裡的 tao：每個按鍵先問自己的輸入法，留下它收的。3.x 修了前一半 | 視窗留下的按鍵補給網頁（`DMWebKitGTK` 的 `support.c`）；有欄位在收字、或有東西蓋著網頁時，鍵盤歸畫面（`ui/WebPage.kt`、`Keys.writes`），不用 fork |
| 視窗縮小時，畫面裡的 `LaunchedEffect` 也停住，要等再畫才動（Linux；Windows 看事件的先後） | Nucleus | 縮小時也要做的事放在 `Dispatchers.Main`（`SaysWhenInFront`） |
| 不能縮小視窗的 Wayland 桌面（sway）上，按了縮小鈕，畫面就停在那一刻 | Nucleus：以為已經縮小了 | 半秒後視窗還在前面就告訴它沒有縮小（`StaysDrawn`） |
| 元件庫的 `LocalWindowActive` 永遠是真的，不知道視窗在不在前面 | compose-macos-26-ui | 由 Compose 的 `isWindowFocused` 給它（`IndiumTheme`） |
| 視窗庫結束時直接結束整個行程 | Nucleus | 不用它的結束，由 Swift 存好再結束 |

## 測試

- `App` 的 `gradle pictures`：用假資料把每個畫面畫成圖，和 Mac 版的截圖並排比。
- `App/src/test/…/Stage.kt`：真的 Swift 核心和真的畫面，但沒有視窗；照腳本點擊、打字、下載，畫成圖。
  沒有人登入的電腦（例如用 SSH 進去）開不了視窗，只能這樣測。
  它不經過 `Main.kt`，所以視窗本身的錯測不出來：那裡要開真的視窗才算測過。

## 還沒做

| | Windows | Linux |
|---|---|---|
| `indium:` 連結和 `.torrent` 檔的關聯、安裝程式 | 有（`Windows/README.md`） | 有（`LinuxApp/README.md`） |

快速查看、把檔案拖出去，兩邊都還沒有。

Windows 上要有真的視窗才看得到的，2026-12-29 在虛擬機看過了（`Windows/README.md`）；還沒看過的是在插件的網頁上打字、游標的形狀。Linux 用 `LinuxApp/scripts/app.sh` 在虛擬螢幕上看過。
