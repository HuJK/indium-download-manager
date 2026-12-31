# 架構

這份文件記錄 v0.1 起的設計決定（目前 v0.4）。市場格式和信任模型另見 [market.md](market.md)。
「市場」在介面、市場網頁和 README 上叫「插件目錄」（使用者 2026-12-22 定）；文件和程式裡的名稱照舊叫市場（market）。
這裡和程式註解提到的「規劃文件」「plan section」，指的是沒有公開的設計筆記。

## 總覽

```
┌──────────── App（SwiftUI）────────────┐
│ 下載 │ 插件（+ 開市場）│ 設定             │
├───────────────────────────────────────┤
│ AppModel：插件、市場、PluginService      │
│ TaskCoordinator：任務、選引擎、子任務      │
├──────────┬──────────┬─────────────────┤
│ 插件網頁  │ 操作邏輯  │ 插件的瀏覽器      │
│ WKWebView │ QuickJS  │ RichBrowser     │
│ ext://    │ resolve  │ （分頁、攔截下載）│
├──────────┴──────────┴─────────────────┤
│ 引擎：URLSession（背景）                 │
│       libcurl・WebKit・libtorrent・ed2k  │
│       插件的引擎：共用的 Gopeed、JS、WASM  │
│       守護進程：QuickJS、Linux 容器         │
│       （等子任務時不用前景）               │
└───────────────────────────────────────┘
```

程式分成這幾塊：

- `Packages/DMKit`：跨平台的 core，不用任何 Apple 專屬的框架，在 macOS 和 Linux 上都能用 `swift test` 測試。平台的差異經過它定義的接口。
  - `DMCore`：任務模型、儲存、任務協調器（`TaskCoordinator`）和選引擎的規則（`EngineSelector`）、插件 manifest、網址規則、網路權限；
    插件格式第二版和 Gopeed 轉換（`GopeedConversion`）；
    傳輸引擎的接口（`DownloadEngine`、只能前景的 `ForegroundOnlyEngine`）；
    HTTP 用戶端接口（`HTTPTransport`，見下面「HTTP 用戶端接口」）和它的 URLSession 實作；以接口為底的下載引擎（`HTTPDownloadEngine`）
  - `CQuickJS` + `DMRuntime`：JS 執行環境、插件的操作邏輯（`OperationLogicHost`）和引擎（`PluginTaskEngine`、`PluginDaemonEngine`、`GopeedEngine`）、
    程式和 app 之間的函式（`Program/`）、Gopeed 相容層；網頁的接口（`PluginWebPageProvider`）、媒體的接口（`MediaCore`）
  - `DMWasm`：WASM 環境（`WasmProgram`）和腳本的底層連線（`HostSockets`），底下是 `Wasm/host`（Rust，Wasmtime）編成的
    `Binaries/IndiumWasm.xcframework`（`Wasm/build.sh` 產生）
  - `DMLinux`：Linux 環境（`LinuxProgram`、`LinuxEnvironment`），底下是 ish-arm64 分支編成的
    `Binaries/IndiumLinux.xcframework`（`Linux/build.sh` 產生，只有 iOS 和 macOS）
  - `DMMarket`：市場索引、簽章、插件包。簽章在 Apple 上用 CryptoKit，其他平台用 swift-crypto。
  - `DMSniff`：本機代理的接口（`LocalProxy`）和各平台一樣的部分：HTTP 的讀寫、接手的規則、cookie 的保管區。
  - `DMTestSupport`：只給測試用的本機 HTTP 伺服器，和 HTTP 用戶端接口、下載引擎的共用測試案例（DMKit 和 DMCurl 都跑同一套）。
- `Packages/DMCurl`：HTTP 用戶端接口的 libcurl 實作（`CurlTransport`）。Android、Windows、Linux 上是主要的 HTTP 用戶端，用系統的 libcurl；
  iOS 上給帶代理、指紋或略過憑證檢查的請求用，連的是 `Vendor/IndiumCurl.xcframework`（見「iOS 上的 libcurl」）。
- `Packages/DMApple`：Apple 轉接層，用 Apple 的框架實作上面的接口：背景 URLSession 引擎（`URLSessionEngine`）、
  WKWebView 頁面（`PluginWebPages`）、HLS 用的解密（`AppleStreamTools`）、Keychain（`KeychainSecrets`）、本機代理（`DMProxy`）。
- `Packages/DMApp`：App 裡和平台無關的邏輯，見下面「App 的四層」。
- `Packages/TorrentKit`：BitTorrent 引擎（libtorrent），見 [TorrentKit/README.md](../Packages/TorrentKit/README.md)。
- `Packages/DMMedia`：媒體核心，FFmpeg 的 ffmpeg 和 ffprobe（見「媒體核心」）。兩個版本都有。
- `Packages/Ed2kKit`：ed2k 引擎（njMule 的 `njmule-engine`，Rust），見「ed2k」。只有完整版。
- `Packages/NativeGate`：自己開檔、自己連線的函式庫和 app 之間的關卡，見「開檔關卡」。
- `App/`：畫面，和接上 Apple 系統的部分。`UI` 是 iPhone、iPad、Mac 共用的，`iOS`、`Mac` 是各自的，`Apple` 是三個都用的系統功能。

### Alpha

現在是 alpha 版（使用者 2026-12-29 定）。到它結束為止：

- 存起來的格式、檔案的位置要改就直接改，不寫升級的程式，也不測。更新之後設定和任務可能要重來。
- 插件的 API 怎麼改都是 `1.0.0`（見「插件」的「API 版本」）。

標記在 `BuildFlavor.stage`，「關於」和閃退紀錄寫成「0.4.1 alpha」；拿掉那一行的值就是結束。
Indium SE 不標：App Store 不收測試版（審查指南 2.2）。版本本身（`MARKETING_VERSION`）只有數字：App Store、deb、rpm 只收數字，
插件的 `minAppVersion` 也用它比。GitHub 的 tag 寫成 `v0.4.1-alpha`，並標成 Pre-release。

### App 的四層

使用者 2026-12-26 定：一份程式碼要能編出五個平台（iOS、macOS、Android、Windows、Linux），接口照 iOS 的樣子訂；手機和電腦的邏輯分開，因為電腦是多視窗。

```
 畫面        App/UI、App/iOS             App/UI、App/Mac
             ─────────────────────      ─────────────────────
 殼          DMApp/Mobile（單視窗）      DMApp/Desktop（多視窗）
             ─────────────────────────────────────────────────
 視窗的零件   DMApp/Window：一個瀏覽器視窗、新建任務的表單、一個詢問
             ─────────────────────────────────────────────────
 核心        DMApp/Core：任務、插件、插件目錄、代理、嗅探、帳號、MSE 錄製
             ─────────────────────────────────────────────────
 平台        Platform（Core/Platform.swift）← App/Apple/ApplePlatform.swift
```

- **核心**不知道有視窗。要讓使用者看到什麼時交給殼（`Shell`）。
- **殼**決定東西出現在哪裡：

  | | 手機的殼（iPhone、iPad） | 電腦的殼（Mac） |
  |---|---|---|
  | 插件 | 一次一個，全螢幕 | 每個插件自己的視窗，可以同時開 |
  | 新建任務 | 一次一個，其他的排隊 | 屬於要求它的那個視窗 |
  | 訊息 | 一條橫幅 | 出現在發生的那個視窗 |
  | 設定 | 一頁 | 自己的視窗（`⌘,`） |
  | 下載 | 進背景時暫停，或用背景許可 | 關掉視窗照樣下載，結束 App 才停 |

- **平台**：`Platform` 是一個平台要提供的東西（網頁、代理、下載引擎、金鑰、播放檔案…）。iOS 和 Mac 只是轉交給系統，意思不用轉換。
- `DMApp` 不 import 任何 Apple 專屬的框架，在 Linux 上編得過（`swift:6.4-noble`）。Apple 的 target 直接編這個資料夾，所以和 `App/` 是同一個 module；iOS 不編 `Desktop`，Mac 不編 `Mobile`。

## 插件的四區

所有插件都照這個模型（使用者 2026-12-23 定，設計見 architecture-next.md 第 0 節）。

```
 UI 邏輯 ───「創建任務」請求───→ 新建任務視窗 ───使用者同意───→ Task 邏輯
 （畫面、瀏覽器、解析）              ↑                       （下載、回報、存檔）
     │                        使用者自己新建                         │
     └────────────── 設定（key/value，兩邊都能存取，存檔時通知）──────────────┘
```

| 區 | 做什麼 | 誰呼叫誰 | 插件裡的位置 |
|---|---|---|---|
| Task | 宣告認得什麼、要收的參數；回答一個網址或檔案要不要收、裡面有哪些檔案；處理任務 | 插件 → app：回報進度、檔案、狀態。app → 插件：創建、暫停、繼續、刪除 | `engine`（守護進程是 `runtime`），沒寫就交給內建引擎或別的插件的 |
| UI | 給使用者操作，產生「創建任務」請求。宣告用 webview 或 richwebview | 插件 → app：控制瀏覽器、創建任務。app → 插件：瀏覽器事件、頁面的請求 | `operation`（操作邏輯、介面的網頁、瀏覽器） |
| Setting | 宣告要使用者填的欄位 | 兩邊都能讀，存檔時通知有註冊的那邊 | `settings`；插件自己的狀態放 `indium.storage` |
| UserScript | 宣告要放進網頁的腳本 | 腳本在網頁裡跑，`GM_*` 呼叫 app | `operation.scripts`；只有這一區的是 BrowserScript（`type: "script"`），相容油猴的腳本 |

- Task 的後端可以是 native、quickjs、wasm、linux。native 只有 app 內建的引擎，插件不能帶。
- 任務型插件的各區是互相隔離的程式碼。守護進程型是三條路徑（Task、UI、設定）都交給它，由它自己分配。
- 請求不管是哪個插件或使用者送的，都經過同一個視窗；`GM_download` 也是。

### Task 的沙盒

Task 邏輯是沙盒裡的程式，圖靈完全，在沙盒內做什麼都可以。和沙盒外的互動只有五種（使用者 2026-12-23 定）：

| 互動 | 範圍 |
|---|---|
| 事件 | app 通知建立、暫停、繼續、刪除、設定變更；Task 回報進度、檔案、狀態，或「需要使用者處理」 |
| 檔案 | 只有這個任務自己的資料夾 |
| 網路 | 自己發請求，或建立子任務。都要過 app、插件、任務三層防火牆 |
| webview | 收到的 handle，或自己開的不顯示的網頁。見下面「程式的網頁和詢問」 |
| 設定 | 讀使用者填的設定；讀寫插件自己記的資料（`indium.storage`） |

### 子任務

Task 可以建立子任務，呼叫約定和 UI 邏輯「創建任務」相同，主人是父任務，不是使用者（使用者 2026-12-23 定）。

```
父任務（插件的 Task）──建立，不彈窗──→ 子任務（內建引擎）
        ↑                                │ 寫進父任務的資料夾
        └────── 進度、完成、失敗 ──────────┘
```

- 引擎有白名單，目前只有 builtin。只有一層，子任務不能再建立子任務。
- 不彈窗，因為使用者同意父任務時已經同意；所以 app 自動把父插件的防火牆規則當成 `firewall` 參數帶進去，父任務改不掉。父任務的詳細頁看得到有哪些子任務。
- 暫停、繼續、刪除跟著父任務；失敗時由父任務決定重試、換參數或算失敗。handle 由父任務轉給子任務，一樣在建立的那一刻轉移：Task 的網頁要下載或要播影片時，`onPage` 帶著 `ref`，`indium.create({ files: [{ ref }] })` 就轉過去。
- 用 `builtin/http` 時，父任務的程式可以先停，app 進背景照常下載，完成後再叫醒它。app 重開後父任務拿得到子任務的清單和狀態。
- 父任務占一個下載名額，子任務不再占。同一個任務同時跑幾個子任務有自己的上限（`filesPerTask`，見「任務協調器」）。
- 用插件登入的子任務（`cookies: "jar"`）收到 401、403 時是「等登入」，父任務顯示「需要登入」；登入後只重抓卡住的那些。
- 引擎沒有程式處理任務（沒有 `onStart`）時，app 替它把每個檔案各開一個子任務（`DownloadTask.bySubtasks`、`fetchBySubtasks`），加總進度和結果；在背景也能跑完。
- 取代了原本的「委託傳輸」（`indium.transfer`）。實作見下面「子任務」。

### 創建任務的視窗

- **顯示所有交給引擎的參數，要使用者同意**（使用者 2026-12-23 定）。引擎宣告「填法」（`EngineDeclaration.forms`），每一種是一組參數，一次請求只能用一種：

  | 引擎 | 填法 | 手動創建 |
  |---|---|---|
  | `builtin/http` | 一個或好幾個網址、方法、標頭、Cookie、內容；**或** 一個現有的下載（handle） | 可以 |
  | `builtin/hls` | 網址、標頭、Cookie | 可以 |
  | `builtin/libtorrent` | 磁力連結或 .torrent 的網址；**或** 一個 `.torrent` 檔（handle）。只有完整版 | 可以 |
  | `builtin/webmse` | 只收網頁的 handle | 不行 |
  | `builtin/webobj` | 只收 handle：網頁產生的下載，或插件的 JS 產生的內容（Gopeed 的 `blob:`） | 不行 |
  | `builtin/libcurl` | 和 http 的字串參數一樣，加上代理、偽裝成瀏覽器、略過憑證檢查 | 可以 |
  | `builtin/ed2k` | 一個或好幾個 `ed2k://` 的檔案連結；**或** 一個 `.emulecollection` 檔（handle）。只有完整版 | 可以 |
  | `builtin/gopeed` | 和 libcurl 一樣的字串參數，交給 Gopeed 擴充的 `onResolve`；或 `blob:` 的 handle。下載交給子任務 | 可以 |
  | 插件的引擎 | 自己定義：`engine.parameters` 列出要收網址、方法、標頭、Cookie、內容、代理、指紋、略過憑證檢查的哪些（沒寫就是前五個）。`url[]` 是可以有好幾個網址，`{ "file": ["副檔名"] }` 是收使用者選的檔案，`webview` 是自己瀏覽器的分頁。加上 `newTask` 欄位。沒列的不顯示，也不會交給它 | 可以 |

- 有一種填法不含 handle 就能手動創建；手動打開的視窗沒有 handle 那一欄。全部都要 handle 的不出現在引擎選單。
- **一次建立就是一個任務**（使用者 2026-12-24 定）：一個引擎收 `url[]`（`EngineForm.takesSeveral`），好幾行網址才能合併成一個任務；只收 `url` 的給了好幾個就是錯誤（`EngineSelectionError.oneAddress`），不管從視窗、`tasks.create` 還是 `indium.create` 來。
- 字串的參數可以在視窗裡改，handle 唯讀，用 `TaskHandle.stringify()` 顯示成看得懂的文字。登入資料只寫由 app 附上誰的登入，也唯讀。
- 使用者貼的 http(s) 連結也看得到、填得了引擎的其他參數（好幾行時每一行都用）。引擎選「自動」時，填了代理就會改用 `builtin/libcurl`。
  插件回答這條連結時，它的 `fetch` 和列出來的檔案都照著用（`JSRuntimeConfiguration.connection`、`TaskCoordinator.workOut`）。
- **做不到的引擎不收**：請求帶了代理、指紋或略過憑證檢查，引擎的填法裡卻沒有，就回「不能下載這個請求」，不會默默拿掉再連出去。
- 視窗管的是交給 Task 的參數。Task 拿到之後怎麼做（例如 Gopeed 的 `onStart` 換下載來源）是它內部的事，不再問使用者；能連哪些地方仍由防火牆限制。

### handle（`TaskHandle`，DMCore）

- handle 是 app 裡的某個記憶體物件，可以對它做指定的操作（使用者 2026-12-24 定）。插件拿到的是代號，用代號呼叫它的方法；它只存在記憶體裡。
- **標準介面只有一條規則**（`HandleKind`）：handle 是 `{ kind, id, … }`，操作是 `<kind>.<操作>`，第一個參數是 `id`。每種環境都一樣，`InterfaceTests` 拿 WIT 來比。

  | `kind` | 操作 | 誰做 |
  |---|---|---|
  | `page` | `navigate`、`state`、`back`、`forward`、`reload`、`stop`、`evaluate`、`addScript`、`record`、`close` | `ProgramSeat` |
  | `tab` | `navigate`、`state`、`back`、`forward`、`reload`、`stop`、`evaluate`、`activate`、`requests`、`close` | 插件的瀏覽器 |
  | `file` | `read`、`save` | `HandleFiles`、`ProgramSeat` |
  | `folder` | `info`、`list`、`read`、`write`、`make`、`move`、`remove` | `HandleFiles` |
  | `task` | `add`、`info`、`pause`、`resume` | `PluginTaskHandles` |
  | `subtask` | `pause`、`resume`、`remove` | `SubtaskCall` |

  網頁裡的 MSE 物件、收到一半的回應、`blob:` 沒有操作，只能用代號 `ref` 交出去。東西不見了一律是 `InvalidStateError`。
- **捷徑**（使用者 2026-12-26 定）：環境內部可以走更快的路，對插件來說效果要一樣。
  - 檔案和資料夾的每一條路（操作、捷徑、掛載）都問同一張表 `HandleFiles`，每次都問，所以權限和什麼時候失效都一樣。
  - 位元組多的函式（`file.read`、`folder.read`、`folder.write`、`crypto.*`）在 JS 和 WASM 走 `ProgramCalls.bytes`，不經過 JSON 和 base64。
  - `ProgramCalls.takesShortcuts = false` 把它們關掉；`ProgramTests` 的 `…WithoutShortcuts` 用同一套測試再跑一次。新的環境要兩種都過。
- **掛載**是每個環境自己的事（`Program.mount`，不做就回 `NotSupportedError`）：JS 是 `indium.fs` 認得 `/mnt/<id>`（`ScriptMounts`）；
  WASM 是 `folders.rs` 把 `/mnt/<id>` 轉過去；Linux 是核心的 `mount(2)`，類型 `indium`，來源是 `id`：核心問 app（`ilx_set_handles`），app 查同一張表。
  容器還能掛 Linux 准許的那些（`proc`、`tmpfs`、`devpts`、`cgroup2`、`overlay`），卸不掉 app 掛的。使用者收回時 `ilx_unmount_handle` 先讓那裡停用，再卸下（有檔案開著時核心不給卸）。
- **使用者選的資料夾**（`prompt.folder`，`PickedFolders`）：直接用原本的，不複製，也不刪裡面的連結。記在 `Application Support/Indium/picked-folders.json`，
  用插件、任務、問題的 `id` 找；使用者在插件的設定頁收回。同一個問題不再問第二次。
- 使用者選的檔案由 app 複製一份（原檔不動），建立任務時搬到 `Application Support/Indium/Picked/<任務 id>/`，任務完成或刪除時刪掉；取消就馬上刪。app 重開後 `start.file` 是同一份的新代號。
- **handle 有唯一性：擁有權只能轉移，不能複製；真的建立任務的那一刻才轉移**（使用者 2026-12-23 定）。
  視窗開著時還沒交，介面照樣能控制那個分頁；使用者取消就什麼都沒發生。
- 轉移之後，原本那邊還能做什麼：

  | handle | 使用者 | UI 邏輯 | userscript |
  |---|---|---|---|
  | webview（`builtin/webmse`） | 從 RichWebview 隱藏，看不到也不能操作 | 能繼續控制；不能關閉它，也不能再交給別的任務 | 繼續生效，包括 `GM_*` |
  | 下載（`builtin/http`、`builtin/webobj`） | — | 完全轉移，之後的 `cancel`、`takeFile` 都沒有作用 | — |

- webview 活多久由任務決定，任務結束就關閉。UI 邏輯先收到 `tabTransferred`，關閉時才收到 `tabClosed`（`by` 是 `task`）。這兩個事件的樣子是提案，還沒確認。
- 背景下載：`URLSessionEngine.provisional` 先開始的下載，建立任務時轉交（`attach`）給任務，不再請求。
  交的是那一個進行中的下載，背景 session 本身全 app 共用，一直是 HTTP 引擎的。
- Gopeed 的 `onResolve` 產生的 `blob:gopeed/<代號>` 也是 handle：背後是還活著的 JS 函式。見「Gopeed 擴充的轉換」。
- 視窗開著時網頁換頁、重新載入或關掉，handle 就失效（`TaskHandle.gone`），按「下載」會說明；排隊中的視窗自動撤掉（`AppModel.withdrawGone`）。
- **恢復不了的 handle**（使用者 2026-12-30 定）：任務記下它是哪一種、網址和標題（`DownloadTask.given`）。App 重開後，或排隊時網頁關掉了，
  引擎拿到同類型的 `LostHandle`，`gone` 是原因。插件的網頁是 `start.pages` 裡帶 `gone` 的那一個（`LostPage`），之後每次開始都還在；操作它丟出帶同樣原因的 `InvalidStateError`。
- 嗅探到的請求不是 handle：它可以序列化、可以重新發出，代號能用很多次。

## 任務

- 使用者和插件只看得到**任務**：一個檔案，或一個資料夾（architecture-next.md 第 0 節）。檔案在程式裡叫 entry。
- 任務有三種類型（`TaskKind`，使用者 2026-12-23 定）：
  - **檔案**（`file`）：最後只留一個檔案。內建引擎的，和插件寫了 `folder: false` 的。
  - **資料夾**（`folder`）：引擎寫在下載位置裡它自己的資料夾，全部留著。
  - **未知**（`unknown`）：完成時才定。插件的引擎、MSE 錄製、磁力連結預設是這種。只有一個檔案就變成檔案任務
    （外面不留資料夾），兩個以上變成同名的資料夾任務；全部檔案都在同一個資料夾裡時（解壓縮）就用那個資料夾，不多包一層。
    定了就不再變（`TaskCoordinator.decideKind`，BT 自己做）。只算引擎回報過、而且真的在的檔案。
- 名稱：使用者取的（`chosenName`）最優先，引擎改不掉；沒有取時引擎可以叫 `setFileName(name)`（`engineName`）。
  - 引擎回報的檔名只是它在任務資料夾裡的路徑；使用者的名字沒有副檔名時補上檔案的。
  - 檔案和未知型到完成才用到名稱。資料夾型沒有名稱時先在工作資料夾寫，取名後 app 把整個資料夾搬進下載位置，只能取一次
    （引擎照常寫：JS 換路徑時鎖住 `indium.fs`，WASM 和 Linux 靠開著的資料夾）。
- 一個任務是一個 `DownloadTask`、一個引擎，裡面有一個或好幾個檔案。相簿是一個，一次貼上、合併的一堆網址是一個。
- 下載列表一個任務一列：進度、大小、速度、剩餘時間，失敗或等使用者時寫原因（`DownloadTask.trouble`）。
- **有些檔案失敗**：其他的照常下載，最後任務算失敗，寫出幾個失敗；重試只抓失敗的。
- 速度和剩餘時間（`TransferMeter`，DMCore；`AppModel.rateText`）：App 在畫面上時每秒看一次現在這一段收到的位元組（`shownBytes`），取最近 5 秒的平均，所以不管哪個引擎都有。
  引擎自己回報速度的（`EngineProgress.downloadRate`）用它的。大小不知道、或這一段不是用位元組算時，不顯示剩餘時間。
- 任務狀態：排隊、下載中、已暫停、已暫停・需要前景、做種中、完成、失敗。
  - 「做種中」代表檔案已經下載完，但引擎還在提供上傳，App 不能回收這個引擎。
- 檔案的存放位置：
  - 存在 App 的 Documents 資料夾，「檔案」App 裡看得到。
  - 也可以放在 App 外面的資料夾，例如外接硬碟（2026-12-25，`SavePlaces`）：使用者用系統的選擇器選一次，之後靠 security-scoped bookmark
    （`places.json`）找到。任務記 `outside`（哪一個位置）和 `directory`（它裡面的路徑）。
    - 沒抓完的檔案放在那裡的 `.indium/<位置>/`，所以不佔手機的空間；抓完在同一顆碟上改名。
    - 背景 URLSession 只能先寫在手機裡，所以 `builtin/http` 的下載在這裡改由 `builtin/libcurl` 直接寫，App 不在前景時要有背景執行許可才會繼續。
    - 開始前檢查剩下的空間和單檔上限（FAT32 的 4 GB）（`StorageLayout.obstacle`）。
    - 碟不見了，任務停在「需要處理」，每 3 秒看一次，接回來自動繼續（`TaskCoordinator.lookAtDisks`）。
      BT 的種子這時離開 libtorrent，接回來重新加入並檢查；做種中的就算完成，不會自己再做種。
    - 沒抓完還是先放在手機裡的：ed2k（aMule 核心的暫存資料夾）、網頁自己組出來的檔案（MSE 錄製、blob），抓完才搬過去。
    - 收到資料之後不能換到別的碟。iCloud 雲碟的資料夾不能選：系統會自己把檔案收走。
  - 資料夾任務放在 `Documents/<資料夾名>/`，裡面再照檔案的子資料夾放。
    資料夾名在建立時就決定，之後不改。先建立、之後才有清單的任務例外：拿到清單後才決定它是檔案還是資料夾、叫什麼名字。
  - 每個資料夾任務有自己的資料夾：磁碟上已經有同名的時加上編號。所以移除任務和檔案時，整個資料夾一起刪。
  - 下載路徑（2026-12-22）：新建任務視窗可以選 Documents 底下的資料夾（`TaskPlacement`），記在任務的 `directory`，
    檔案或任務資料夾放進那裡。資料夾任務的名字在同一個資料夾裡也不重複（`freeFolderName`）。
  - 任務名稱和檔名分開（2026-12-22）：單檔任務完成時，只有檔名本來是空的才把任務名稱改成檔名，使用者取的名稱不會被蓋掉。
    任務詳細頁可以改任務名稱；還沒放好的單檔任務（一個檔案、還沒存好，`canMove`）也能改檔名和下載路徑（`TaskCoordinator.edit`）。
- 更新任務（2026-12-22）：只有資料夾任務能加檔案、子資料夾（`TaskCoordinator.addFiles`）。路徑清理後不會跑出任務資料夾，
  同名的加上「 (2)」。描述檔跟著加上新的請求，送 `update(描述檔)` 給引擎；內建 HTTP 引擎（URLSession 和 libcurl 版）
  在任務進行中直接開始新的檔案，已經完成、失敗的任務回到下載中。單檔任務回錯誤（`TaskUpdateError.notFolder`）。
  任務進行中加的檔案記在協調器（`addedWhileRunning`）：引擎還沒處理到 `update` 就回報「完成」時，沒回報過的新檔案不標成完成，
  任務重新開始一次；引擎重新開始後的「完成」照常算全部。
- 管理的插件（`managedBy`，2026-12-22）：守護進程用 `indium.tasks.create` 建立、使用者同意的任務記著那個插件，它拿得到 handle
  （見「提出任務」）。
- 任務檔 `Application Support/Indium/tasks.json`：
  - 內容是 `{ "version": 3, "tasks": [...], "subtasks": [...] }`。
  - 讀不懂的任務檔改名成 `tasks.unreadable-<時間>.json` 留著，不會被下一次存檔蓋掉。
- 每個任務記錄自己用哪個引擎。下載列表上的引擎標籤點下去會出現提示：
  - URLSession：「正在使用 URLSession 下載，可背景下載」
  - 其他引擎：「正在使用 X 下載，請保持前景」

## 引擎

| 引擎 | 背景 | 用途 |
|---|---|---|
| `builtin/http` | 可以 | 一般的 HTTP(S) 請求（可以指定 method 和內容），cookie、UA、Referer 明確寫在 header 裡。內建瀏覽器攔到的 GET 下載、本機代理接手的下載（GET、POST）都是它的任務。iPhone、iPad 上是背景 URLSession；Mac 上由 app 自己用 URLSession 抓，其他平台用 libcurl |
| `builtin/hls` | 可以（清單和分段在 iPhone、iPad 由背景 URLSession 抓，其他平台由 app 自己抓） | HLS（`.m3u8`）和 DASH（`.mpd`）：下載清單和分段、解密，邊抓邊寫進一個 MP4（見下面「HLS／DASH」） |
| `builtin/webmse` | 不行 | MSE 錄製：網頁移進任務，播放器抓的內容邊播邊存（見下面「MSE 錄製」） |
| `builtin/webobj` | 不行 | 網頁上的 `blob:`、`data:` 下載，和沒走本機代理的插件的 POST 表單下載（使用 WKDownload） |
| `builtin/libtorrent` | 不行 | BitTorrent：磁力連結、.torrent 檔。只有完整版 |
| `builtin/libcurl` | 不行 | 帶代理、瀏覽器指紋或略過憑證檢查的請求，例如 tor 擴充的；其他的自動選 `builtin/http`。底下是 `ForegroundHTTPEngine`（`HTTPDownloadEngine`）加 `CurlTransport` |
| `builtin/ed2k` | 不行 | `ed2k://` 的檔案連結（見下面「ed2k」）。只有完整版 |
| `builtin/gopeed` | 等子任務時可以 | Gopeed 擴充共用的執行器（見「Gopeed 擴充的轉換」）。不在選單裡，插件也不能指名 |
| 插件的引擎（id 是插件 id） | 等子任務時可以 | 插件自己下載或產生的檔案（見下面「插件的引擎」） |

libtorrent、ed2k、libcurl 和插件的引擎在 App 進背景時會停下來，把項目標成「已暫停・需要前景」；回到前景時自動接著做。
這些引擎實作 `ForegroundOnlyEngine`，由任務協調器在 App 進出前景時通知。插件的引擎只在跑 JS 時算前景工作
（`needsForeground`），正在等子任務的任務在背景照常下載。

### 任務協調器（`TaskCoordinator`，DMCore）

- App 的新增、暫停、繼續、刪除都經過它；它把動作交給任務記錄的那個引擎。
- 資料夾不重複的名字也是加入時由它決定。
- **每個任務同時下載的檔案**（`filesPerTask`，設定 → 下載，預設 16，可以選 32、64、128、不限制；使用者 2026-12-24 定）：管子任務，和收 `url[]` 的引擎裡的檔案
  （http、libcurl、ed2k）。種子裡的檔案和 HLS 的分段不算。每個任務各自算。順序是正在播的、下一個要播的、然後照清單。
  app 進背景時，`builtin/http` 把剩下的一次全部交給系統，因為在背景沒機會一個一個開始。
- **問引擎**（`engines(for:)`、`workOut`）：見「一個網址或檔案怎麼變成任務」。
- 內建引擎在 App 啟動時註冊，插件的引擎隨插件安裝、啟用註冊（`register(_:declaration:)`），移除、停用時拿掉（`unregister`）。
  任務記的內建引擎沒人註冊時（例如更新的版本存的任務），交給 `builtin/http`；插件的引擎沒有替代，任務停在「需要處理」。
  刪除沒有引擎的任務就只刪紀錄。
- App 進背景、回前景時，通知每個 `ForegroundOnlyEngine`。引擎只知道自己回來了；停下的任務由協調器重新發 `start`（`startWhatStopped`）。
- 進度由內建引擎直接寫進 `TaskStore`，或由引擎經過契約回報（下面），`TaskStore` 就是列表讀的進度快取。
- **排隊**：同時下載的任務數有上限（設定 → 下載 → 同時下載數，預設 5，可以選「不限」；Indium SE 還要看解鎖到哪裡，見「兩種版本」）。超過的任務記下排隊的時間
  （`DownloadTask.queuedAt`），顯示「排隊中」，不交給引擎。前面的任務完成、暫停、失敗、變成做種中或被移除時，
  照排隊的先後開始下一個。佔名額的是已經開始、還在「排隊中」或「下載中」的任務；做種中、需要處理的不算，需要前景的在 App 離開時不算，回來時算。
  - 上限只有協調器知道（使用者 2026-12-29 定）：滿了就不再開始新的任務，引擎收不到 `start`，也不知道有這個上限。引擎自己預設不限制同時下載幾個；
    `builtin/libtorrent` 的「同時下載的種子數」是引擎自己的，0（預設）是不限。
  - **任務一律由協調器發 `start` 才開始**（使用者 2026-12-30 定）：新任務、重開後的、回前景的、換了引擎的都一樣，到上限就不發。
    引擎不能自己開始或恢復下載。
  - 做種不佔名額，也不排隊：重開後和回前景時，沒有引擎在做的馬上收到 `start`（`seedAgain`），狀態一直是「做種中」。libtorrent 自己接著做種。
  - 失敗的任務不佔名額，要等使用者按繼續。任務裡失敗或需要處理的檔案也是：App 自己接著做時不重試它們（`TaskState.isToDo`），使用者按繼續才會（`DownloadTask.goOn`）。
  - App 結束又重開，任務停在原本的狀態（使用者 2026-12-30 定）：暫停的還是暫停，沒開始的還在排隊；只有結束時正在下載的會再試，
    它們先變成「排隊中」，排在最前面（`queueWhatWasAtWork`）。iOS 上從 App 切換器滑掉的也一樣。
    App 關閉時系統接著下載的（`URLSessionEngine.join`、`BackgroundTransferService.join`）：協調器發了 `start` 的就接手，其他的停下來，已經下載的留著。
  - 子任務和代傳（`TransferService`）跟著任務：任務開始了，它們才接著做。
  - 帶著不能等的 handle（`TaskHandle.canWait` 是 `false`）的任務不排隊，可以超過上限（使用者 2026-12-30 定）：收到一半的回應、網頁正在交出的檔案、
    網頁正等著播放的影片。能等的照樣排隊：插件交來的網頁、插件程式做的檔案、使用者選的檔案。它照樣佔名額，後面的任務要等。
    App 也不會為了別的任務停掉它（`canGiveSlotUp`）；使用者自己暫停再繼續，就和一般任務一樣排隊。
  - 暫停排隊中的任務不用經過引擎：直接變成「已暫停」。繼續一個任務也要排隊。
  - App 在背景時，只能前景執行的引擎（libtorrent、插件的引擎）的任務繼續排隊，回前景才開始；有背景許可或子母畫面開著時照常開始。
  - 排隊的狀態存在任務檔裡，App 重開後照樣排隊。
  - 回前景時，被中斷的任務有名額才接著做：它們停著的時候，名額可能給了別的任務。沒有名額的排在最前面。

### 描述檔（`TaskDescriptor`，DMCore）

每個任務有一份描述檔（規劃文件第 3 節）：用哪個引擎、原本的輸入、建議的名稱、請求，以及 `cookies`、`options`、`settings`、`payload`。
- 引擎列出檔案的任務，請求來自它的回答，`input` 是使用者給的網址。
- 0.4 以前存的任務沒有描述檔，用到時由檔案的請求組出一份（`effectiveDescriptor`）。
- 插件寫的描述檔可以只寫網址，其餘欄位有預設值。`JSONValue` 多了陣列和物件，給 `options`、`payload`、引擎存的狀態用。

### 任務和引擎的接口

內建引擎和插件帶來的引擎用同一套，畫面分不出來（使用者 2026-12-29 定）。引擎自己才有的東西由它宣告和回報，畫面照宣告畫。

| | 宣告或回報 | 在哪裡看到 |
|---|---|---|
| 一段一段的進度 | `stages`（名稱、份量）、`progress`（哪一段、位元組或 0 到 1） | 任務頁和列表是現在這一段；即時動態、Dock 是整體（`DownloadTask.overallFraction`） |
| 引擎自己的事件 | `taskOptions`（開關、選單、數字、文字、按鈕，有圖示），`fields` 隨時改 | 進度旁的設定按鈕 |
| 引擎自己的狀態 | `taskInfo`（大小、速度、比例、文字、連結），`progress` 的 `info` 填 | 任務頁的詳細資訊；連結可以拷貝和分享 |
| 共同的事件 | 暫停、繼續、刪除、停止做種；`handles` 說能不能不要檔案、改名、重抓、聽到刪除 | 每個任務都一樣的按鈕 |
| 檔案 | `files`，加上還沒到的部分從哪裡讀（`origin`） | 檔案清單、播放器 |
| 在別處繼續 | `state('elsewhere')` | App 不在前面時不算停住 |

- 整體進度：前面各段的份量，加上這一段的份量乘它的進度，除以全部的份量。
- 任務頁的文字（`stateText`、`amountText`、`facts`、`links`，`TaskWords.swift`，DMApp）五個平台共用。
- `always` 的欄位在任務完成後也在。任務沒在跑時改了，協調器用 `start(idle)` 叫醒引擎再送 `update`；引擎回報別的狀態，任務才算在跑。
- 沒人回報時，`info` 最後的值留在任務裡（`DownloadTask.info`），完成的任務還看得到。
- 做種的檔案已經在下載位置（同一份檔案的另一個名字）；不能這樣做的磁碟，等引擎結束才搬過去。
- 檔案下載完整，但放不到下載位置（磁碟滿了）：任務失敗並寫明原因，檔案留在 `Staging/kept/<任務>/`，記在 `TaskEntry.keptName`。
  任務再開始時先放這些（`TaskStore.placeKept`），不經過引擎，也不重新下載。任務完成、刪除或「重新下載」時才清掉。
- 引擎要給使用者看網頁（`EnginePage`，錄製用的）：iOS 是從下面上來的一頁，Mac 是一個視窗。
- 兩道檢查：`scripts/check-interface.py` 不准畫面提到任何引擎；`InterfaceTests` 裝一個宣告和 `builtin/libtorrent` 一樣的插件，比對兩邊畫出來的東西，再從下載做到刪除。

### 引擎契約（`EngineContract.swift`，DMCore）

協調器用規劃文件第 5 節的訊息和引擎溝通：

| 方向 | 訊息 | 程式 |
|---|---|---|
| app → 引擎 | `start` | `start(EngineStart)`：描述檔、引擎上次存的狀態、子任務的現況、任務資料夾、要重抓的檔案（`again`）、是不是只為了一個 `update`（`idle`） |
| | `update` | `update(_:_:)`：改過的任務選項、按了的按鈕、換過的描述檔（協調器都存進描述檔，引擎沒在跑時下次 `start` 一起給）、不要的檔案、改名、要重抓的檔案 |
| | `stop` | `stop(_:reason:deadline:)`：原因是暫停、進背景或移除（帶要不要刪檔），期限預設 5 秒。停止做種也是暫停（`endSeeding`） |
| | 子任務事件 | `subtaskEvent(_:_:)` |
| 引擎 → app | `stages`、`progress`、`fields`、`files`、`state`、`save`、建立和操作子任務 | `EngineHost`，由協調器實作 |

- 內建引擎可以只寫 `start`、`pause`、`cancel`，由 `DownloadEngine` 的預設實作把訊息轉過去。
- `handles`（`EngineAbility`）是引擎做得到的事。沒有的不會收到，畫面上也沒有那個按鈕；已經完成的檔案不必問引擎，協調器自己刪、自己改名。
- 沒在跑的任務被移除時，宣告了 `remove` 的插件引擎也會被叫起來聽 `stop`，有 30 秒。
- **任務資料夾**：引擎只能寫這裡。資料夾任務是它自己的資料夾；檔案、未知型和還沒取名的資料夾任務是
  `Staging/tasks/<任務 id>/` 這個工作資料夾，引擎回報完成時，協調器把回報過的檔案照一般規則（重名加編號）
  搬到下載資料夾，再刪掉工作資料夾。
- **插件的程式不可信，app 自己也不能被它帶出去**（2026-12-23）：
  - 以前 Wasm 和 Linux 引擎可以在任務資料夾裡建符號連結，app 再照路徑寫入或搬檔案時會走到外面，
    能改掉或拿走別的插件的資料。現在兩種環境都不能在 app 的資料夾裡建連結（EPERM），啟動前也清掉舊的。
  - app 照引擎給的路徑寫、讀、搬之前，`EngineFolder` 再檢查一次：任何一層是符號連結就拒絕。
  - 自己開檔的函式庫（libtorrent、ed2k）由「開檔關卡」管，見下面。
- `files` 回報的路徑對到任務的檔案；沒有的就新增一個檔案。`state` 的「需要使用者處理」對到新的任務狀態「需要處理」，附上說明。
- `progress` 裡位元組以外的部分（速度、階段、`taskInfo` 的值）放在 `TaskStore.liveProgress`，不存檔。

### 子任務（`Subtasks.swift`，DMCore）

Task 請內建引擎替它抓東西（第 0 節的「子任務」）。

- 建立：`SubtaskOrder`（檔案、引擎、選項、`firewall`）→ `TaskCoordinator.engine(_:create:)`。沒寫引擎就是 `builtin/http`，請求帶代理這類選項時是 `builtin/libcurl`；
  `auto` 照一般規則選。白名單是 `EngineRef.takesSubtasks`：內建的都可以，除了 `builtin/gopeed`。
- 它也是一個 `DownloadTask`，多了 `subtask`（父任務、有沒有被父任務按住、交貨了沒、規則）。`TaskStore.tasks` 不列它，`allTasks`、`subtasks(of:)` 才有。
- 檔案先在 `Staging/subtasks/<id>` 裡做，完成才搬進父任務的資料夾（`StorageLayout.root(for:)`），所以父任務看到的都是完整的檔案，
  而且引擎用自己的規則取名、改名都不會動到父任務的東西。路徑不能有 `..`，也不能是絕對路徑。
- 防火牆：父插件的規則由 `pluginRules` 帶入，父任務寫的只能再加；插件的規則改了會重新套用（`pluginRulesChanged`）。
- 父任務聽到的（`SubtaskEvent`）：`progress`（一秒幾次）、`finished`、`failed`、`state`；啟動時拿到全部的現況（`start.children`）。
- 父任務在等子任務、子任務的引擎能背景下載時，app 進背景就只結束父任務的程式（`subtasksGoOn`）；子任務做完再叫醒它。
- API：介面的 `subtasks.*` 和 `engine.child`；JS 是 `indium.create(…)`、守護進程 `indium.task(id).create(…)`、`onChild`。
- `builtin/hls` 的清單、金鑰和分段另外用 `TransferService`（`Transfers.swift`、`BackgroundTransferService`）：iPhone、iPad 上是一個獨立的背景 URLSession，
  其他平台是 `HTTPTransferService`，紀錄在 `transfers.json`。它是引擎內部的零件，插件碰不到。

### 程式的網頁和詢問（`Program/`，DMRuntime）

插件的程式（引擎、守護進程、介面的操作邏輯；JS、wasm、Linux 都一樣）自己開網頁、接手網頁、中途問使用者，走同一張「櫃台」。名稱和細節是這份實作的提案，還沒確認。

| 型別 | 做什麼 |
|---|---|
| `ProgramDesk` | 全 app 一個。記著每個任務的網頁、問到一半的問題和答案，決定問題何時顯示 |
| `ProgramSeat` | 一次執行一個。介面的 `web`、`prompt`、`page`、`file.save`；程式結束時 `end()` |
| `ProgramPage` | 一個網頁。`ProgramWebPage`（DMApple）是程式自己開的，`TabPage`（App）是從插件瀏覽器移進來的分頁 |
| `ProgramPrompter` | 畫面。App 的 `PromptPresenter`：表單、網站、插件自己的頁面 |

- **接手分頁**：`{ webview: tab }` 變成 `ref` `tab:<id>`，由 `WebViewHandle` 在任務開始的那一刻移走，排隊時還在瀏覽器裡。引擎要在 `parameters` 寫 `webview`，而且只收自己插件的。
- **壽命**：自己開的網頁和 `ProgramSeat` 同進退。移進來的活到任務結束；app 重開後就沒有了，程式拿到帶 `gone` 的。
- **導覽**：整頁導覽要過 `web.navigate`、使用者替插件設的規則、任務的規則。頁面裡的圖片和腳本只過插件的規則。
- **下載**：`ProgramDownloads` 不問使用者，送 `download` 事件給程式。能重新請求的交出網址；`blob:`、`data:`、表單的回應是 `builtin/webobj` 的 handle，子任務接手才讓 WebKit 存檔。
- **`ref`**：一個只能用一次，事件處理完就失效（不回答的 Linux 程式是 10 秒）。
- **錄製**：`RecordablePage` 讓分頁和程式的網頁走同一條錄製路。轉給 `builtin/webmse` 的子任務之後，父任務還能操作網頁，不能關。
- **問題**：`TaskPrompt` 跟著任務存檔，任務變成「需要處理」，不占下載名額。答案只放記憶體，可能是密碼。程式結束後才回答的，任務會重新開始，同一個 `id` 再問就馬上拿到。
- **何時顯示**：app 在前景，而且使用者剛新增或繼續任務、正在看它，或是解析中的操作邏輯在問。其他時候前景跳提示、背景發本機通知（`provisional`，不會跳出詢問權限的視窗），點了才顯示。
- **時間**：等使用者時，JS 的時間限制暫停（`registerWaitingOp`）；Gopeed 的事件用 `WaitClock`。
- Gopeed 擴充在 `onStart`、`onError` 開要給人看的網頁時，先用 `waitForTurn` 等同一條規則允許才顯示。
- `start.pages` 不含正在問使用者的網站：app 從背景回來、程式重新開始時，那個網頁還在畫面上，再問同一個 `id` 就接回去。
- **通知的回報**：`didReceive` 用有 `withCompletionHandler` 的寫法，在主執行緒回報。用 `async` 的寫法 UIKit 會因為「不在主執行緒」終止 app。
- 實測（2026-12-24，iPhone Air 模擬器 iOS 27.3，完整版，自己寫的測試插件）：
  - 三種詢問都能回答、取消；失敗的任務按「繼續」，問題自己出現；超過 15 秒才問的只跳提示，從詳細頁的「需要處理」打開。
  - 問到一半回主畫面再回來，同一個網頁接著用；app 被關掉再打開後才回答，任務重新開始並拿到答案。
  - 背景發問有通知，點了直接到那個問題，app 已經被關掉也一樣。模擬器沒有背景許可，這一項用暫時假裝有許可的版本測，測完已拿掉。
  - 隱藏的網頁：`GET`、`POST`、`blob:` 下載和 MSE 錄製都由子任務存好；錄到的影片和原檔的畫面數、聲音封包數、長度相同。
  - 分頁移進任務：網頁裡打的字還在；按「取消」分頁留在原處；移走後操作邏輯叫 `close`、`activate` 被拒絕，`evaluate` 還能用。

### 開檔關卡（`Packages/NativeGate`）

自己開檔、自己連線的函式庫（libtorrent、ed2k、FFmpeg），開檔、改名、刪除、建資料夾、連線、查網域的呼叫都換成我們的函式（`gate.h`）：

- **檔案**：路徑一定要在事先允許的資料夾裡（`indium_gate_allow_folder`），底下任何一層是符號連結就拒絕。
  由核心在開檔的當下拒絕（`O_NOFOLLOW_ANY`），沒有檢查完才被換掉的空檔。
- **連線**：連線、送 UDP、收到東西之前問 app 的防火牆；查網域之前問 L4。
- libtorrent 是建置腳本替換文字（`scripts/build-libtorrent.sh`），並關掉建立符號連結；ed2k（Rust）和 FFmpeg 用連結時替換（`gate_replaces.cpp` 用系統函式的名稱定義我們的版本）。
- 兩個腳本編完都用 `nm` 檢查，還有直接用到系統呼叫就讓建置失敗。每個函式庫各有一份關卡和自己的資料夾清單。
- 同時替好幾個任務工作的（FFmpeg）：`indium_gate_enter` 之後，這條執行緒和它開出來的都算某一個工作的，只碰得到那個工作的資料夾，問防火牆時也知道是誰。
- **系統收回的 socket**（使用者 2026-12-24 定，見下面「被暫停過之後」）：關卡也記下每個 socket 的種類、綁的位址、`listen` 的排隊長度、
  `setsockopt` 設過的值和在 kqueue 的登記。`indium_gate_resume` 之後，函式庫下一次呼叫 `kevent` 或 `poll` 時，在它自己的執行緒上
  把聽連線的、綁了埠沒有 connect 的 UDP socket 換成同樣設定的新的：fd 號碼不變（`dup2`，舊的同時關掉），再登記回 kqueue。
  TCP 連線不換，讓它出錯，由函式庫重連。號碼已經不是同一種 socket 的不動。測試在 `Packages/NativeGate/Tests`（Mac 不會收回，測試自己把 socket 弄壞）。

### Android 上使用者選的資料夾（`files.c`、`Content.kt`）

```
HTTP、HLS、JS │ BT、ed2k、FFmpeg │ WASM │ Linux
      └───────────┬──────────────┴──────┘
                  │  open、stat、rename、readdir…（標準函式，用路徑）
        ┌─────────▼──────────┐  其他路徑
        │  libIndium.so 的   │─────────────────▶ 系統
        │  同名函式          │  替身底下的路徑：哪個資料夾、裡面的哪裡
        │ （files.c）        │─────────────────▶ Content.kt ─▶ content:// ─▶ 真的 fd
        └────────────────────┘                     （編號、清單）
```

Android 給的是 `content://`：每個檔案有一個只有提供者看得懂的編號，沒有路徑；引擎只認路徑。`files.c` 和 `Content.kt` 接在中間，引擎和共用的程式碼都不用知道，也不需要任何儲存權限。其他平台沒有這一層。

- **替身**：每個選過的資料夾，在 app 自己的地方有一個空資料夾代表它（`files/Folders/<種類>-<雜湊>/Films`）。這個路徑只在 app 裡有意義，不是檔案真正的位置，也不從編號推算真正的位置。
  - 開資料夾時開的是替身，所以有真的 fd，`openat`、`fchdir` 照常能用。裡面的資料夾要開時才建。
  - 替身都是唯讀的：漏接的函式、已經放掉的資料夾，寫入會失敗，不會寫到別的地方。
  - 種類是 `shared`（手機的儲存空間）或 `card`（記憶卡、USB 碟、其他提供者），`FolderAbilities` 看它決定檔名和檔案大小的限制。
- **怎麼接上**：Android 替一個函式庫找函式時，先看最先載入的那一個，也就是 `libIndium.so`。`files.c` 裡的函式和系統的同名，跟著它載入的函式庫就都用到它。
  發佈版只留下 `build-library.sh` 列出的名字，它從 `files.c` 裡開頭是 `CALL` 的行讀出來；Kotlin 那邊的 `ask` 由 `rules.pro` 留住，參數改了那裡也要改。
- **走哪條路只看位置**，不先試再改走另一條；哪一邊拒絕，就是拒絕。
- **清單**：提供者只能「列出整個資料夾」，不能問「有沒有這個名字」，而且慢，所以 `Content.kt` 記著每個資料夾的清單（編號、大小、時間）。
  - 清單的 `Cursor` 開著時，不管誰改了裡面的東西，提供者都會通知，收到才在背景重列。最多同時開 24 個。
  - app 自己的改動馬上記進清單。重列到一半發生的改動，以自己的為準。
  - 寫過的檔案有多大，每次都問提供者。
  - 系統以外的提供者不保證會通知，清單 2 秒後重列。
- **檔案的號碼**（`st_ino`）由 `Content.kt` 給，改名後不變。`fstat` 也回同一個，所以 fd 和路徑看起來是同一個檔案。
- **和一般資料夾不同的**：
  - 沒有連結（`EPERM`）。檔名不能有 `: ? " < > | * \`，結尾不能是句點（`EINVAL`）；提供者會自己改掉，不報錯，所以先擋下來。
  - 建立或改名時名字已經有了，提供者會自己取別的名字。所以每次都核對，不對就復原，回 `EEXIST`。
  - 改名蓋過舊檔時，舊檔先改成暫時的名字，成功了才刪。
  - 從這裡改名到別的地方，或提供者不會搬移，是 `EXDEV`，由呼叫的人複製。
  - 改時間、改權限不做，當作成功。沒有 `flock`（系統的限制）。
- **問 Java 的是自己的執行緒**（最多 8 條）：引擎的執行緒可能堆疊很小，或有自己的訊號。
- **只有本機的資料夾**：視窗不列雲端的（`EXTRA_LOCAL_ONLY`），那裡不一定能跳著寫。只讀一次就複製的（匯入插件的資料夾、打開檔案）可以在任何地方。
- **記錄**：系統記得授權，重開機後還在。app 啟動時放掉已經沒有任務和插件在用的（`Content.keep`）。
- **記憶卡和 USB 碟**：
  - 系統說要退出後幾秒，還開著上面檔案的 app 會被停掉。所以 `Content.kt` 一聽到，`files.c` 就關掉那裡所有開著的檔案（之後讀寫是 `EBADF`），資料夾當作不存在；插回來就重列清單。任務等資料夾回來再繼續，和其他平台的外接碟一樣。
  - 寫滿了要到關檔時才知道，在那之前每次寫入都像是成功的。所以下載引擎每 32 MB 和結束時用 `FileHandle.settle` 問一次，沒寫進去的重抓；libtorrent 也看關檔的結果。
- **Android 10** 會忘記「開檔之後才說的」`O_APPEND`，寫的東西會蓋掉開頭。只寫的檔案在開的時候就向提供者說（`"wa"`）；其他的由 `files.c` 的 `fcntl` 移到結尾。
- 量到的（模擬器，Mac 很忙的時候，只能互相比較）：

  | | Android 16 | Android 10 |
  |---|---|---|
  | 列 500 個檔案（含大小、時間） | 310 ms | 25 ms |
  | 列 5000 個 | 2.6 到 4.4 s | 80 到 160 ms |
  | 問一個檔案 | 1.3 到 7 ms | 1 到 5 ms |
  | 開檔 | 5 到 11 ms | 1.3 到 1.9 ms |

  大檔案的讀寫和路徑差不多，因為 fd 是真的。
- 測試：`Android/scripts/test-files.sh`，在 app 裡跑。系統的呼叫一個一個和一般資料夾對照、Foundation、下載引擎的共用測試，以及同一個插件的 JS、WASM、Linux 版。先確認看得到別的程式放的檔案，才算是在使用者的資料夾裡。

### ed2k（`Packages/Ed2kKit`，只有完整版）

- 引擎是 njMule 的 `njmule-engine`（GPL-3.0-or-later，固定 commit），`scripts/build-ed2k.sh` 編成動態 framework `Ed2k.xcframework`，app 和它之間是 C 的接口（`Bridge/ed2kbridge.h`）。
- 每個檔案的防火牆：建置時改三個檔案（`patch/apply.py`，位置對不上就停），來源先問過這個檔案的規則才會加入。整個引擎的規則（使用者在 `builtin/ed2k` 的防火牆設定）在關卡問。
- `ed2k://|file|…|/` 不是合法的網址，存成 `ed2k:<整條編碼>`，畫面上顯示原本的樣子（`LinkText`，任何 scheme 都一樣）。大小和檔名在連結裡，由 `Ed2kLink`（Ed2kKit）讀。
- 有任務才啟動，沒有就停。設定在 `App/BuiltinPlugins/ed2k`：速度、連線數、埠、Kad。

### 被暫停過之後（`SuspensionWatch`，DMCore）

iOS 可能收回被暫停的 app 的 socket（TN2277）：號碼還在，上面的操作全部失敗，埠空出來，等它的人不會被叫醒。使用者 2026-12-24 定：
統一在帶防火牆的 socket 那一層處理，只在 app 真的被暫停過時才動作，libcurl 回前景時清掉留著的連線。

- **怎麼知道**：App 在背景時計時器每秒跳一次；回到前景時，兩次之間或最後一次到現在超過 3 秒，就是被暫停過。用包含睡眠的時鐘。
  切出去一下就回來、有背景許可一直在跑時，什麼都不做。
- **做什麼**（`AppModel.scenePhaseChanged`）：libtorrent（`TorrentSession.socketsMayBeTakenBack`）、ed2k、FFmpeg 的關卡換 socket（見「開檔關卡」）；
  Linux 容器的由 fork 換（`ilx_sockets_resume`）；libcurl 換新的連線（`CurlTransport.forgetConnections`）。
- 收送資料的路上沒有多做任何事；回前景時排隊等 accept 的連線和 UDP 緩衝區裡的封包會丟，對方會重試。
- 系統替我們開的連線（背景 URLSession、WKWebView）由系統處理。真的收回只能在手機上驗證：進背景、確定被暫停、鎖螢幕。

### 背景許可和即時動態（iOS 26 起；`BackgroundPermitService`、`LiveActivityService`）

- **背景許可**：iOS 26 的 `BGContinuedProcessingTask`。使用者開始只能前景執行的任務（BT、插件的引擎跑 JS 時）時，協調器向 `BackgroundPermitProvider` 要一個；
  App 回到前景、還有這類任務在下載時也會要。
  - 有許可時，App 進背景不通知 `ForegroundOnlyEngine`，引擎照常跑；系統顯示全部下載的進度（`TaskCoordinator.permitWork`，每秒更新，標題是任務名稱或任務數和已下載量），使用者可以從那裡取消。
  - 沒有任務在下載（完成、暫停或只剩做種）時，許可結束。許可結束時 App 若在背景，引擎照沒有許可時的做法停下（「已暫停・需要前景」）。
  - 識別碼是編譯時的 `<bundle id>.continued`，寫在 Info.plist 的 `BGTaskSchedulerPermittedIdentifiers`，App 啟動時從那裡讀出來註冊。
    不能用執行時的 bundle id 組：AltStore 重新簽名時會改 bundle id，Info.plist 的這一項不會跟著改，系統就拒絕註冊。
    照原本的註冊得起來，但送出時不一定准：Apple 的文件要求識別碼以送出的 app 的 bundle id 開頭，還沒在真機上試過。不准的話和沒有這個 API 時一樣，進背景就暫停。
    它不需要授權（entitlement），只有要用 GPU 的才要。
  - iOS 17、18 沒有這個 API，iOS 模擬器也不支援（送出時回「BGTaskScheduler is not available on this platform」），這時和以前一樣，進背景就暫停。
- **即時動態**（Live Activity，`Widgets/` 的 WidgetKit extension，每個 app target 各嵌一份）：鎖定畫面和動態島顯示下載中、排隊中的任務數、
  最新的任務名稱、合計的進度和大小，以及有幾個需要 App 執行中。App 每秒從 `TaskStore` 更新；沒有任務在跑時結束，
  照這段時間跑過的任務寫「下載完成」、「下載失敗」、「需要處理」或「已暫停」。完成的 4 秒後消失；其他的在使用者離開 App 時留在鎖定畫面，回到 App 就收掉。
  有背景許可時系統顯示自己的即時動態，這個就收掉（`LiveActivityService.systemShows`），不會有兩個。
  只能在 App 在前景時開始。設定 → 顯示下載進度 → 即時動態可以關掉。App 被暫停時（只剩 URLSession 在背景下載）不會更新，下次被叫醒時才更新。
  側載時沒有裝 extension 的話，系統照樣接受（模擬器上試過），只是沒有東西可以畫。

### 檔案清單和媒體播放器（使用者 2026-12-24 定；`App/UI/FileList.swift`、`App/iOS/PlayerScreen.swift`、`App/Mac/PlayerScreen.swift`）

- **詳細頁**的順序是名稱（標題）、檔案、詳細資訊；分享在右上角。用同一個清單（`FileListSection`，內容由 DMCore 的 `TaskFiles` 算）。
  - 點資料夾進去，點檔案分享，長按有分享、在「檔案」中顯示、優先下載、重新下載、重新命名、詳細資訊、刪除；右滑和左滑也有（`FileActions`）。刪除先問（`Deletion`、`asks`）。排序鈕打開後可以拖動。
  - 使用者排的順序存在 `DownloadTask.fileOrder`，引擎看不到。
  - 重新命名、刪除（`TaskCoordinator.renameFile`、`renameFolder`、`deleteFiles`）：下載完的直接動磁碟；引擎手上的先問引擎（`rename`、`leaveOut`）。
    BT 做種中也可以：libtorrent 自己改名，刪掉的檔案設成不下載（`DownloadTask.leftOut`），重新檢查以後其他的繼續做種。
  - 在「檔案」中顯示：`shareddocuments://` 加資料夾的路徑。Apple 沒有寫進文件的網址。
- **播放器**（`FilePlayer`）是系統的 `AVPlayerViewController`。按下播放時 `TaskCoordinator.want` 收到這個和下一個檔案；播完自動換下一個。
  要播的任務在排隊或暫停就馬上開始，同時下載數滿了就讓另一個任務回去排隊。
- **播放器不認識引擎**（使用者定）：它只問「這個檔案現在哪幾段讀得到」和「確定的大小是多少」。要播哪個是使用者在清單按的，
  下一個只看清單裡的下一部影片。引擎要能邊下邊播，就把檔案照位置寫好、回報讀得到的部分，不必替播放器做別的。
- **讀還沒下載完的檔案**（`WantedFiles`、`FileTransport`、`ArrivingFile`，DMCore）：播放器要某個位置，協調器照順序找：
  已經存好的檔案、引擎說讀得到的部分（`readable`，或插件回報的 `ready`）、向來源的伺服器另外要那一段（`origin`，只有普通的 GET）、都沒有就等。
  位置離下載進度不到 1 MB 時先等下載追上，最多 2 秒。
- **系統能播的**經過 `AVAssetResourceLoader`（`ArrivingAsset`）；**其他的**由 `MediaStream`（DMMedia）處理：FFmpeg 從播放器的位置往後讀，切成約 4 秒一段，
  從本機的 HLS 伺服器給播放器。影像能直接用就不重新編碼（H.264 8 位元、HEVC），其他的用硬體編成 H.264；聲音換成 AAC；文字字幕換成 WebVTT。
  圖片字幕（PGS、DVD）不顯示；讀不到長度的檔案不能播。先做 8 段，留 12 段；45 秒沒有人要就停。
- **不知道會多大、還在變長的檔案**（`GrowingMovie`、`LoopbackServer`，DMMedia）：檔案是分段的 MP4（fMP4）就能播，誰寫的都一樣；
  不是的話等下載完。大小只是估計的（`TaskEntry.isEstimate`）也算不知道，播放器只看 `knownBytes`。
  - 不轉檔：從檔案裡找出每一段（`GrowingFragments`），列成本機的 HLS 清單，播放器要哪一段就從檔案讀哪一段。沒有媒體的空洞收掉。
  - 引擎說了影片多長（`FilmTimes`），或檔案開頭寫了總長度（`mehd`）：一開始就把整部列完，和一般影片一樣顯示總長度、可以拖到還沒到的地方；還沒到的段落等到有為止。
    系統播放器 6 秒收不到東西就放棄，所以等的時候每秒送一個空的 `free` box。
  - 直播或沒寫總長度：清單邊播邊加長，系統播放器顯示「直播」。能回看的直播，也列出開始錄之前的部分；
    錄到的要比最長的一段多三倍以上才列（系統從尾端倒數三段開始播），之後在暫停或拖到最前面時重新打開。
    直播結束時系統的控制列不會發現，總長會一直變長，所以讓它重新接上播放器（`broadcastEnded`）。
  - **還沒到的部分**先照估計的時間列出來：長度是完整畫面平均間隔的整數倍，至少 6 秒，實際的段落可以差四分之一個間隔。
    播放器要的時候才等，並用 `times` 告訴引擎。整段都到了才給；後面接著已經有的部分，就不必等下一張完整的畫面。
    - 一段裡沒有完整的畫面、但前面那張的內容蓋得過去：順著播時給空的；從別處拖來的，從前面那張給起。
    - 引擎說不會來的（`lost`）才收掉，並在同一個位置重新打開。
  - 拖動時（`DraggedPlayer`）系統的控制列要等到了一個位置才去下一個；0.3 秒沒到就當作到了，不在途中還沒下載的地方等。
  - 播放器在等的時候只先存 2 秒（`waitsShort`），不然它會覺得連線慢，存很久才開始；播起來以後交給系統決定。
  - 後來的內容和列出來的對不上（換畫質、不會來的空洞）、停太久系統放棄、檔案比說的長：在同一個位置重新打開。
  - 播到已經有的盡頭，但檔案還不完整：任務會繼續就接著等；任務停了就說明原因，不當成播完、不跳下一部。
- **邊下邊播**：

| 引擎 | 能不能 | 怎麼排優先 |
|---|---|---|
| libtorrent | 可以 | `ranges` 裡的塊 7、正在播的其他部分 6、下一個 5、其他 4；`ranges` 裡的照順序先要，拖動後收回不急的請求（見「BitTorrent」） |
| URLSession | 可以，還沒到的部分另外向伺服器要（有些資料抓兩次） | 只能提示系統（`URLSessionTask.priority`） |
| libcurl | 可以，要的部分寫進同一個檔案，不抓兩次（伺服器不支援 `Range` 或不說大小時同上） | 正在播的先下載，其他的讓位；照 `ranges` 換位置抓，最後補齊 |
| 插件的引擎 | 有回報 `ready` 才可以 | 收到 `priority` 事件，自己決定；不理也可以 |
| MSE 錄製 | 可以 | 照 `times` 讓網頁跳過去，最後補齊 |
| HLS／DASH | 可以 | 照 `times` 先抓那幾段，再照順序補齊 |
| ed2k | 下載完才能播 | 不理 |

- 播放器開著時 `BackgroundPermitProvider.isActive` 也是真的（正在播或用子母畫面），只能前景執行的引擎不停。

### 子母畫面（`App/iOS/PictureInPicture`）

兩個版本都有（使用者 2026-12-24）。背景音訊（`UIBackgroundModes`）是給媒體播放器用的：影片離開 App 會自動浮出來，換下一個檔案時視窗不關
（換檔時留著上一個的最後一格；把播放器清空，系統會收掉視窗）。另外可以把下載資訊放在子母畫面裡，下面說的是這一個；播放器開著時它讓開。

- **打開**：下載頁右上角的按鈕（有任務在跑時才有）；或設定 → 顯示下載進度 → 子母畫面進度，開了以後離開 App 時自動打開，回來時自動收起。用按鈕開的不會自動收起。
- **內容**：每秒用 SwiftUI 畫一張圖，經 `AVSampleBufferDisplayLayer` 交給系統當影片的下一格。不用顯示晶片，因為 App 在背景不能用它。
- **App 繼續執行**：開著時 `BackgroundPermitProvider.isActive` 是真，和 iOS 26 的背景許可一樣，只能前景執行的引擎不停。兩個都沒有了才停。
- **按鈕的「開始」要重試**：系統收到第一張畫面以後才準備好，在那之前默默拒絕。
- 都下載完（或只剩做種）時顯示結果 10 秒，然後自己關掉。App 在背景時系統不理會 `stopPictureInPicture`，所以拿掉來源、丟掉控制器；
  用過的 `AVSampleBufferDisplayLayer` 在下一個視窗會是黑的，也要換新的。
- 「影片」的時間設成下載的比例，系統按鈕旁的進度條就是下載進度。不知道大小時照直播顯示。
- 視窗上的暫停鍵是系統放的，按了沒有作用。
- iPhone 模擬器不支援，按鈕和開關是灰的；iPad 模擬器和實機才有。

### 選引擎（`EngineSelector`，DMCore）

每個引擎有一份宣告（`EngineDeclaration`）：吃哪些網址（scheme，可以再限定副檔名）、能不能背景、能不能續傳、能不能送請求內容。

- 宣告跟著引擎走。DMCore 只有自己的（`EngineDeclaration.builtins`）；BitTorrent 和 ed2k 的在 `TorrentKit`、`Ed2kKit`，
  `BuildFlavor.engines` 把這個版本裝了的加起來，交給 `TaskCoordinator`。多一種協定不用改共用程式。
- 宣告裡還有這些，共用程式才不必認得是誰：

| 欄位 | 用途 |
|---|---|
| `links`（`LinkReader`） | 從連結讀檔名和大小（磁力的 `dn`、ed2k 的檔名和大小） |
| `EngineAcceptRule.alone` | 這種網址只給它。只插手別人任務的 Gopeed 擴充（設代理之類）不碰，例如 `.torrent` |
| `subtaskOptions` | 當子任務時的預設，例如 BitTorrent 不做種 |
| `libraries` | 自己的函式庫在各系統的檔名，用來看閃退是誰的 |

- 引擎有自己的網路時實作 `ConnectedEngine`，任務頁面顯示它說的連線狀況。

| 寫法 | 行為 |
|---|---|
| `auto` | 選最好的一個 |
| 引擎名稱 | 用它；它吃不下就回錯誤，不換別的。改過的舊名字不認（上架以前不考慮相容性） |
| `ask` | 列出所有吃得下的，給使用者選（新建任務視窗的「引擎」清單用 `candidates`） |

- 一個任務裡的每個請求都要吃得下，引擎才算候選；請求超過一個時，還要收 `url[]`。
- 排序：比對得比較具體的優先（有限定副檔名的規則勝過只看 scheme 的），再來是能背景的，最後照宣告的順序。
  所以 `.torrent` 連結交給 libtorrent，不會被背景 URLSession 當成檔案存下來。
- 全部填法都要 handle 的引擎不能手動創建（見「插件的四區」）：`auto`、`ask` 不選它，指名時沒帶那種 handle 就回「不能手動新建，只能從網頁開始」。
  `builtin/webmse` 要 `mediaSource`；`builtin/webobj` 要 `pageDownload`（只有網頁做得出來的檔案）。
  `builtin/http` 有 `response`（收到一半的回應）就接著收，沒有就自己請求。
- 帶著不能等的 handle 的任務不排隊，馬上開始（見「任務協調器」的排隊）。handle 跟著第一次的 `start`（`EngineStart.handle`）交給引擎，
  引擎在 `start` 回來之前要拿走；沒拿走就放掉（`discard`），視窗取消是還回去（`release`）。
- 別的插件的引擎（使用者 2026-12-23 定可以）：介面指名插件的 id，要宣告在 `permissions.engines`，登入資料不交過去（`PluginTaskProposal.admitted`）。
- app 不認得任何協定或檔案類型，只看現在有的引擎宣告收什麼（`TaskCoordinator.available`）。視窗、瀏覽器、從外面打開的連結和檔案都一樣。
  - 沒有引擎收這種 scheme：「未知的 URL Scheme: ftp://」。沒有引擎收這種檔案：「未知的檔案類型 .xyz」。
    Indium SE 少了 BitTorrent 和 ed2k 兩個插件，`magnet:`、`ed2k://`、`.torrent` 在那裡就是不認得的東西，沒有另外的說法。
  - `https://…/x.torrent` 在沒有 BitTorrent 時是一般的檔案，照樣下載。
  - 網頁裡的連結：有引擎收的交給新建任務視窗，其他的當成別的 app 的連結（`takesLinks`）。
  - scheme 有引擎收，但這個網址沒有引擎要：「沒有引擎能下載這個網址」。
- app 有、但是起不來的引擎（`register(_:failed:)`，現在只有 libtorrent）：它該收的連結和檔案回它起不來的原因，不交給別的引擎。
- 不是合法網址的連結（`ed2k://|file|…`）整條編碼放在 scheme 後面，畫面上顯示原本的樣子（`LinkText`）。

`builtin/webobj` 例外：它不能暫停、不能續傳。按暫停、下載中斷、App 重開，項目都會標成失敗，要回到網頁重新下載。

- 插件的引擎只吃 http、https、`blob:`，而且只接「用名稱指定」的任務（`EngineDeclaration.namedOnly`），所以 `auto` 和
  `ask` 不會把一般連結交給它。插件另外宣告了 `engine.accepts.urls` 的話，相符的網址 `auto` 也會選它（網址規則勝過副檔名和 scheme）。
- 沒有指定引擎的 `blob:` 網址沒有引擎吃得下：它只有產生它的插件能讀。
- 以前 Gopeed 的 `onStart` 在 URLSession 那邊跑、產生 blob 再把任務轉交給「插件串流引擎」，這個特例和插件串流引擎都拿掉了。
- 插件的引擎被移除或停用時，它的任務停在「需要處理」，說明「…已移除或停用」，不會改用 URLSession 下載。

URLSession 引擎的細節：

- 每個 entry 對應一個 `URLSessionDownloadTask`。用 `taskDescription` 記錄它屬於哪個任務、哪個 entry。
  以 entry 為準：更新前開始的下載記的可能是轉換前的任務 id，回報時改找現在擁有這個 entry 的任務（`TaskStore.taskID(holding:hint:)`），暫停和取消也照 entry 比對。
- 暫停時把 resume data 寫到 `ResumeData/`。
- App 重新啟動時先問系統還在下載哪些（`join`），問到之前收到的 `start` 先等著：系統已經在做的就接手，不重新請求。
- 使用者從 App 切換器把 App 滑掉時，系統會停掉下載並交回 resume data；重開後正在下載的從那裡接著試。
  其他錯誤若帶有 resume data 也會存下來，但項目記為失敗。
- 伺服器回 HTTP 4xx/5xx 時記為失敗，不會把錯誤頁面當成檔案存下來。

非 Apple 平台的 HTTP 引擎（`HTTPDownloadEngine`，DMCore）：

- 走 HTTP 用戶端接口，底下是 libcurl。在 iOS 上它是 `builtin/libcurl`，和 `builtin/http` 並存；其他平台上它就是 `builtin/http`。
- iOS 上用的是 `ForegroundHTTPEngine`：app 進背景就停，回前景用 `Range` 接著下載。
- 伺服器回壓縮過的內容時不看 `Content-Length`，也不續傳：寫進檔案的是解壓縮後的。
- **Mac 不用背景 session**：app 不在最前面、電腦又忙時，macOS 會把背景 session 的下載延後，一分鐘以上都沒有送出請求。Mac 的 app 不會被暫停，用不著它。
- **斷線後自己接著抓**（`Job.run`）：伺服器回應過的檔案，斷線、逾時、回 408、429 或 5xx 時，隔 1、2、5、10、20、30 秒再試，之後每分鐘一次；
  連續約 10 分鐘沒有新資料才算失敗。等的時候任務還是「下載中」，檔案那一列寫原因。不能續傳的檔案最多從頭來兩次。從來沒有回應過的，馬上說。
  電腦睡醒時（`reconnect`），超過 5 秒沒有資料的連線全部重新接。
- **磁碟比網路慢**：還沒寫進去的最多留 8 MB（`BodyBuffer`），之後連線等磁碟。
- 其他平台的引擎 id 和 iOS 上一樣是 `builtin/http`；錯誤訊息和 URLSession 引擎一樣。`blob:` 網址直接失敗（「這個檔案要由插件產生…」）。
- 每個 entry 先寫到 `Staging/<entry>.part`，完成後搬到下載的位置。最多跟隨 16 次轉址。
- 續傳：伺服器給了強 ETag 或 Last-Modified，就記在 `ResumeData/<entry>`；下次開始時帶 `Range` 和 `If-Range` 接著下載。
  檔案變了或伺服器不支援，會回整個檔案，這時從頭寫。`416` 或 `Content-Range` 對不上，也從頭再下載一次。
- 每個主機同時最多 4 個下載，其他的排隊（狀態已經是「下載中」）。
- 程序結束時還在「下載中」的 entry，下次啟動會重新開始，有暫存檔就續傳。
- 進度每秒最多更新 5 次；資料停住時也會補上最後的進度。
- 錯誤訊息每個平台一樣：`HTTP 404`、「連不上伺服器」、「連線逾時」、「安全連線失敗」，後面括號是底層的細節。

### HTTP 用戶端接口（`HTTPTransport`）

插件的 `fetch`（`HTTPFetch`）、媒體下載（`MediaWorkspace`）、市場用戶端（`MarketClient`）都經過它，不直接用 URLSession。

- `send(HTTPRequest) async throws -> HTTPResponse`：拿到狀態碼和標頭就回來，內容（`HTTPBody`）逐段讀，可以中途取消。
  讀取的 Task 被取消，或內容沒讀完就丟掉，傳輸也會停。
- 不自動跟隨轉址、不用 cookie 罐、不用快取。轉址由 `send(_:followingRedirects:check:)` 處理：
  依 Fetch 標準的規則（303 和 POST 的 301/302 改成 GET；換來源時拿掉 Authorization），每一跳都先呼叫 `check`，插件的網路權限在這裡檢查。
- `timeout` 是閒置逾時：連線，或連續這麼久沒有收到資料。
- 錯誤分成連不上、逾時、憑證、太大、轉址太多、回應無效幾類（`HTTPTransportError.Kind`）。
- 請求可以帶 `ConnectionOptions`：代理、要裝成哪個瀏覽器、略過憑證檢查。`ConnectionTransport` 把帶這些的交給 libcurl，其他照舊；沒有 libcurl 時直接失敗。
  插件的 `fetch` 用同樣的名稱（`proxy`、`fingerprint`、`skipVerify`）。
- 實作：
  - `URLSessionTransport`（DMCore）：ephemeral session，用 session 層級的 delegate；Linux 的 FoundationNetworking 不會呼叫 task 自己的 delegate。
    Linux 上它的 timeoutInterval 不是閒置逾時。
  - `CurlTransport`（DMCurl）：一條執行緒跑 curl 的 multi 介面。閒置逾時由引擎自己計時，從連上才開始算，排隊等連線的請求不會逾時。
    請求沒帶 User-Agent 時送 `Indium (libcurl/版本)`（libcurl 預設不送；app 可以換掉）。

### BitTorrent（libtorrent）

- **版本**：libtorrent 2.0.16，`scripts/build-libtorrent.sh` 從官方 release 下載並核對 sha256，編成 `Vendor/LibTorrent.xcframework`。App 只看得到一個小小的 C bridge。
- **一個種子就是一個任務**：多檔種子是資料夾任務，單檔種子是檔案任務。檔案直接寫進 Documents。
  - 磁力連結一開始還沒有檔案清單，先顯示「正在取得種子資訊…」；拿到後換成真正的檔案。
  - 拿到檔案清單前先放在 `Torrents/Incoming/`，名稱確定後才搬進 Documents，避免碰到同名的舊檔案。
- **播放時先要什麼**：播放器接下來要的塊有期限（`ltb_torrent_hurry`）。原本的 libtorrent 每秒才照期限要一次，中間拿別的塊填滿 peer 的佇列（最多約 3 秒的量），
  所以拖動後常要先等那些到完。建置時改了幾處（`Bridge/indium_hurry.sh`、`indium_hurry.hpp`）：收回不要的請求後馬上重新要；任何一個 peer 有空位，都照期限的順序先要這些塊；
  已經收回、peer 還沒回覆的請求不佔位置。量到的（2026-12-29，每秒 4 MB 的一個 peer，拖動後讀到第一個 1 MB）：中位數 1.06 秒變 0.62 秒，九成在 2.01 秒內變 1.04 秒內；
  剛加入就播放從 4.1 秒變 1.7 秒。五個快慢不同的 peer：1.67 秒變 1.04 秒。
- **做種**：下載完自動做種（任務狀態「做種中」），可以「停止做種」；之後要再做種，在任務選項的「下載完」選「繼續做種」。
- **前景限定**：進背景時存好 resume data、暫停整個 session；回前景時繼續，並馬上重新向 tracker、DHT、LSD 要 peer。
  - libtorrent 預設斷線的 peer 要 60 秒後才重試，這裡改成 3 秒，因為 iOS 每次進背景都會斷線。
- **沒有人可以問時**：連不上的 peer，libtorrent 只試三次；只由一個 peer 送來的一塊驗證不對，libtorrent 馬上封鎖它。兩種都不會再試，封鎖還會寫進 resume data，重開 app 也一樣。
  只有它有完整檔案時，下載就永遠停住。libtorrent 的規則沒有改，但引擎發現連著的人都沒有完整檔案、也沒有可以再試的、又沒有資料進來時，15 秒後全部重試一次，被封鎖的也算（`ltb_torrent_try_peers_again`）。
  - 還是沒有就等 30、60 秒……最多 5 分鐘；有一塊驗證正確才從 15 秒重新算起。
  - 每次來的都是錯的，試過 4 次（大約 4 分鐘）就停：一塊可能有 16 MB。任務變成「失敗」並說明原因，種子也停下來；使用者按繼續會重來。
  - 磁力連結在取得檔案清單時也一樣。
- **uTP 連線斷了卻沒人發現時**：同一個封包連掉三次，libtorrent 的傳送端就放棄整條連線，而且不說；下載的一方沒有東西要送，要到一分鐘後的 keep-alive 才發現，只有一個來源時下載就停那麼久。
  掉包率 1% 時，算起來大約每下載 1 GB 會遇到一次。建置時改了三處（`Bridge/indium_hurry.sh`）：放棄時送 RESET；要了資料卻等不到的，5 秒沒送東西就先送 keep-alive；UDP 的接收緩衝區要 1 MB（Linux 給不到那麼多，要系統的 `rmem_max` 允許）。
- **寫不進檔案時**：libtorrent 只會停止要資料（upload mode），不算錯誤。引擎每 2 秒重試一次，連續 5 次都不行，任務就變成「失敗」並顯示系統給的原因，種子也停下來；使用者按繼續會重來。
- **加密**：OpenSSL 3.5 一起編進去，libtorrent 自己開 socket、自己做 TLS，所以支援 HTTPS tracker 和 HTTPS web seed。
  - 憑證鏈和主機名稱都會檢查。信任的 CA 是內附的 Mozilla 根憑證清單（iOS 沒有給 OpenSSL 用的系統憑證檔），透過 `SSL_CERT_FILE` 交給 OpenSSL。
  - 協定加密（MSE/PE）用 libtorrent 內建的實作。
  - SSL 種子要使用者有對應的憑證，還沒有介面。
- **加入方式**：`magnet:` 連結（App 註冊了這個 scheme，打開新建任務視窗）、`.torrent` 檔（用 App 打開，或「打開檔案」）、
  新建任務視窗貼上磁力連結或 .torrent 網址、內建瀏覽器裡點磁力連結。
- **先知道有哪些檔案**（`TorrentEngine.add`）：問一個磁力連結時，種子先加進 session 拿種子資訊，不下載；拿到就離開 session，視窗列出檔案。
  好幾個地方問同一個種子時共用一次；沒人等了就拿掉。種子資訊跟著任務存檔，開始時不用再找一次。
  - 每個檔案的請求帶著它在種子裡的位置（`bt.file`）和種子的雜湊（`bt.infohash`），所以知道使用者留下哪些；其餘的優先度是 0。
  - 使用者不等清單就建立的任務，在任務裡接著問，拿到後用同一種清單選（見「一個網址或檔案怎麼變成任務」）。
  - 沒選的檔案不會建立；和選的檔案共用的區塊，libtorrent 會寫到存放位置裡的 `.parts` 檔。
  - bridge 多了 `ltb_add_params.file_priorities`、`ltb_torrent_prioritize_files`、`ltb_torrent_file_priorities`。
- **參數：內建插件 `builtin/libtorrent`**（`App/BuiltinPlugins/libtorrent/plugin.json`，只有宣告）：
  - `settings`：上下傳速度上限、下載完繼續做種、分享率上限、同時下載和做種的種子數、連線數上限、監聽連接埠、DHT、NAT-PMP。
    在插件的標準設定頁改。`TorrentEngine.Options(settings:)` 把欄位值換成引擎參數（速度欄位是 KB/s）；
    App 建立引擎時讀一次，之後 `PluginRegistry.onSettingChange` 通知 `AppModel.torrentSettingsChanged`，
    停止輸入 0.8 秒後呼叫 `TorrentEngine.apply(_:)`，session 直接換設定（`TorrentSession.apply` → `ltb_session_apply_config`），不重開。
    `diskIO`、本機 peer 限速、User-Agent、CA 檔只在建立 session 時有效。
  - `taskOptions`：這個任務的上下傳上限、依序下載、下載完（跟隨設定／繼續做種／停止做種）、追加 tracker。
    在任務詳細頁改，存在任務的描述檔；`TaskCoordinator.update(.options)` 會替沒有描述檔的 BT 任務建一個。
    引擎在加入 session 時和 `update(.options)` 時套用（`TorrentTaskOptions`）。tracker 只會加，不會移除。
  - 做種：任務選了就照任務的，否則照設定。全域關掉做種時，做種中的任務停止做種。選了「繼續做種」的任務
    不受設定和分享率上限影響，直到再停止。「停止做種」就是把這個選項改成停止。停止做種後馬上再開始，也會把還沒離開 session 的種子留下來。
  - Indium SE 不列出這個插件（`PluginRegistry(excludedBuiltins:)`）。內建插件沒有「啟用」開關。
  - LSD、UPnP 不列出：iOS 上要多播的 entitlement，app 沒有。

### 全螢幕偵測（`FullscreenHook`、`FullscreenScript.js`；2026-12-25）
使用者定的：偵測打開時，哪個影片觸發全螢幕，就拿哪個影片建立任務，不管來源是 MSE、HLS 還是檔案；不替使用者判斷長短或是不是廣告；每次都問。

- 網頁裡的腳本（網頁自己的 world、所有 frame，宣告 `web.sniff` 有 `fullscreen` 才注入）包住 `webkitEnterFullscreen`、`webkitSetPresentationMode`：先暫停、先問，
  還沒進全螢幕，因為 app 的視窗蓋不過系統的播放器。用系統播放器自己的按鈕進去的（`webkitbeginfullscreen`），等有畫面後退出來再問；
  還沒有畫面就退出，WebKit 會弄丟影片。沒有建立任務就照樣進全螢幕，這一次不再問。
- 影片來源（`source()`）：有 MSE 物件就問 `MediaSourceScript.js` 拿它（`watched`）；有網址就是 `currentSrc`；攝影機（`MediaStream`）和 DRM（`mediaKeys`、`webkitKeys`）不問。
- 交給引擎：網址先對照代理找到的請求（`RichBrowser.found`，會跟著伺服器的轉址走），用同一個請求（標頭、cookie）；對不到就用網頁會送的標頭重做一個。
  `blob:` 是網頁自己的檔案，任務建立後由網頁觸發下載（`builtin/webobj`）。MSE 由 `builtin/webmse` 中途接手。
- app 送 `fullscreen` 事件，要不要建立任務由插件決定。結果由 `PluginRequestRef.answered` 回報：有任務影片就停在原地，沒有就進全螢幕。
- 同一支腳本也回報正在播放的網址，`Tab.requests()` 的 `playing` 用它；面板把這些排在最上面。
- 偵測不到的：網站把播放器放大到整頁的假全螢幕。

### MSE 錄製（`RecordingEngine`，`builtin/webmse`；2026-12-23）

給自己拼分段播放、代理又認不出清單的網站。面板的「MSE 錄製」打開時，網頁一創建 MSE 物件就先問；「全螢幕時詢問下載」（見「全螢幕偵測」）打開時，
照常播放，影片進全螢幕才問。
取消照原本的方式播，建立的話這個網頁原樣移進任務。

- 照「插件的四區」走：app 送 `mediaSource` 事件給 UI 邏輯（`ref`、`title`、`url`、`tab`；全螢幕偵測送的是 `fullscreen`），介面用 `tasks.create` 帶著代號建立任務，
  使用者同意後 `RecordingEngine` 拿到 `MediaSourceHandle`（網頁和它的 MSE 物件）。沒有插件接手就照原本的方式播。一個網頁一次只問一次，廣告和正片一起算。
- 名稱：請求帶的是當時的標題；網站的標題常常晚一點才換（YouTube 開始播時還是「YouTube」），視窗開著時沒動過的欄位跟著換，
  開始之後由引擎補（`RecordingTitles`）：每支影片記住它播放時的標題，任務用最長那支的，所以廣告、播完自動換下一支都不影響。

- 網頁裡的腳本 `Core/Browser/MediaSourceScript.js`（DMApp）（網頁自己的 world、文件開始時、所有 frame，開關開著才注入）把
  `ManagedMediaSource`／`MediaSource` 換成我們的物件。使用者回答前它不發 `sourceopen`，所以什麼都不會播。
  - **取消**：物件背後接上真的，之後全部轉過去；同一個網址不再問。
  - **旁觀**（`watch`，2026-12-25；全螢幕偵測打開時用，`KEEPS`）：一開始背後就是真的 MSE，照常播放，餵進去的資料同時交給 app。影片要進全螢幕時才問（`FullscreenScript.js`）。
    取消後繼續旁觀，下次進全螢幕再問，還是整部都在。
  - **中途接手**（`takeOver`）：同意後拆掉真的 MSE，用已經有的資料從同一個位置接下去，網頁不用重新載入，也不知道換過。要讓網頁知道影片「又開始播了」，
    不然 YouTube 的直播什麼都不抓。只錄被問的那個 `<video>`，其他的停下來。等回答時網頁換了 MSE（廣告到正片），問的就改成新的那個（`instead`）。
  - **建立任務**：資料不進真的 MSE。我們的 `SourceBuffer` 只讀 `moov`、`moof` 裡的時間來回答 `buffered`，位元組原樣交給 app。
    `<video>` 也要跟著模擬（`currentTime`、`buffered`、`readyState`、`paused`、事件等），因為播放器看它決定下一段抓什麼。
  - **時鐘**是我們的，不必照 1 倍速：緩衝保持在播放器平常的八成以上（太低它會降畫質），播放器閒著不抓時才放掉更多。
  - **去哪裡**（`Shadow.next`）：記著已經有哪些、還缺哪些，照 architecture-next.md 第 5 節「最後要補齊」的順序挑下一塊，
    不是照順序就會到的（前面 10 秒內），才讓網頁跳過去。網站從上次看到的地方開始播時，前面也這樣補。
  - 一個地方 10 秒沒有東西進來（段落平常就隔很久的，等平常間隔的 4 倍）就先去補別的，最多試 3 次。還是缺的話網頁留著，任務變成「需要處理」，
    列出缺哪一段：「重試」再試一輪，「直接儲存」就這樣存。網頁自己又拿到了，就接著補完。
  - **範圍**（`Source.settle`；引擎選項在 `Core/WebDownload/RecordingRange.swift`）：`from`、`to`、`next`。沒寫 `from` 時，兩小時以內整部，更長的從目前位置前 10 分鐘。
    只用在一分鐘以上的影片，廣告整支存。以整個分段為單位抓，完成時裁到範圍（從前一個關鍵畫面開始；範圍記在檔案旁邊的 `.part`）。
    `to` 到了就完成，網頁不會收到 `ended`，所以不會自己跳下一支。
  - **往前跳**：接手後先跳到範圍的開頭。網頁把位置改到比較後面的地方，那裡就是它給得出的最早的地方。YouTube 的直播會把 `<video>` 直接拉回現場，
    要透過網頁登記給系統控制項的 `seekbackward` 跳（給相對秒數；它自己的時鐘不一樣）。頻道不給倒帶的只試一次就從當下錄：一直試，它的播放器會整個重來。
  - **直播**有的說自己有長度（YouTube：現在再加一小時）。20 秒裡收到的內容差不多 20 秒長，或長度超過一天，就當成直播。
  - 只答應 MP4（`isTypeSupported`、`decodingInfo`），不讓網頁在 Worker 裡開 MSE。任務的網頁以為自己一直在畫面上。
  - **不出現在系統的播放控制裡**（`silence`）：變成任務後，網頁登記的 `mediaSession` 處理函式和 `playbackState` 都不再交給系統，只留給我們自己跳位置用。
    不然別的聲音一開始（App 自己的播放器、別的 app、電話），WebKit 就會呼叫網頁的「暫停」，下載跟著停。模擬器不會送出這種打斷；
    測試用 `setAllMediaPlaybackSuspended`，在 WebKit 裡走的是同一條路。
  - **暫停**（使用者 2026-12-26 定）：
    - App 播放器的暫停只停播放，不影響下載；拖動才會改變先抓哪裡。
    - 網頁裡的暫停就是暫停，一秒後自動繼續（`wake`），不分是網站停的還是使用者按的。
    - 這份文件補的，還沒確認：還沒有新資料就又停住，等的時間加倍，最多 30 秒；只叫最後在播的那一支，網頁正在播別的（例如廣告）時不叫。任務本身暫停時不叫。
- `MediaSourceHook`（一個瀏覽器一個，名稱是隨機的）把訊息分給每個網頁的 `MediaSourceRecorder`；每個媒體來源由一個 `RecordedFile`（DMCore，純 Swift）
  寫成一個檔案 `Staging/recordings/<代號>/<第幾個來源>.mp4`，不重新編碼。
  - 錄的時候是只會變長的 fMP4，所以錄到哪裡就能播到哪裡，app 被關掉後資料也還在。網頁說了影片多長就寫在檔案開頭（`mehd`）。
  - 錄完在同一個檔案補上索引，變成一般的 MP4；每個位元組都留在原來的位置，正在播的不受影響。
    後來的分段取代重疊的部分，換畫質時一軌多個格式，兩軌都沒有的空洞收掉。
    兩段交界處的時間有進位誤差，差不到四分之一個影格不算重疊，不管哪一段先到都一樣。
- 每個媒體來源錄到 1 秒就是任務裡的一個檔案，馬上看得到、可以播；最長的用任務的名字，連播的其他影片用自己的標題，廣告（和影片在同一頁）加編號。
  廣告播完、網頁換到下一支時，廣告的檔案先完成，任務繼續。
- 類型是「未知」：只錄到一支是檔案任務，兩支以上（前面有廣告）是同名的資料夾任務，最長的那支用影片的名字。
- 「打開網頁」是除錯用的（使用者 2026-12-26 定）：用來看播放器的狀態，要操作也可以。這個畫面隨時能關，下載會繼續；
  會弄壞任務的是裡面的網頁換到別頁（點連結、網頁的上一頁），播放器就沒了。每次打開都提醒這件事。遇到引擎沒處理的情況、影片停住時，使用者可以在這裡按播放，讓下載接著跑，並回報。右上角的「回報問題」開 GitHub 的 issue 頁。
  它從下往上滑出，左上角是往下的箭頭，也可以往下拖收起來（使用者 2026-12-26 定：往左的箭頭會被當成網頁的上一頁）。
  網頁的邊緣滑動返回在交給任務時關掉。
- 任務（`RecordingSession`）拿著網頁本身，沒人看時放在視窗最底層。播完後等 `next` 秒（預設 4），網頁沒有接著播就存檔；直播要自己按結束。
  假物件的事件一律排到網頁目前的呼叫之後才發（跟瀏覽器一樣），否則網頁在 `endOfStream()` 之後才掛的 `ended` 監聽會漏掉。
  不能續傳：app 被關掉、網頁的程序死掉後，只能把收到的部分存成影片。有 DRM（`encv`、`enca`）就失敗並說明。
- 背景：沒有東西在播，所以 WebKit 沒有影片可以暫停；app 本身要靠 iOS 26 的持續處理任務（`BackgroundPermitService`），沒有就停在
  「需要前景」。**不用無聲音訊**（使用者定，2026-12-23）。iPhone 上的背景行為還沒實測；模擬器沒有持續處理任務，也不會真的凍結 app。
- 總大小是可選的（`TaskEntry.expectedBytes`）：直播、伺服器沒給長度的檔案都沒有。這時只顯示已收到和速度，不畫進度條、不算剩餘時間
  （一條空的進度條看起來像 0%）。持續處理任務的進度條例外：系統規定要有進度，沒有進展的會優先被結束，所以
  `TaskTotals.systemProgress` 把未知的部分當成「永遠還有 1 GB」，條會動但不會滿。
- 測試：`MediaRecordingTests`（真的 H.264、AAC，逐格核對）、`MediaSourceScriptTests`（真的 WebKit 頁面）。

### HLS／DASH（`StreamEngine`，DMCore；`AppleStreamTools`，DMApple）

2026-12-20 起（第 17 節階段 6）。

- 選引擎：網址的副檔名是 `m3u8` 或 `mpd`（含查詢字串）時選 `builtin/hls`（`EngineDeclaration.hls`）。嗅探到的
  HLS／DASH 用代號提出時也是。
- 偽裝的清單（2026-12-23）：型別和副檔名都不像清單的 GET 回應，代理把解壓後的前 512 位元組給 app 看
  （`WebProxyHandler.wantsBeginning`、`began`），開頭是 `#EXTM3U` 算 HLS，`<…MPD` 算 DASH。用代號提出時 app 指定 `builtin/hls`
  （`PluginRequestRef.engine`），不看網址。
- 讀清單（`HLSPlaylist`、`DASHManifest`，DMCore 的 `Streaming/`）：
  - HLS 主清單：選最高畫質的變體（`HLSMaster.choose(height:)` 可以指定高度），有獨立音軌時一起抓。
  - HLS 媒體清單：分段、`#EXT-X-KEY`（只支援 `AES-128`；同一把金鑰只抓一次；沒寫 IV 時用分段序號）、
    `#EXT-X-MAP`（fMP4 的初始化區段）、`#EXT-X-BYTERANGE`（用 `Range` 取）。
  - DASH：第一個 Period。`SegmentTemplate`（`$Number$`、`$Time$`、`$RepresentationID$`、`$Bandwidth$`、格式寬度、
    `SegmentTimeline` 含 `r`）、`SegmentList`、單一檔案；`BaseURL` 從 MPD 一路繼承下來。選最高畫質的影像和一個音訊。
    單一檔案寫了 `SegmentBase` 的 `indexRange` 時，先抓開頭的索引（`sidx`，`SegmentIndex`），再照索引用 `Range` 一段一段抓；沒有索引就整個檔案當一段。
  - 每一段記下在影片裡的位置和長度（HLS 的 `#EXTINF`，DASH 的時間表；都沒寫就平均分），加起來就是總長度。
  - 不做的，任務失敗並說明：直播（HLS 沒有 `#EXT-X-ENDLIST`、DASH `type="dynamic"`）、`AES-128` 以外的加密（SAMPLE-AES、DRM）。
- 下載：每個清單、金鑰、分段都是一筆背景傳輸（`TransferService`），放在任務工作資料夾的 `stream-parts/`。同時最多 4 個。順序：每一軌的第一段、
  播放器正在等的地方（`priority` 的 `times`；照時間，影像和聲音交錯）、其他照影片的順序；分段要用的金鑰和初始化區段排在它前面。一個檔案失敗重試 3 次，還是不行時任務失敗：「下載失敗（檔名）：原因」，已經下載的留著，繼續時接著做。
- **邊抓邊寫**（2026-12-25）：分段一到就寫進成品，然後刪掉，所以可以邊下邊播，最後也不用再合併。成品和 MSE 錄製共用 `RecordedFile`：
  下載中是只會變長的 fMP4，不管先抓到哪一段都接在後面；全部到齊後在原檔補上索引，變成普通的 MP4。
  - 一次寫一段（背景執行緒）：需要時解密；是 fMP4 就直接用，不是的（MPEG-TS、AAC）由媒體核心轉成 fMP4（`MediaCore.fragment`），不重新編碼，每一格留著原本的時間。
    分段前面被塞了別的東西（例如圖片的開頭）時，從 TS 的第一個封包開始讀。
  - 時間：清單說大約在哪裡，分段自己的時鐘說確切在哪裡。每個不連續區段（`#EXT-X-DISCONTINUITY`）和每一軌記一個差值，影像和聲音盡量共用同一個；影片從畫面的第一段開始算 0。
    每一段都從 0 起算的（單純的 AAC）接在前一段後面。
  - fMP4 標頭裡的 edit list（`edts`）說每一軌從哪裡開始播，照著移；影像和聲音靠它對齊。網頁的 MSE 不看這個。
  - 每一軌的第一段都到了才開檔，因為檔頭要寫出所有的軌。
  - 有人在等的分段標成優先（`TransferOrder.isUrgent`，系統的傳輸優先權）；播放一部影片時，其他 HLS／DASH 任務只留一條連線。
    系統對一台伺服器最多同時連 4 條，而且不照順序開始，不這樣做的話播放器等的那段會被擠掉。
  - 讀不了的分段重抓，3 次都不行就少這一段（`FilmTimes.lost`）；一段都沒寫進去過才算失敗。
  - app 在背景被暫停時分段照抓，回到 app 才寫進去。
- 進度存在任務的 `engineState`（`StreamEngine.Plan`：階段、清單、軌、已抓到和已寫進去的分段、時間的差值），重開 app 從這裡接著做；完成後清掉。
  繼續時 `RecordedFile.goOn` 把檔案剪到最後完整的地方再接著寫，軌的編號和時鐘不變。寫進去了、還沒記下來 app 就被關掉的分段會重抓，但不會寫兩次。
- 檔名：描述檔的名稱去掉 `.m3u8`／`.mpd` 加上 `.mp4`；名稱太一般（`index`、`playlist`、`master` 等）時用網站名稱。
- 進度文字：「讀取播放清單」、「分段 x/y」；大小在收到 3 個分段後照時間估算。
- 刪除任務：停掉傳輸，刪掉工作資料夾、還沒完成的影片和任務記錄（選了刪檔案時也刪成品）。
- 解密和轉檔由平台提供（`StreamMediaTools`）：iOS 是 `AppleStreamTools`（CommonCrypto 的 AES-128-CBC，加上媒體核心）。沒有工具的平台只做不用解密、不用轉檔的（例如單軌 fMP4、DASH 單一檔案）。
- 驗證（2026-12-25，邊下邊播）：模擬器上四分鐘的影片做成 TS 的 HLS、影音分開的 fMP4 HLS、有索引的 DASH。下載中播放、拖到還沒抓的地方、中途強制關掉 app 再開，
  成品的 7200 格畫面和來源逐格相同，時間沒有偏移。
- 驗證（2026-12-20）：DMCore 的 `StreamTests`（清單解析，引擎用假的工具跑加密 TS、主清單加獨立音軌、DASH、失敗、直播）；
  DMApple 的 `StreamToolsTests`（ffmpeg 做的加密 H.264＋AAC 和 HEVC＋AAC 片段，輸出用 AVFoundation 讀、每一幀都能解碼）；
  模擬器上從嗅探到的 `.m3u8` 下載成 MP4（ffprobe：H.264 160x120 75 幀、AAC 立體聲、3.04 秒，`ffmpeg -f null` 解碼沒有錯誤）。

### 程式和 app 之間的函式（`Wasm/wit/indium.wit`；`Program/`，DMRuntime）

2026-12-25 改成這樣：介面只定義一次，寫在 `Wasm/wit/indium.wit`，五種執行方式（JS、WASM 各有任務和守護進程，Linux 只有守護進程）用同一批函式、同樣的參數。

| 型別 | 做什麼 |
|---|---|
| `ProgramCalls` | 程式呼叫的全部函式，在這裡回答。`now` 是馬上回的，`ask` 是要等的。新的函式只加在 WIT 和這裡 |
| `Program` | 一支在跑的程式：`call("engine.start", …)`、接手任務的資料夾、結束。實作有 `ScriptProgram`、`WasmProgram`、`LinuxProgram` |
| `ProgramEnvironment` | `env` 對應到哪一種 `Program` |
| `PluginTaskEngine`、`PluginDaemonEngine` | 只有兩個引擎：一個任務一支程式，或整個插件一支。跑哪種環境都一樣 |
| `ProgramSockets` | 底層連線能不能用：看宣告、防火牆、查過的網域 |

- 傳法：JS 是 `indium.js` 包成 `indium.*`；WASM 照 WIT 的型別自動轉成 JSON（`Wasm/host/src/json.rs`，不為每個函式各寫一份）；Linux 是一行一個 JSON，用名稱呼叫。
- JSON 的規則寫在 WIT 檔的開頭和網站的「介面」頁。
- 測試 `ProgramTests`：同一個插件（`Tests/ProgramTests/Probe`）用 JS、Rust、Go 各寫一份，五種執行方式跑同一串情境，答案必須一樣。WASM 有三種：Rust 配 0.3、Rust 配 0.2、Go。
  `InterfaceTests` 對照 WIT 和 `ProgramCalls`、`indium.js`，少一個函式就失敗。
- **登入和底層連線**（使用者 2026-12-25 定）：插件同時宣告了登入（`cookies`）和 `sockets`，就當作讀得到登入（`AreaPermissions.readsCookies`）：
  `jar.read` 給它宣告的網站的 cookie，安裝畫面寫「讀取登入資料」，更新時第一次同時要這兩樣會再問。只有登入的用得到、看不到。

### 插件的引擎（`GopeedEngine`、`PluginTaskEngine`、`PluginDaemonEngine`，DMRuntime）

有引擎區的任務插件和守護進程型插件，每個啟用的插件註冊一個引擎，id 就是插件 id（`PluginService.syncEngines`）。安裝、移除、
啟用、停用插件時重新同步；換了引擎的任務排在最前面，重新開始（`TaskCoordinator.restartRunning`）。

- **Gopeed 轉換的擴充**沒有自己的引擎，共用一個 `builtin/gopeed`（`GopeedEngine`）。`onResolve` 的結果是一個任務，裡面每個檔案各自跑：

  | 時間點 | Gopeed 事件 | 之後 |
  |---|---|---|
  | 開始或繼續 | `onStart`，依安裝順序跑每個符合的擴充 | 照改好的請求建立子任務，引擎自動選；`blob:` 交給 `builtin/webobj` |
  | 子任務失敗 | `onError` | 有人呼叫 `ctx.task.continue()` 就從 `onStart` 重來；最多連續 5 次 |
  | 子任務完成 | `onDone` | 這個檔案完成 |

  哪些擴充的事件會跑，和 Gopeed 一樣看 manifest 的 `match.urls`（比對原始網址）或 `match.labels`（比對請求的 label）。每個擴充仍各自一個沙盒，權限和儲存分開。
  只有任務事件、比對所有網址的擴充（tor）沒有 `onResolve`：使用者貼的連結沒有人解析時，也交給 `builtin/gopeed`（`.torrent` 除外）。
- **為 Indium 寫的插件**：`PluginTaskEngine`，每個任務一支程式：`env: "js"` 是 QuickJS（API 見下面「插件的 JS API」），`env: "wasm"` 是 WASM（見下面「WASM 環境」）。
- **守護進程型**：`PluginDaemonEngine`，整個插件一支程式：JS、WASM 或 Linux（見下面「守護進程型插件」）。
- 任務的程式只服務一個任務；守護進程的每個呼叫帶任務代號。
- `start` 多帶 `files`：任務的每個檔案（`name`、`path`、`size`），引擎照它把檔案寫在任務資料夾的 `path/name`。
- 引擎回報的檔案都不是任務新增時那一個（例如壓縮檔解開成別的檔案），第一個就頂替它（同一個項目改名），
  之後的再加新項目。只有一個檔案的任務才用檔名當任務名稱。
- **前景**：JS 只在前景跑。正在等子任務的任務不算「只能前景的工作」，進背景時 runtime 結束、子任務照常進行，
  完成或失敗時 app 被叫醒再開 runtime 處理。還在跑 JS 的任務標成「已暫停・需要前景」，iOS 26 起先試背景許可。
- 任務的進度、狀態、要記住的資料（`save`，重開後從 `savedState` 接著做）都照引擎契約回報。

## 插件

插件格式第二版（`plugin.json`，`PluginManifest`，DMCore），照規劃文件第 4 節：

| 欄位 | 說明 | 目前 |
|---|---|---|
| `type` | `task`（任務型）、`daemon`（守護進程型）或 `script`（附加腳本型，見下面「使用者腳本和附加腳本」） | ✅ |
| `operation` | 操作區：操作邏輯（`entry`）和介面網頁（`pages`） | ✅ |
| `engine` | 引擎區：`env: "js"`、`env: "wasm"`，或 `modules: ["gopeed"]`（轉換的 Gopeed 擴充）。`accepts` 認得哪些輸入（網址規則、副檔名、scheme）、`parameters` 一個任務收什麼、`newTask` 新建任務視窗的欄位；守護進程的在 `runtime` | ✅ |
| `runtime` | 守護進程型的執行環境：`env`、`entry`、`pages`、`permissions`；`linux` 另有 `image`、`overlay`、`init`、`args`、`port`、`ui` | `js` ✅；`linux` ✅ |
| `settings`、`taskOptions`、`taskInfo` | 宣告的欄位（見下面「宣告的欄位」） | ✅ |
| `accounts` | 登入的網站（登入頁、判斷登入完成的 cookie），見下面「登入」 | ✅ |
| `operation.browser` | App 畫的瀏覽器（分頁、網址列、插件的工具列按鈕），見下面「插件的瀏覽器」 | ✅ |
| `operation.scripts` | 注入瀏覽器網頁的 JS（match pattern、`includes`／`excludes`／`excludeMatches`、`requires`、`runAt`、`frames`） | ✅ |
| `operation.pages` | 插件的畫面，第一個是主畫面：`entry` 是插件包裡的 HTML，`url` 是一個網站（外網 WebView，見「插件的瀏覽器」）。兩個只能寫一個；寫 `url` 的不能同時有 `browser` | ✅ |
| `operation.browser.attach` | 開放哪些附加腳本跑在這個瀏覽器：`auto`（自動載入）、`manual`（勾選後載入），值是 `"*"` 或插件 ID、`<市場>/*` 的清單 | ✅ |

- 每一區有自己的權限（`AreaPermissions`）。
- **預裝插件**（使用者 2026-12-25 定）：「網頁下載」「網頁媒體」放在 app 的 `PreinstalledPlugins/`，`PluginRegistry(preinstalled:)` 第一次啟動時裝進
  `Plugins/official/`，之後就是官方插件目錄的插件：可以停用、移除，從插件目錄更新。
  - 裝過的 id 記在 `PluginState/preinstalled.json`，所以使用者移除的不會再出現。
  - 更新 app 時，附的版本比裝著的新才換；設定、停用、防火牆都留著。
  - 圖示用 `scripts/draw-plugin-icons.swift` 畫。
  - 內建插件（`builtin/`）只剩 BitTorrent 和 ed2k 兩份設定，不能停用和移除。測試插件（`Samples/indium-plugin-hello`）不放進 app，在官方的插件商店(Extra)。
- **圖示**：`plugin.json` 的 `icon`。裝好的從插件資料夾讀（`PluginIcon`），還沒裝的從插件目錄抓（`OfferIcon`、`MarketService.icon`），
  照清單裡的雜湊檢查，存在 `Library/Caches/Market/icons`。作者的圖先看尺寸、縮成要顯示的大小才解開（`PluginPicture`）。
- **API 版本**（使用者 2026-12-28 定；`PluginAPI`、`PluginAPIRange`，DMCore）：`PluginAPI.version`，現在是 `1.0.0`。Alpha 期間固定是它，下面的規則從 alpha 結束開始算。
  - **什麼時候增加**：看 `indium.wit`、`indium.*` 和 `plugin.json`。第一個數字是不相容的更動，也就是照舊版寫的插件可能會壞：拿掉、改名、改參數或意思。
    第二個是增加了東西，第三個是修正。
  - 插件寫能用的範圍：`"apiVersion": "1.2.0"` 是從 1.2.0 起、第一個數字一樣的版本，沒寫是 `1.0.0`。能用不只一個第一個數字的寫
    `{ "min": "1.2.0", "max": "2.0.0" }`，到第一個數字和 `max` 一樣的為止。`max` 不能省略：沒有人知道以後的版本會怎樣。
  - 不在範圍裡的不能安裝（`PluginRegistry.install`）。App 更新後才不在範圍裡的留著但不執行（`isIncompatible`，`isActive` 是 false），使用者的開關不動，更新到合的版本就恢復。
  - 內建的（`builtin/`）和 App 自己轉換的（`compat`）不看。
  - 程式讀得到現在是哪一版：`context.apiVersion`，JS 是 `indium.apiVersion`。
  - 第一個數字增加的時候，`PluginAPITests.testOurOwnFit` 會指出這個 repo 裡哪些插件還沒說它能用。
- 插件可以停用（插件設定頁的「啟用」）：引擎拿掉，也不再問它連結和檔案。

### 宣告的欄位與標準設定頁

- 欄位類型：`string`、`number`、`boolean`、`select`（`string` 有 `options` 也算）、`secret`、`account`、`action`，`taskInfo` 另外有 `link`。
- 插件清單的設定按鈕打開 app 的標準設定頁（`PluginSettingsView`）：啟用開關、`settings` 的欄位、
  不支援的功能（轉換時記下的）、各區的權限、版本和作者、插件的紀錄。
- `secret` 的值存在 Keychain（`KeychainSecrets`，`AfterFirstUnlockThisDeviceOnly`），不寫進設定檔；移除插件時一起刪掉。
- `required` 的欄位沒填，插件清單顯示「需要設定」（缺的是 `account` 時顯示「需要登入」）。
- 任務詳細頁進度旁的設定按鈕打開引擎宣告的 `taskOptions`。改了就以 `update` 送給引擎，也存進描述檔的 `options`，
  引擎沒在跑時下次 `start` 一起給。`action` 欄位是按鈕，送出它的名稱，不存起來。
- `account` 欄位是「登入」一列，登入後變成「已登入」和選單（重新登入、登出）。插件宣告了帳號但沒有 `account` 欄位時，設定頁另外列一區「登入」。
- 插件的紀錄：擴充的 `gopeed.logger`、`indium.log` 和引擎錯誤，每個插件留最近 300 行（`PluginState/<插件>/log.txt`）。

### 登入

- **登入視窗**（`App/UI/LoginView.swift`）：app 畫的網址列和鎖頭，裡面是真的網站，用插件自己的網站資料。
  宣告的 `doneWhenCookie` 出現或換了值就自己關掉；沒宣告時由使用者按「完成」。視窗裡不跑插件的腳本。
- **什麼時候打開**：設定頁按「登入」；新建任務時引擎的 `onAdd` 回 `indium.needsLogin(...)`，開完自動重試；
  任務等登入（`DownloadTask.needsLogin`）時任務頁的登入按鈕，登入後 `TaskCoordinator.resumeAfterLogin` 讓這些任務繼續。
- **登入過期**：插件提出的檔案用 `cookies: "jar"`，下載收到 401 或 403，`TaskStore.recordHTTPFailure` 把任務設成等登入，
  而不是失敗。URLSession 引擎和 `HTTPDownloadEngine` 都走這裡。
- **登入資料**：DMKit 的 `CookieJar`。iOS 上是 `PluginCookieJar`（App）：插件的 `WKWebsiteDataStore`（`WebKitCookieJar`，DMApple），
  加上本機代理替它收著的 HttpOnly cookie（`WebProxyCookieVault`，見「本機代理」的「託管的 cookie」）。
  登入視窗、插件的瀏覽器、操作邏輯、下載共用同一份；託管的插件寫入 HttpOnly 的 cookie 時寫進代理那份。
- **`permissions.cookies: "managed"`**：插件拿不到 cookie 的值。
  - `fetch(url, { credentials: "jar" })`：app 每一跳都帶上 cookie，收下 `Set-Cookie`，回應裡不給插件看 `Set-Cookie`。
  - 任務的請求 `cookies: "jar"`：每次開始下載時才讀出 `Cookie`（`EngineStart.cookieHeaders`），不存進任務檔。
  - `indium.jar`：`has(host, name)`、`clear(host)`，以及整份登入狀態的 `save` / `load` / `remove` / `list`（`CookieSnapshots`，
    存在插件的狀態資料夾，插件只拿得到名稱）。
- **登出**：清掉這個帳號網站的所有 cookie（同一個網站的判斷見 `PluginAccount.sameSite`）。

### 前端的隔離

- **每個插件有自己的網頁資料區**：使用 `WKWebsiteDataStore(forIdentifier:)`，所以最低支援 iOS 17。刪除插件時一起刪除這個資料區。
- **網頁只能從插件自己的資料夾載入**：網址是 `ext://<插件>/…`，由 `PluginSchemeHandler` 只從該插件的資料夾讀檔，路徑跳不出這個資料夾。
- **網頁只能連自己的來源**：CSP 設定 `connect-src 'self'`。`/api/…` 交給插件的操作邏輯（下面「介面：HTTP 形式的接口」），
  對外連線由操作邏輯照它宣告的網路權限去連。
- **導覽被鎖住**：頁面只能停在 `ext://`，也不能開新視窗。
- **頁面沒有 app 的 JS 接口**：要什麼都經過 `/api/…` 請操作邏輯做。

### 介面：HTTP 形式的接口（`OperationLogicHost`，DMRuntime；`PluginSchemeHandler`，App）

- 插件的頁面（主畫面、瀏覽器的面板）用標準的 `fetch('/api/…')`。`PluginSchemeHandler` 把它轉成
  `PluginHTTPRequest`（方法、路徑、查詢字串、標頭、內容），交給 `OperationLogicHost`，回應原樣交回頁面。
  不開真的 port。
- 操作邏輯 `indium.operation.onRequest(async (req) => …)`：`req` 有 `method`、`path`、`query`、`headers`、`body`
  （不是文字時是 `bodyBase64`）、`json()`。回 `{ status, headers, body }`（`body` 是物件就送 JSON）、`{ bodyBase64 }`，
  或直接回一個值（JSON，200）。丟出錯誤是 500，沒註冊是 404。回應裡的 `Set-Cookie`、CSP 不會交給頁面。
- **整個插件一個操作邏輯**，用引用計數決定壽命（使用者 2026-12-25 定）：畫面或分頁打開時啟動，最後一個需要它的沒了就結束，不等閒置。
  算數的是開著的頁面和分頁（包括交給任務的，`OperationLogicHost.hold`）、等使用者的提問和新建任務視窗、還沒回答完的請求和事件。
  插件停用、移除或更新時也停掉（`PluginService.syncEngines`）。
- 一個請求最久 15 分鐘（`tasks.create` 要等使用者）；JS 每段執行仍然是 60 秒上限。
- 還沒做：串流回應和 server-sent events（現在整個回應一次交回）。

### 提出任務（`indium.tasks`）

| 呼叫 | 權限 | 說明 |
|---|---|---|
| `indium.tasks.create({ name?, files, folder?, engine?, origin?, request? })` | `operation.permissions.tasks` | 建立任務的唯一入口。打開新建任務視窗，使用者可以改、可以取消（回 `null`）。`files` 和 `onAdd` 回的格式一樣，也可以只寫網址或 `{ ref }`。一個任務、一個引擎：`folder` 沒寫時，多個檔案是資料夾、一個檔案是檔案。`engine` 寫 `self` 或引擎 ID；沒寫由 app 選，單檔時使用者可以換。回 `{ id, managed }`；守護進程的資料夾任務會拿到能用的 handle（`managed: true`）。App 在背景時回錯誤 |
| `indium.tasks.handle(id)` | 同上 | runtime 重新啟動後拿回 handle；不歸這個插件管時回 `null` |
| `handle.add(files)`、`info()`、`pause()`、`resume()` | 同上 | 加檔案（只有資料夾任務；App 在背景也行，因為不是新任務）、讀狀態和檔案、暫停、繼續（要前景）。不能改名、搬位置、刪檔、刪任務 |
| `indium.tasks.onAnswer((request, handle) => …)` | 同上 | `create` 的視窗開著時 runtime 被結束（例如 App 進背景），使用者的回答在下一次啟動時交回；`request` 是 `create` 時給的名字。只在記憶體裡，App 結束就沒了（任務還在 `tasks` 裡） |
| `indium.tasks.mine()` | 同上 | 這個插件建立的任務、跑在它引擎上的任務，和列表看到的一樣：`id`、`title`、`state`、`received`、`expected`、`engine` |

- 插件交來的單一檔案，視窗的「自動」只問內建引擎，不會再轉給別的插件（瀏覽器交來的下載也是）；指名的引擎照樣先問它的 `onAdd`。
- `{ ref }`：`download` 事件或嗅探給的代號，app 換成自己留著的請求。
- 等使用者回答時（`OperationLogicHost.waitForUser`），插件的程式不會結束。
- handle 的判斷在 `PluginTaskHandles`（DMRuntime）：守護進程型、插件開著、任務的 `managedBy` 是它。任務詳細頁顯示
  「由「X」管理」和「收回管理權」；停用或解除安裝插件時一起收回（`TaskCoordinator.releaseHandles`）；任務刪掉就沒了。
- `indium.on('task', (e) => …)`（2026-12-22）：這個插件的任務（`mine()` 列的，加上它有 handle 的）換狀態或被刪掉（`state: "removed"`）時收到
  `{ task }`，欄位和 `mine()` 一樣。進度不送，要的話問 `mine()`。只送給正在跑的 runtime，不為了它啟動，也不延長閒置時間
  （`PluginTaskEvents`、`OperationLogicHost.notify`）。Linux 的守護進程沒有。

### 新建任務視窗（`NewTaskView`、`NewTask.swift`，App）

- 兩個按鈕（使用者 2026-12-24 定）：「新增下載」打開文字框；「打開檔案」打開檔案選擇器，選好之後同一個視窗裡是那個檔案（一次一個任務）。
  有開著的引擎宣告了副檔名（`AppModel.fileEndings`）才有「打開檔案」，所以 Indium SE 一開始沒有。
- 文字框一行一個連結；一行裡有好幾個連結時拆開（`LinkText.lines`）。不是連結的行標紅，「下載」按不下去。`PasteButton` 把剪貼簿接在後面。
- 表單是 `NewTaskForm`：每一行各自問引擎（`TaskCoordinator.workOut`），結果是 `EnginePlan`。「引擎」選「自動」就照順序問，選一個就只問它；清單只列吃得下每一行的。
- 引擎回了檔案清單的，列出來勾選（`FileChoiceRows`）。清單還沒出來時有開關「清單出來後讓我選」（預設開），「下載」可以先按（`NewTask(unlisted:)`）。
- 兩行以上、同一個引擎、而且它收 `url[]`：開關「合併成一個任務」（預設開），資料夾名稱預設是共同的網域，沒有就用日期（`EnginePlan.folderName`）。
- Indium SE 的任務上限數合併之後的任務（`NewTaskForm.Unit`），不數行。
- 「下載」一次建立；失敗的行留在視窗，附上錯誤，成功的行拿掉。
- 打開方式：下載列表的按鈕、`indium://add?url=…`（可以有多個 `url=`，一個一行）、從別的 App 打開的 `magnet:`、`ed2k:` 和檔案。
  都只填進視窗，由使用者按下載。iOS 要在編譯時就寫好能打開的副檔名，所以從別的 App 打開檔案只有完整版的 `.torrent`、`.emulecollection`。
- 所有建立任務的路都經過這個視窗（2026-12-22，architecture-next 第 7 節「新任務一律經過使用者」）：插件的
  `tasks.create`，網頁下載（代理接手前先問、長按「下載連結」、`<a download>`、WebKit 存的 blob／data），
  `GM_download`。一次只開一個，其他的排隊，等上一個完全關掉才開（`openQueuedNewTask`）。等視窗回答的地方用 `AppModel.askNewTask`（回新加的任務 ID）。沒有不經過視窗的路。
  App 在背景時建立任務直接回錯誤（`AppModel.requireForeground`，看 `scenePhase`），更新已有的任務不受影響。
- 固定欄位：「任務名稱」（預設檔名）、「檔名」或「資料夾名稱」、「下載位置」（`SaveFolderPicker`：Documents 底下的資料夾，
  可以新增；下面是 App 外面用過的位置，左滑可以拿掉）。
  - **任務的資料夾不能選**（2026-12-22，`OwnedFolders`）：資料夾任務的資料夾和它裡面的都不行，因為刪除那個任務和檔案時整個資料夾會刪掉。
    選擇器把它們顯示成灰色，寫出是哪個任務的；按「下載」時再檢查一次（`TaskCoordinator.checkFolder`）；改路徑（`edit`）也檢查。
    沒問使用者就加進來的，協調器改放最上層。任務移除之後，留下的資料夾就能選。
  - **記住上次的資料夾**（2026-12-22，`AppModel.lastDirectory`）：每個引擎各記一個，「自動」用它將會選的那個引擎。資料夾不見了、或變成任務的，就回到最上層。
- 引擎的欄位：`PluginField.advanced` 的欄位收在「顯示詳細資料」裡（必填又沒值的不收）。請求本身的參數（標頭、Cookie、代理…）由引擎的填法決定，不當成插件的選項。
- 四種開法（`NewTaskRequest.Subject`）：一般（一行一個連結）；網頁停住的下載或插件交來的一個網址（`HeldResponse` 是一種 handle，「取消」交回網頁，網頁才做得出來的不能換引擎）；
  使用者選的檔案（`PickedFile`）；插件的提議（引擎由插件選好，列出檔案；帶 handle 的只有一個東西、一個引擎，不列檔案）。
- 預先填好的名稱是請求的，使用者改過的才算他取的（`TaskPlacement.defaults`、`chosenName`、`titleChosen`）。插件給的任務名稱不會被引擎取的檔名蓋掉（`titleGiven`）。
  `tasks.create` 的提議是一個資料夾任務，守護進程的會寫「之後由這個插件管理」。

### 一個網址或檔案怎麼變成任務（`TaskCoordinator.workOut`，DMCore；`EngineAdd`，DMRuntime）

創建任務只和引擎區互動（使用者 2026-12-24 定）。內建、JS、wasm、Linux、守護進程都是同一個契約 `DownloadEngine.add(EngineOffer) -> EngineAnswer?`。

- **問誰**：網址照 `EngineSelector.candidates`（網址規則 > 副檔名 > scheme），檔案照副檔名（`candidates(forFile:)`）。指定了引擎時只問那一個。
- **怎麼回答**（介面的 `engine.add`；下面是 JS 的 `onAdd(request, options)`）：

  | 回答 | 意思 |
  |---|---|
  | `null` | 不是我的，問下一個 |
  | `true`，或沒有註冊 | 照原樣收下 |
  | `{ name, files }` | 有這些檔案，給使用者勾選 |
  | `needsLogin`、`needsSettings` | 開登入視窗或設定頁，再問一次 |

- 用 `MessageError` 丟出的錯誤直接顯示，不再往下試。其他的錯誤換下一個一樣精確的引擎，都失敗時顯示第一個錯誤（「「插件名稱」無法解析這個網址：…」），
  不改成直接下載這個網址：那會存成一個網頁檔。
- 一般引擎開一個臨時的 runtime 來問，問完就結束；守護進程問的是一直在跑的那一支。沒有時間限制；視窗關掉就不等了（`EngineAdd.wait`），守護進程也不會為了這個問題繼續跑。
- **先建立，之後再選檔案**：任務記著 `openOffer`，在任務裡接著問。app 拿到清單後問使用者（`chooseFiles`），任務是「需要處理」。
  引擎照原樣收下、開始之後才知道有哪些檔案的，從 `start.choose` 知道使用者還沒選，用 `prompt.files` 問。選過的存在任務裡（`ProgramDesk.known`）。
- **網址規則**和 Gopeed 相同：`<scheme>://<host><path>`，只比對路徑、不含 query，路徑結尾的 `/` 可有可無（`/watch/*` 比對得到 `/watch?v=1`）；`*` 代表任意字元。`*` scheme 只算 http 和 https。`magnet:?xt=…*` 這種規則比對磁力連結。

### Gopeed 擴充的轉換（`GopeedConversion`，DMCore）

- Gopeed 擴充的資料夾裡沒有 `plugin.json`（側載），或市場紀錄寫 `compat: "gopeed@2"`，載入時就轉成第二版的任務型插件：
  - 四個事件的網址規則都由 `builtin/gopeed` 讀原本的 `manifest.json`：有 `onResolve` 的認得那些網址（`EngineDeclaration.gopeed`），只有任務事件的跟著跑（`joins`）。
  - 權限：網路來自市場審過的紀錄，沒有紀錄（側載）就是任何網站。腳本裡用到 `webview` 就給「在網頁裡執行程式」，
    引擎區只能開不顯示的頁面；用到 `getCookies` / `setCookie` 就給「讀取登入資料」。
  - 設定沿用 Gopeed 的 `settings[]`；市場紀錄可以把同名欄位改成 `secret`，也可以列出不支援的功能（`unsupported`）。
- 對到「插件的四區」：`onResolve` 是 Task 的 `onAdd`，`onStart` / `onError` / `onDone` 是 Task 邏輯，`settings[]` 是設定。
- **翻譯模板有兩部分**：每個擴充自動產生一份宣告，加上整個 app 共用一個內建的 Task `builtin/gopeed`。不替個別擴充寫程式。
  `builtin/gopeed` 依安裝順序跑每個符合的 `onStart`，建立子任務下載；失敗跑 `onError`，有人呼叫 `continue()` 就重來；完成跑 `onDone`。
  它要由 app 內建，因為一般插件在自己的沙盒裡，不能執行別的插件；每個擴充仍各自一個沙盒，權限和儲存分開。
  Task 收的參數是請求本身（網址、方法、標頭、Cookie、內容）加上 `labels`：`onResolve` 把 `onStart` 要用的東西（檔案 ID、畫質…）放在裡面，彈窗列成唯讀的「標籤」。
- `onResolve` 回傳的 `blob:gopeed/<代號>` 是 handle，不是網址：彈窗裡唯讀，用 stringify 顯示名稱和大小。`onStart` 才產生的是 Task 內部的事，不經過彈窗。
- 和 Gopeed 一樣照安裝順序：符合的擴充都跑 `onResolve`，後面的看得到前面改過的請求；同一個任務也會依序跑每個符合的擴充。只管 Gopeed 擴充解析出來的任務，不碰其他插件和內建瀏覽器的下載。
- 轉換結果快取在 `PluginState/conversions/`，以轉換器版本和檔案大小、修改時間為鍵。不改擴充的任何檔案。
- 相容層提供的 Gopeed API：
  - 全域物件 `gopeed`：events、info、host.env、logger、settings、storage
  - `runtime.webview`：見下面「插件的網頁（runtime.webview）」
  - `MessageError`：插件丟出這個錯誤時，訊息會顯示給使用者
  - 工作事件裡的 `ctx.task.meta.req` 有 `setUrl`、`putLabel`、`putHeader` 等方法，`onError` 另有 `ctx.task.continue()`。
  - `runtime.blob` 和 `runtime.ffmpeg`：見下面「Blob 網址與影音合併」。
- 實測：Gopeed 官方 YouTube 擴充 2.0.1 原檔不改，經轉換後解析、取得 PoToken、下載 SABR 影音串流並合併，
  由 `builtin/gopeed` 完成（`YouTubeExtensionTests`，預設跳過；iPhone Air 模擬器上也跑過）。
- 市場組織 fork 的五個 Gopeed 擴充（youtube、twitter、pixiv、telegram、baiduwp）原檔不改，從安裝、轉換、解析跑到下載完成，
  選引擎和 app 相同（`GopeedForkTests`，要網路，預設跳過）。twitter、pixiv 的檔案由 URLSession 下載，
  youtube、telegram 由 `builtin/gopeed` 下載。baiduwp 要百度開放平台的帳號，只測沒帳號時會正確報錯。

### 使用者腳本和附加腳本（`UserscriptConversion`、`ScriptAttachment`，DMCore）

使用者 2026-12-21 定：使用者腳本附加到共用的瀏覽器，不寫死是哪一個；有瀏覽器的插件自己決定開放全部或白名單，
直接載入或手動勾選。設計見 architecture-next.md 第 14 節「使用者腳本的相容」，那裡排的五步都做好了（2026-12-21）；
同一天接著做完同一節「對齊官方 Tampermonkey（iOS）的相容性」的六步。

- **附加腳本型**（`type: "script"`）：沒有自己的瀏覽器。操作區只有 `scripts` 和權限，`env` 是 `web`。
  插件列表標「附加腳本」，沒有「執行」。
- **使用者腳本的轉換**：插件資料夾裡有 `.user.js`、沒有 `plugin.json`（側載），或市場紀錄寫 `compat: "userscript@1"`，
  載入時就轉成附加腳本型。和 Gopeed 一樣不改原檔；轉換很便宜，不快取。
  - ID：有市場紀錄用紀錄的；沒有就是 `userscript-` 加 `@namespace` 和 `@name` 的 FNV-1a 雜湊（16 個十六進位字）。
  - 名稱、說明：`@name:zh-TW`、`@name:zh-Hant`… 優先，再來是 `@name`。
  - `@match` → `matches`；`@include`、`@exclude` → `includes`、`excludes`（萬用字元或 `/正規表示式/`，`URLGlob`）；
    `@exclude-match` → `excludeMatches`。`@match`、`@exclude-match` 照 Tampermonkey 的寬鬆寫法讀（`UserscriptMatch`：
    `http*`、host 裡的 `*`、結尾的 `.tld`、port）；和 Chrome 讀法不同的，變成整個網址的 `/正規表示式/`。
  - `@run-at document-start` → `start`；`context-menu` → `menu`（「腳本」選單裡按了才跑）；
    其他（`document-end`、`document-idle`、`document-body`、沒寫）→ `end`。
  - `@noframes` → 只跑主框架；沒寫就連 iframe 也跑。
  - world：只用不經過 app 的 `@grant`（`none`、`GM_info`、`GM_addStyle`、`GM_addElement`、`GM_log`、`GM_getResourceText`、
    `GM_getResourceURL`、`window.close`、`window.focus`）和 `unsafeWindow` 的，跑在網頁的 world；有 `unsafeWindow` 的，
    就算也用經過 app 的 `GM_*` 也跑在網頁的 world；其他跑在插件自己的 world。`@inject-into page` / `content` 直接決定，
    `@sandbox raw`／`JavaScript` 是網頁的 world、`DOM` 是自己的 world。`@unwrap`：網頁的 world，原樣放進去，
    沒有 `GM_*`、不包任何東西。沒有 `@grant` 行時，看腳本用了哪些 `GM_*`。
  - `@run-in` 只寫無痕分頁（或 Firefox 的容器）的腳本不跑：Indium 沒有這些。
  - `@connect` → 網路權限（有市場紀錄時用審過的）。網域包含子網域（`example.com` → `*.example.com`），`self` 不用寫，`*` 是全部。
    側載的腳本用了 `GM_xmlhttpRequest` 卻沒寫 `@connect`，可以連任何網站（和側載的 Gopeed 擴充一樣）。
    用到值的函式給「儲存資料」，`GM_download` 給「加入下載任務」。
  - `@require`：只收市場放好的 `require/<網址的 FNV-1a>.js`，在同一個範圍先跑；`@resource` 是 `resource/<網址的 FNV-1a>`，
    `GM_getResourceText`、`GM_getResourceURL`（`data:` 網址，類型從副檔名猜）讀得到。沒有的列入「不支援的功能」。
    市場的腳本不在裝置上下載程式碼，市場怎麼抓、怎麼固定雜湊見 market.md「使用者腳本」；完整版側載的在安裝時抓一次（下面「側載」）。
  - `@icon`：市場像 `@resource` 一樣放進包裡（不用固定雜湊，抓不到就用預設圖示）。
  - 腳本說明（`UserscriptInfoSection`，設定頁和側載的安裝畫面）：`@antifeature` 排最前面（Tampermonkey 也在安裝前顯示），
    再來是 `@tag`、`@supportURL`、`@copyright`；`@antifeature` 審查報告也標出來。
  - 這一版沒有的 `@grant` 列在 `unsupported`（見下面「還不支援的」），插件設定頁顯示。
- **每個腳本都有的**（`BrowserScripts.userscriptPrelude`，不經過 app）：
  - `GM_info`（`scriptHandler: "Indium"`、`scriptMetaStr`、`injectInto`）；
  - `GM_addStyle` / `GM.addStyle`：用 `adoptedStyleSheets`，網頁的 CSP 擋不到；失敗才插 `<style>`；
  - `GM_addElement`、`GM_log`、`GM_getResourceText`、`GM_getResourceURL`；
  - `unsafeWindow`：在網頁的 world 就是網頁的 `window`。
- **經過 app 的 `GM_*`**（`UserscriptChannel`、`UserscriptHub`，App；規則在 DMCore 的 `UserscriptRules`）：2026-12-21 做好。
  - **通道**：回覆型的 script message handler。獨立 world 叫 `indiumGM`（在腳本自己的 `indium:<ID>` world 裡）；
    網頁 world 的名稱每個瀏覽器、每次開 app 隨機取（`RichBrowser.channelName`，`indium` 加十六進位），只寫在注入的腳本裡，
    網頁列不出 `webkit.messageHandlers` 有哪些名稱。
  - 每個分頁的 user content controller 對每個腳本只加一次通道，之後不拿掉：已經載入的頁面還拿著舊的通道，
    拿掉再加回去，那個頁面的請求就再也送不到（模擬器實測時找到的錯誤）。
  - 每則訊息都重新檢查：腳本還啟用、`@grant` 有寫（`UserscriptRules.isAllowed`）；值要「儲存資料」權限，`GM_download` 要「加入下載任務」。
  - app 傳回去的事件（別的分頁改了值、開的分頁關了、選單項目被按）只放在 `poll` 長輪詢的回覆裡（25 秒內一定回覆），
    不經過網頁看得到的全域變數，所以跨網站抓到的資料不會漏給網頁。
  - **網頁 world 的腳本**（`unsafeWindow` 加上經過 app 的 `GM_*`）：一律在 document-start 注入，先把要用的內建函式
    （`JSON`、`Promise`、`postMessage`…）存進閉包，`@run-at document-end` 的本體等 `DOMContentLoaded` 再跑；`window` 上不放任何東西。
    網頁改得到內建物件、腳本也可能自己把 `GM_*` 交給網頁，這部分靠審查（審查報告會標出來）。
- **值**（`GM_getValue`、`GM_setValue`、`GM_deleteValue`、`GM_listValues`、`GM_getValues`…、`GM.*`）：
  - 存在腳本自己的 `storage.json`（`PluginRegistry.storage(for:)`），值是 JSON 文字；換宿主還是同一份。
  - `GM_getValue` 是同步的：載入頁面時把全部的值寫進注入的腳本（快照）。一個值最多 2 MB，全部最多 8 MB。
  - 改值時同一個腳本的其他頁面收到 `value` 事件（`GM_addValueChangeListener` 的 `remote` 是 `true`），
    所有瀏覽器換掉 user script（`AppModel.refreshBrowsers(running:)`），下次載入讀到新的快照。
- **`GM_xmlhttpRequest`**（`GM.xmlHttpRequest`）：由 app 用 URLSession（ephemeral）送，不是網頁的 `fetch`。
  - 只能連 http(s)：網路權限裡的網站（`@connect`，網域包含子網域），加上目前這一頁的網站（`self`，看發出請求的 frame）。
  - 每次轉址都重新檢查；換網站時拿掉 `Authorization` 和腳本自己寫的 `Cookie`。`redirect` 支援 `follow`、`error`、`manual`。
  - cookie：沒寫 `anonymous` 時帶宿主 `WKWebsiteDataStore` 裡那個網站的 cookie（`cookie` 選項同名的取代），回應的 `Set-Cookie` 寫回去，
    和 Tampermonkey 帶瀏覽器 cookie 一樣。宿主是託管的時候，請求經過宿主的本機代理（`WebProxyService.route`），
    代理補上它收著的 HttpOnly cookie，所以帶得到登入；代理沒在跑時回錯誤，不直連。
    `responseHeaders` 不含 `Set-Cookie`（瀏覽器也不給）：腳本用得到登入，但看不到 cookie 的值。
  - 送得出字串、`URLSearchParams`、`FormData`（含檔案）、`Blob`、`ArrayBuffer`、typed array、`Document`；
    `responseType` 支援 `text`、`json`、`blob`、`arraybuffer`、`document`、`stream`，也支援 `overrideMimeType`、`timeout`、
    `user`/`password`、`nocache`、`revalidate`、`context`、`abort()`。
  - `url` 是 Blob、File 或 `blob:`／`data:` 網址時在網頁裡讀，不經過 app。
  - 有 `onprogress`、`onreadystatechange` 或 `stream` 時，head 和進度邊收邊送（經過 `poll`）。`stream` 的 `response` 是
    `ReadableStream`，`onloadstart` 就拿得到；`onload` 和 promise 拿到同一個（已經收完）。其他情況整個收完才交給腳本，最多 64 MB。
- **`GM_download`**：和「網頁下載」一樣看宿主對網頁下載的設定（關掉 → 錯誤 `not_permitted`；每次問 → 開新增任務的畫面；
  自動 → 直接加入）。帶頁面的 cookie 和 UA，任務來源記腳本的 ID。`onprogress` 跟著任務，下載完才 `onload`，
  失敗或被刪是 `onerror`，`abort()` 取消任務。`saveAs` 或 `conflictAction: "prompt"` 開新增任務的畫面。
  Blob、File、`blob:`／`data:` 網址在網頁裡讀出來，直接存成完成的任務（最多 64 MB）。
- **`GM_openInTab`**：在同一個瀏覽器開新分頁，照宿主的 `web.navigate` 限制。`active` 和 `loadInBackground` 都認；
  回傳的物件有 `close()` 和 `onclose`（分頁被關時觸發）。`insert`（預設接在這個分頁後面）、`setParent` 都認；
  `incognito` 回錯誤（Indium 沒有無痕分頁），不改開成一般分頁。
- **`GM_registerMenuCommand`**：項目放在「腳本」選單，在腳本名稱底下，只列目前這一頁跑著的腳本登記的。每個頁面最多 50 個，換頁就清掉。
- **`GM_notification`**：app 下方的提示（標題和文字）。有 `onclick`、`url`（開新分頁）、`highlight`（切到這個分頁）時可以點；
  點了先 `onclick` 再 `ondone(true)`，時間到或被新的提示蓋掉是 `ondone(false)`。`tag` 取代同一則，`timeout` 是顯示多久（1 到 60 秒，預設 4 秒）。
  沒有系統通知：app 在背景時看不到。
  **`GM_setClipboard`**：寫入系統剪貼簿，文字或 HTML。
- **`GM_getTab`、`GM_saveTab`、`GM_getTabs`**：app 記在記憶體，依「腳本 + 分頁」分開，分頁關了就清掉；`getTabs` 只看得到同一個腳本的。
  一個分頁最多 1 MB，每個腳本最多 200 個分頁。
- **`window.onurlchange`**：網址變了（包括 `pushState`）時，主框架的那份收到 `urlchange` 事件。
  **`window.close`、`window.focus`**：關掉、切到腳本所在的分頁。
- **`GM_cookie`**（`list`、`set`、`delete`；`GM.cookie` 是 promise）：讀寫宿主瀏覽器 WebKit 的 cookie 存放區（`UserscriptCookies`，DMCore）。
  能碰的網站：目前這一頁的 host、它的上層網域和子網域，加上腳本 `@match`／`@include` 涵蓋的。
  不看宿主的 cookie 模式：託管時 HttpOnly 的被代理收走，不在 WebKit 裡，自然讀不到，和網頁自己的 `document.cookie` 一樣。
- **腳本之間傳訊息**（Tampermonkey 5.6：`window.postMessage(資料, 'tampermonkey:*')`，接收端聽 `tampermonkey:message`）：
  只在腳本自己的 world、只在同一個腳本的實例之間，由 app 轉送。`tampermonkey:<id>` 回給 `event.source` 那一份，
  `tampermonkey:self` 留在這一頁。一則最多 1 MB。不用 `@grant`；網頁 world 的腳本沒有。
- **`GM_audio`**（Tampermonkey 標實驗中）：近似。`setMute` 時 app 記下這個分頁靜音，每個有 `GM_audio` 的腳本把自己網頁裡的
  `<video>`、`<audio>` 設成 `muted`（之後加進來的也是），取消時還原；`getState` 的 `isAudible` 看 WKWebView 的播放狀態，
  `muteReason` 是 `"extension"`；`addStateChangeListener` 收到變化。iOS 沒有分頁靜音的 API。
- **`@run-at context-menu`**：勾選以後，「腳本」選單多一段「在這一頁執行」，按了才在這一頁跑。
- 還不支援的：`GM_webRequest`（iOS 沒有 webRequest，官方 iOS 版也沒有）、`@inject-into content` 又要 `unsafeWindow`、
  只給無痕分頁的 `@run-in`。列在 `unsupported`，插件設定頁顯示；腳本用到時會失敗。
- **宿主**：`operation.browser.attach`（`BrowserAttach`）。`ScriptAttachment.available` 列出啟用中的附加腳本裡，宿主開放的那些，
  照名稱排序。已下架的腳本不再自動載入，要手動勾（提案，待使用者確認）。內建「網頁下載」宣告 `"attach": { "manual": "*" }`。
- **使用者的選擇**：存在宿主的偏好 `attach.<腳本 ID>`（`PluginRegistry.preference`）。沒選過時，`auto` 是開、`manual` 是關。
- **注入**（`RichBrowser.addUserScripts`）：每個分頁先放宿主自己的腳本、`host.post`，再放開著的附加腳本。
  每個附加腳本在自己的 world（`indium:<腳本 ID>`），叫不到宿主的 `host.post`；跑在網頁 world 的例外。
  勾選改變、或附加腳本被安裝、刪除、啟用、停用時（`PluginService.onPluginsChanged`），每個分頁換掉 user script，
  下次載入生效；勾選時目前的分頁馬上重新載入。
- **「腳本」選單**（`ScriptsMenu`，瀏覽器下方工具列的 `{}`，宿主有 `attach` 才有）：
  - 列出開放而且符合目前這一頁的腳本，圖示是實心勾（開）或空心圓（關），下面一行是「自動載入」「勾選後載入」或下架原因；
  - 按一下切換；圖示上的數字是這一頁跑著幾個；
  - 不符合這一頁的只算數量。
  - 開著的 `context-menu` 腳本列在「在這一頁執行」，再下面是腳本登記的項目。
  - iOS 26 的選單裡，帶第二行文字的 Toggle 不畫勾，所以用按鈕加圖示。
  - 勾選改變時整個選單重建（`.id(scriptsVersion)`）：切換 `context-menu` 腳本不會重新載入頁面，選單原本會留著舊的圖示。
- **設定頁**：宿主多一段「腳本」（同一組開關，頁尾寫開放的範圍和「勾選的腳本看得到這個瀏覽器裡的網頁，包括登入後的內容」）；
  附加腳本多「適用的網頁」（含排除）、「可以在這些瀏覽器跑」，權限寫成在哪個環境執行。
- **側載（只有完整版）**（`UserscriptSideload`，DMMarket；`UserscriptInstaller`、`UserscriptInstallView`，App；2026-12-21）：
  - 在插件的瀏覽器點到 `.user.js`（主框架的導覽），或在「從資料夾或 .user.js 安裝插件」選一個 `.user.js`，開「安裝腳本」畫面：
    名稱、版本、作者、來源、腳本說明、執行的網站（照腳本寫的）、`@grant`、能連的網站、外部檔案和有沒有固定雜湊、用不到的部分。
    只為了開這個檔案而開的空白分頁會關掉。
  - 安裝時抓一次 `@require`、`@resource`、`@icon`（`UserscriptPacker.fetchFiles`），網址有 SRI 的照它檢查，之後不再抓。
    腳本最多 8 MB。命名空間是 `local`，來源網址存在資料夾的 `indium-origin.json`。
  - 安裝畫面跟著最上層的畫面（主畫面或瀏覽器）出現。暫存資料夾在請求還在等的時候不刪（`UserscriptInstaller.released`）：
    畫面換位置時舊的那個消失，原本會把資料夾刪掉，按安裝就「找不到 manifest.json」（模擬器實測時找到）。
  - 檢查更新（設定頁的「更新」）：照 Tampermonkey 的順序找網址，`@updateURL`（常是 `.meta.js`）→ `@downloadURL` → 來源網址；
    寫 `none` 就不檢查。新版的 `@version` 比較大才下載。權限沒變就直接更新；多要了（新的 `@grant`、執行的網站、`@connect`、
    `@require`，或改到網頁的 world）時，設定頁顯示「看新版 x 要的權限」，使用者看過按「更新」才換。
    名稱或命名空間變了要重新安裝。結果寫在設定頁。
  - Indium SE 沒有側載，只走市場（規則 2.5.2）。
- 實測（2026-12-21，iPhone Air 模擬器，完整版）：CSP 很嚴的測試頁上，網頁 world 的腳本讀得到網頁變數、`GM_addStyle` 有效；
  獨立 world 的腳本讀不到網頁變數；`@exclude` 的頁面不跑也不列在選單；取消勾選、停用插件後不再跑；勾選在重開 app 後還在。
- 實測第二輪（同一天，`GM_*`）：
  - 值存得進去，重開 app 還在；別的分頁改值時，這一頁的 `GM_addValueChangeListener` 收到；新開的分頁讀到新的值。
  - `GM_xmlhttpRequest`：同站請求帶宿主的 cookie（先在瀏覽器設的 session cookie），回應的 `Set-Cookie` 寫回；
    沒寫在 `@connect` 的網站、轉址到沒寫的網站都擋下；`POST` 的 `URLSearchParams` 送對了。
  - 「腳本」選單出現腳本登記的項目，按了會跑；`GM_download` 加入了下載任務；`GM_openInTab` 開了分頁，關掉時 `onclose` 觸發；`GM_notification` 顯示提示。
  - 網頁 world 加通道的腳本：讀得到網頁的變數、網頁看不到任何 `GM_*`、等到 `DOMContentLoaded` 才跑、請求帶 cookie。
  - `GM_setClipboard` 沒在模擬器測：模擬器的剪貼簿和 Mac 同步，會蓋掉使用者的剪貼簿。
- 實測第三輪（同一天，對齊 Tampermonkey；本機測試網站 `127.0.0.1.nip.io`，內建「網頁下載」當時是託管的）：
  - `GM_cookie.list` 只看到 `vis`（看不到 HttpOnly 的 `hid`）；`set` 自己的網站成功，別的網站被拒；
    `GM_xmlhttpRequest` 送出 `vis=1; gmset=7; hid=2`（代理補上 `hid`），回應看不到 `Set-Cookie`。
  - 傳訊息：`tampermonkey:self` 收到；iframe 收到 `tampermonkey:*` 並回給來源。
  - `GM_audio`：`setMute` 後網頁的影片 `muted`，`getState` 回 `muteReason: "extension"`，取消後恢復。
  - `GM_getTab` 這一組、`urlchange`（`pushState`）、`onprogress`、`responseType: "stream"`、`GM_download` 的 `blob:` 網址
    （下載完才 `onload`）、`GM_notification` 的 `onclick` 和 `ondone(true)`、`context-menu` 腳本都正常。
  - 側載：點 `.user.js` 安裝；權限沒變直接更新；多了 `@grant` 和 `@match` 時要看過才更新，比較畫面照腳本寫的列出新的網站；
    點已安裝腳本的新版連結會開「更新腳本」；`@antifeature` 在安裝前顯示。
  - 這一輪找到並修好的：暫存資料夾被刪（上面）；`stream` 的 promise 結果沒有 `response`；`GM_download` 不收 `blob:` 字串網址；
    點提示時先送 `ondone` 再送 `onclick`，網頁收到 `ondone` 就把通知丟了，`onclick` 沒跑；`context-menu` 腳本切換後選單圖示沒更新；
    更新檢查的結果被設定頁蓋住看不到，改寫在設定頁；更新時多要的網站原本顯示轉換後的正規表示式。
  - 沒測：`GM_setClipboard`（同上）、HTTPS 網站的代理 cookie（只測了 http）。
- 實測第四輪（同一天，託管開關和先問再接；本機測試網站，明碼 HTTP，「網頁下載」預設不託管）：
  - 點附件連結彈「新增下載」視窗，列出檔名、大小、類型、能不能續傳；按「下載」加入，伺服器只收到一次請求。
  - 按「取消」：`text/plain` 的附件和不認得的類型（`application/x-indium-odd`）都在網頁裡顯示；視窗開了 80 秒才取消也一樣。
  - 2 MB 的慢檔案：視窗開了 80 秒才按「下載」，接手後檔案完整（2,000,000 bytes），伺服器只送一次。
  - `POST` 表單的下載：引擎選單鎖住；按「下載」接手，伺服器只收到一次 POST。
  - 改選「HTTP（背景下載）」：伺服器收到第二次請求，網頁那個回應丟掉，網頁留在原頁。
  - 兩個 iframe 同時下載：視窗排隊一個一個問；第一個接手，第二個取消後在 iframe 裡顯示。
  - 設定關掉「下載前先打開新增下載視窗」：直接加入，不彈視窗。
  - 託管開關：預設不託管時 `GM_cookie.list` 看得到 `hid(H)`；打開託管後只剩 `vis`、`gmset`，伺服器照樣收到 `hid=2`（代理補上）；
    再關掉，`hid(H)` 回到 WebKit，伺服器也照樣收到。設定頁的權限說明跟著換。
  - 沒測：HTTPS 網站上的先問再接（經 URLSession 的那條路）、視窗開超過 80 秒。

### 插件的 JS API（`indium`，為 Indium 寫的插件）

```js
indium.operation.onRequest(async (req) => ({ status: 200, body: { ok: true } }));   // 頁面的 /api/…
await indium.tasks.create({ files: ['https://example.com/a.zip'] });   // 使用者取消時是 null
indium.engine.onAdd(async (request, options) => ({ name, files: [{ name, path, size, request }] }));   // 還沒有任務：要不要收、有哪些檔案
indium.engine.onStart(async (start) => { await indium.create({ files: [{ name: 'part', request }] }); });   // 子任務
indium.engine.onChild(async (event) => { if (event.type === 'finished') indium.state('completed'); });
indium.engine.onUpdate(...); indium.engine.onStop(...);
indium.engine.onPriority(({ files }) => { ... });   // 使用者在播的檔案和接下來要用到的部分：[{ path, rank, ranges }]，可以不理
```

- 回報：`indium.progress`、`indium.files`（還沒下載完、已經可以讀的部分寫在 `ready`，就能邊下邊播）、`indium.state`、`indium.save`；`indium.setFileName(name)`。
  `start` 帶 `kind`（`file`、`folder`、`unknown`）和 `name`（使用者取的名字，沒有就是 null）。
- `indium.fs` 只能讀寫任務自己的資料夾（守護進程：插件自己的資料夾）：`writeText`、`appendText`、`readText`、
  `writeBase64`、`appendBase64`、`readBase64(path, offset?, length?)`（一段最多 16 MB）、`size`、`exists`、`move`、
  `remove`、`list`。
- `indium.storage`、`indium.settings`、`indium.log`、`MessageError`。
- 設定頁改的值按「儲存」才存（`PluginRegistry.saveSettings`），只通知一次、列出改了哪些：正在跑的 UI 邏輯、引擎（每個任務的 runtime）先拿到新的
  `indium.settings`，有註冊的再收到 `indium.on('settings', ({ settings, changed }) => …)`。沒在跑的不會為此啟動，下次啟動時讀。
  介面是 `context.settings` 和 `engine.settings`；守護進程只收到一次。Gopeed 擴充每次執行都重讀，沒有通知。
- 守護進程另外有 `indium.daemon.onTasks`、`indium.task(id)`（見「守護進程型插件」）。
- 名稱是這份實作的提案（規劃文件第 17 節）。

### 插件的網頁（`runtime.webview`）

- **頁面**：每頁一個 WKWebView（`PluginWebPage`，DMApple；Gopeed 相容層只透過 DMRuntime 的網頁接口用它）。擴充可以 `goto`、`addInitScript`、`execute`、`focus` / `click` / `type`、`waitForSelector` / `waitForFunction`、讀寫 cookie、`on('url-changed' | 'load' | 'load-error' | 'closed')`。
  - `execute` 和 Gopeed 一樣：在頁面裡 `(0, eval)` 這段程式，結果是函式就帶參數呼叫，等 Promise 完成後以 JSON 傳回。
  - 頁面輔助腳本（click、type…）是本專案自己寫的，沒有用 Gopeed 的程式碼。
  - 所有方法都回傳 Promise；Gopeed 的 `open`、`execute` 是同步的，用 `await` 的擴充不受影響。
- **顯示**：`headless: true` 的頁面放在 key window 最底層、不可互動（不在視窗裡的 WebView 會被 WebKit 降速，人機驗證會失敗）；其他頁面以表單畫面跳出，使用者關掉時擴充收到 `closed`（reason `user`）。這部分由 App 的 `WebPagePresenter` 負責。
- **資料**：同一個插件的頁面共用它自己的 `WKWebsiteDataStore`（和插件網頁同一個），刪除插件時先關閉頁面再刪除資料。
  只刪 WebKit 真的有的資料區（`WebDataStores.remove`）：沒開過頁面的插件也有 id，要 WebKit 刪不存在的資料區會讓程式當掉。
- **權限**：主框架只能導覽到插件網路權限允許的 http(s) 網站（另外允許 `about:`、`blob:`、`data:`）；子資源不限制。App 的連結（intent:、itms-apps: 等）一律擋下。
- **壽命**：頁面屬於開啟它的 runtime，runtime 結束時一起關閉。事件用長輪詢送回 JS：擴充呼叫 `on()` 之後，App 才開始保留事件。

### JS 執行環境（`env: "js"`）

- **引擎**：quickjs-ng v0.18.0，只取引擎本體，不含 quickjs-libc。沒有 JIT，也不載入動態函式庫。
- **隔離與資源限制**：
  - 每個 `JSRuntimeHost` 有自己的執行緒和事件迴圈。
  - 有記憶體上限（預設 64 MB）和執行時間上限，超時的話 App 會從 C 端中斷執行。
- **橋接**：JS 和 Swift 之間只有三個原生函式，一個同步、一個非同步，都用 JSON；第三個同步地收 `Uint8Array`、還 `ArrayBuffer`，給加密用。Web API 都是在 JS 前置腳本裡用這些函式實作的：
  - fetch、XHR、URL、TextEncoder、計時器、AbortController、Blob、FormData
  - 安全的 `crypto.getRandomValues`
- **`fetch` 的規則**：
  - 每次轉址都重新檢查 `NetworkPolicy`。
  - 不使用 App 的 cookie；需要 cookie 時由插件自己放在 header 裡。
- **Gopeed 相容層**：每個事件都開一個新的 runtime（有 blob 網址的除外，見下一節）。
- **為 Indium 寫的插件**：操作邏輯一個，引擎每次 `onAdd` 開一個、每個任務一個，守護進程整個插件一個（`PluginScripts`）。
- **加密**（`ProgramCrypto`，每種環境共用）：SHA-1、SHA-256、SHA-384、SHA-512、HMAC、AES-CBC、AES-CTR、AES-GCM。
  CryptoKit 和 CommonCrypto；其他平台 swift-crypto（`Crypto`、`CryptoExtras`）。
  - JS 是 `crypto.subtle`，金鑰的內容留在前置腳本裡。`Fixtures/crypto` 的 272 項和 Node.js 逐行相同。
  - WASM 是介面的 `crypto`，資料直接從程式的記憶體讀，不經過 JSON（`ask_bytes`）。Linux 也能呼叫，但它有 CPU 的指令，不需要。
  - CommonCrypto 的 AES-CTR 只有後 64 個 bit 會進位，所以跨過去時由我們分成兩段。
- **base64**：JS 用 QuickJS 內建的 `toBase64`、`fromBase64`，`fetch`、檔案和 socket 的資料都經過它。
- **串流**：前置腳本有最基本的 `ReadableStream`（預設 reader、pull、cancel、async 迭代、`Blob.stream()`）。`fetch` 的 `response.body` 是 `ReadableStream`，但 fetch 會先把整個回應下載完，再一次交出。

### WASM 環境（`env: "wasm"`，`WasmProgram`，DMWasm；`Wasm/host`，Rust）

使用者 2026-12-25 定：WASM 用 WASI 0.3（wasip3）的 component，每個平台同一種檔案；底下的 WASI 0.2 也收。執行的是 Wasmtime 52，包在一個 C 介面後面（`Wasm/include/indium_wasm.h`）。

- **iPhone、iPad 和 Mac 的 Indium SE 用 Pulley 直譯**（iOS 不讓 app 產生程式碼）。**Mac 完整版用 Cranelift 編成機器碼**（使用者 2026-12-26 定）：
  App 啟動時呼叫 `WasmEngine.translate()`，要在第一個程式之前。同一份函式庫兩種都有，編好的結果分開存。
  DMKit 的測試預設用 Pulley，和 iOS 一樣；`INDIUM_TRANSLATE=1` 用機器碼再跑一次，答案要相同。
  不預留位址空間、不靠訊號攔越界（`memory_reservation(0)`、`signals_based_traps(false)`）。
- **每個實例一條執行緒**，自己的 tokio。`engine.start` 可以一直不回來，其他函式同時叫得動。時鐘每 20 毫秒動一次（epoch），所以無窮迴圈的程式也停得下來。
- 編譯結果存在 `Caches/IndiumWasm/<插件>/`，檔案沒變就直接讀；Wasmtime 換版本會自己重編。
- **檔案**：任務是 `/task`；守護進程是 `/data` 和 `/tasks/<任務 id>`；掛載的 handle 是 `/mnt/<id>`。WASI 只認得一開始就有的資料夾，所以 `/tasks`、`/mnt` 底下的由 `folders.rs` 轉過去，用到了才有。
  不能建符號連結：程式自己走不出去，但替它搬檔案的 app 會。
- **網路**：`wasi:sockets` 每次綁定、聽、連、收、送都先問 app（`socket.allow`），查網域也由 app 查（`socket.resolve`）；`wasi:http` 變成 app 的 `http.fetch`；
  `wasi:tls`（草案）用 rustls，憑證由系統判斷（`rustls-platform-verifier`）。守護進程的 `wasi:sockets` 只看插件的規則，WASI 沒有地方標是哪個任務。
- **記憶體**：上限 1 GB。位元組多的函式（`file.read`、`folder.read`、`folder.write`、`http.fetch`、`daemon.request`）用固定的型別，不走一般的轉換：那樣一個位元組要 40 個位元組。
- **WASI 0.2**：格式一樣，只是函式另有一套，所以兩套都接（`system.rs` 的 `add_to_linker`）。HTTP 和 socket 的檢查兩套共用；查網域（`names.rs`）和 `/tasks`（`folders.rs`）各接一次。
  需要它的例子是 Go：`componentize-go` 編出來的，檔案和時鐘走 0.2，連線和我們的介面走 0.3。
- **檔案的讀寫當場做完**（`folders.rs` 的 `AtOnce`，加上 `allow_blocking_current_thread`）：Wasmtime 的 0.2 檔案串流第一次讀一定說「還沒準備好」。
  Go 這時會讓 goroutine 等，`componentize-go` 看到全部的 goroutine 都在等，就當作函式做完了，程式當掉（2026-12-26 查到；電腦忙的時候三成，改了以後 60 次都沒有）。
- **不支援 preview 1**：核心模組會說要用 `wasm32-wasip3` 編。以前的 WasmKit 沒有 `poll_oneoff`，Go 的模組一做垃圾回收就當掉。
- 速度（iPhone 16 Pro，2026-12-25）：解壓 deflate 2.2 MB/s、sha256 9.1 MB/s；3.4 MB 的模組編譯 1.7 秒。Mac 上直譯 2.3、12.3 MB/s，機器碼 65、343 MB/s。函式庫每個平台約 24 MB，連進 app 只留用得到的。
- **建置**：`Wasm/build.sh` 編 macOS、模擬器、iOS 三份，只露出自己的函式；`Wasm/licenses.py` 產生 `App/Licenses/wasmtime.txt`。
- **範例**：`Samples/indium-plugin-unpack`（下載後解壓縮，Rust）。下載 zip、tar、tar.gz、gz，解開後照壓縮檔的資料夾放好；
  擋掉 `..`，解開超過 8 GB 或 10 萬個檔案就停。程式隨時可能被結束，所以從哪一步重來都要接得上：壓縮檔已經不在了，就回報資料夾裡解好的檔案。

### 腳本的底層連線（`indium.net`，`ScriptSockets`；`HostSockets`，DMWasm；`Wasm/host/src/net.rs`）

- `connect` 照 WinterTC 的 Sockets API；另外有 `listen`、`bind`（UDP），和直接在 socket 與檔案之間搬的 `save`、`sendFile`。
- 查網域和防火牆在 Swift 問（`ProgramSockets`），通過了才交給 Rust 連；連進來的、收到的封包也先問再給程式。TLS 和 WASM 的是同一份。
- 等它的時間不算程式的時間（`registerWaitingOp`）。

### 守護進程型插件（`type: "daemon"`，`PluginDaemonEngine`，DMRuntime）

整個插件一支程式（`runtime.env`：`js`、`wasm` 或 `linux`）：吃新建任務視窗的輸入、跑這個插件所有的任務、回答自己頁面的 `/api/…`、聽自己瀏覽器的事件。

```js
indium.daemon.onTasks((tasks) => { /* 啟動後第一件事：[{ task, title, state, descriptor, saved }] */ });
indium.engine.onAdd(async (request, options) => ({ name, files: [{ name, path, size, request }] }));
indium.engine.onStart((start) => { const t = indium.task(start.task); /* t.progress / files / state / save / create / fetch / fs */ });
indium.operation.onRequest(async (req) => ({ … }));   // 頁面（runtime.pages）的 /api/…
```

- **新增**：和引擎區一樣是 `onAdd`，檔案沒寫 `request` 就用傳進來的。`accepts.schemes` 宣告的
  協定（例如 `ipfs:`）新建任務視窗和 `indium://add` 都收。
- **任務**：`start`、`update`、`stop`、`child` 和引擎區一樣，只是每則都帶 `task`。回報用 `indium.task(id)`。
  事件處理要很快回來，工作在 runtime 裡繼續跑。處理失敗的任務標成失敗。
- **資料夾**：`indium.fs` 是插件自己的資料夾（`PluginState/<id>/data`），所有任務共用；`indium.task(id).fs` 是那個任務的資料夾。
- **何時在跑**：有任務在跑（包括在前景等子任務）、頁面或分頁開著、頁面或新建任務視窗在問它。都沒有 30 秒就結束，
  下次有事再啟動，先收到 `tasks`，再收到要接著做的任務的 `start`。
- **每個任務的防火牆**：`runtime.parameters` 沒列 `firewall` 就不載入。`indium.task(id).fetch` 由 app 套那個任務的規則；直接用 `fetch` 的只有插件的規則。
- **背景**：只在等子任務的任務讓子任務繼續、runtime 結束；子任務完成時用新的 `start`（帶 `children`）接著做。
  其他還在跑的任務標成「需要前景」。
- **瀏覽器**：`runtime` 也可以宣告 `browser`、`scripts`；函式是介面的 `browser.*`，事件是 `daemon.browser`（JS 照樣是 `indium.browser`、`indium.on`）。
  哪一區在畫面後面由 `PluginManifest.screen` 決定。
- **提出任務**：宣告 `permissions.tasks` 的守護進程也有 `indium.tasks.create`、`mine`（`OperationLogicHost.tasks(for:)`）；
  `engine: "self"` 是自己。
- **任務 handle**（2026-12-22）：`indium.tasks.create` 建立、使用者同意的資料夾任務歸這個守護進程管，可以 `add`、`info`、`pause`、
  `resume`（見「提出任務」）。描述檔換過時 `update` 也帶 `files`，守護進程照新的檔案清單繼續。等使用者回答時 runtime 不會因為閒置結束；
  視窗開著時 runtime 被結束的，答案在下次啟動時用 `answer` 事件交回（`tasks.onAnswer`）。
- **範例**：`Samples/indium-plugin-ipfs`（IPFS 示範）：用子任務從 trustless gateway 下載 CAR，用 CID 驗證每個區塊的
  sha2-256，存進共用的區塊庫，再照 UnixFS（dag-pb、raw）組回檔案和資料夾；區塊都在就不再連網。
  有自己的介面（區塊庫狀態、任務、貼連結新增）。
  2026-12-22 起一個任務可以有很多檔案（一個 CID 一個，CAR 暫存成 `ipfs-<CID>.car`，做完的記在 `save`）。頁面多了「加到收藏」：
  第一次用 `tasks.create` 建「IPFS 收藏」資料夾任務，handle 的 id 存在 `indium.storage`（所以多宣告了 `permissions.storage`），
  之後的連結用 `handle.add` 加進去，不再問；handle 失效（收回、刪掉、停用）時再問一次。

### iOS 上的 libcurl（`CurlTransport`，DMCurl；`SystemProxy`，DMApple）

使用者 2026-12-23 定：iOS 加入 libcurl，wxmp 擴充用它。設計見 architecture-next.md 第 16 節「iOS 上的 libcurl」。

- 用在兩個地方：
  - **插件的 `fetch`**：Gopeed 擴充呼叫 `__gopeed_setFingerprint(…)` 之後，那個執行環境的請求都帶指紋，由 `ConnectionTransport` 交給 `CurlTransport`。wxmp 解析文章網頁走這條；解析出來的影片照常由 `builtin/http` 下載。
  - **`builtin/libcurl` 引擎**：帶代理、指紋或略過憑證檢查的請求。
- 底下是 curl-impersonate（libcurl 接改過的 BoringSSL），`scripts/build-curl.sh` 編成動態 framework（約 2.9 MB），只有 http 和 https，沒有 HTTP/3；
  符號只露出 `curl_*`，所以和 libtorrent 的 OpenSSL 不衝突。握手內容和官方編好的比對過，除了每次都不同的亂數以外一樣。
- **防火牆**（`CurlTransport.guarded`）：連線之前用 `CURLOPT_OPENSOCKETFUNCTION` 拿實際的位址去問，擋下就不開 socket。
  規則要看位址時不重複用連線，也不走系統的代理，每個請求都重新問一次。
- **代理**：代理本身和一般的連線一樣要過防火牆；目標的位址只有代理知道，所以看位址的規則對目標沒有意見，由網域的規則決定（`screen(…, proxied:)`）。
  SOCKS 一律由代理查網域（`socks5` 當成 `socks5h`）。沒寫代理時照系統的設定（`SystemProxy`，不支援 PAC），`none` 是不用。
- **憑證**：由系統判斷（curl 的 Apple SecTrust），使用者自己裝的根憑證也算。
- 不同指紋的連線不共用；`chrome`、`safari`、`firefox`、`edge` 是 libcurl 認得的最新版本，也可以寫版本（`chrome136`）。
- App 被暫停過之後（`CurlTransport.forgetConnections`）：每個 transport 下一次送出時換一組新的 loop，用新的連線；
  舊的 loop 等手上的傳輸做完才結束，結束時關掉留著的連線，所以正在下載的不會被切斷。

### 媒體核心（`MediaCore`，DMCore；`Packages/DMMedia`；`scripts/build-ffmpeg.sh`）

使用者 2026-12-23 定：FFmpeg 加 VideoToolbox 做成一個媒體核心，JS 和 wasm 共用。設計見 architecture-next.md 第 13 節「媒體核心」。

- **就是 FFmpeg 9.1 的 `ffmpeg` 和 `ffprobe`**，參數和命令列一樣，在 app 的行程裡跑（`IndiumMedia.xcframework`，約 10 MB）。用 LGPL 的組合，沒有 x264；
  H.264、HEVC、ProRes 由 VideoToolbox 編碼，VP8、VP9、Opus、MP3 由 libvpx、libopus、LAME 編碼。只編進用得到的格式（清單在建置腳本裡）。
- **命令列工具原本是跑一次就結束的**，所以：
  - `ffmpeg` 在函式庫裡有兩份、`ffprobe` 一份，各自的變數放在自己的記憶體區段，每次跑之前還原成剛載入的樣子（`runs.cpp`）。所以同時最多兩個 `ffmpeg`，其他的排隊。
  - `exit()` 換成結束那條執行緒；訊號、終端機、會影響整個函式庫的設定都拿掉（`change.py`，位置對不上就停）。紀錄的詳細程度每次各自算。
- **檔案**：每次只看得到一個資料夾，相對路徑從那裡開始，其他一律拒絕（開檔關卡）。跑到一半資料夾被搬走也沒關係。
- **網址**：`http`、`https` 換成由 app 開（`http.c` → `WebRequest`），用同一套網路層：防火牆、轉址檢查、登入、代理、系統的憑證。讀得慢時先放掉連線，之後用 `Range` 接著要。
  其他協定（TCP、UDP、RTP、RTMP）是 FFmpeg 自己的連線，經過關卡問防火牆。
- **誰在用**：
  - 引擎區和守護進程的 `indium.ffmpeg`、`indium.ffprobe`，就是介面的 `media.*`（`MediaRuns`），三種環境都有。守護進程的另外套那個任務的規則。
  - Gopeed 的 `runtime.ffmpeg.merge`、`convert`（`MediaWorkspace`）。
  - HLS、DASH 的 TS 轉 fMP4（`AppleStreamTools`、`MediaCore.fragment`）。原本自己寫的 TS 解析和 AVFoundation 合併拿掉了。
- **背景**：只在前景跑。JS 的執行環境結束時一起停。
- 還沒做：WebCodecs（等有插件要用）、Linux 的 virtio-media、軟體解碼 AV1（要另外放 dav1d）。

### Blob 網址與影音合併（`gopeed.runtime.blob` / `ffmpeg`）

- `blob.createObjectURL(opener, { contentType })` 回傳 `blob:gopeed/<id>`。opener 是插件的函式，每次下載時才呼叫，回傳 `ReadableStream`、`Blob`、bytes 或 `ffmpeg.merge()` 的結果。
- **runtime 的壽命**：opener 活在建立它的 JS runtime 裡，所以：
  - 有 blob 網址的 runtime 不會在事件結束時關掉，由 `GopeedBlobRegistry` 保留到網址被 revoke。
  - App 重開後這些網址全部失效。像 Bilibili、YouTube 擴充那樣在 `onStart` 重新建立網址的插件可以接著下載；沒有這樣做的，會顯示「插件產生的串流已失效」。
  - 刪除插件時，它的 blob 網址和 runtime 一起釋放。
- **下載**：由 `builtin/webobj` 的子任務打開（`ContentHandle`、`ContentDownloads`），在前景執行。`onResolve` 產生的在彈窗裡是 handle，`onStart` 產生的不經過彈窗。
- **`ffmpeg.merge({ video, audio, subtitle })`**：不重新編碼，輸出 mp4、mkv、webm、mpegts；`args` 原樣交給 FFmpeg。**`ffmpeg.convert({ input, output })`**：輸出 mp3、m4a、mp4、webm、mkv，
  編碼 h264、hevc、vp8、vp9、aac、mp3、opus、alac、flac 或直接複製（`MediaCore.convert`：編碼已經對的就不重編，沒寫位元率就照原檔的估）。
  - 輸入可以是 `{ url, headers }`（App 經過 HTTP 用戶端接口下載；同樣受網路權限限制，不帶 cookie），或 `ReadableStream`；`merge` 也可以給 `inputs({ signal })`。
  - 輸入先完整存到暫存檔。進度顯示的是輸入下載了多少。
  - MP4 裡的 HEVC 標成 `hvc1`，不然 Apple 的播放器不認。
  - 合併輸出只在被讀取時才開始，和 Gopeed 一樣。

### 插件的瀏覽器（`RichBrowser`、`RichBrowserView`、`BrowserScripts`，App）

插件在操作區宣告 `browser`，App 就給它一個瀏覽器（architecture-next.md 第 10 節第 8 點的 RichWebview）。
預裝的「網頁下載」（`App/PreinstalledPlugins/webdownload`）是這份宣告，加上判斷什麼是下載的 `operation.js` 和它的設定。

```json
"operation": { "env": "js", "entry": "operation.js",
  "browser": { "title": "瀏覽器", "home": "https://www.google.com",
               "toolbar": [ { "id": "info", "icon": "info.circle", "title": "說明", "panel": "panel.html" } ] },
  "scripts": [ { "matches": ["https://*.example.com/*"], "file": "inject.js", "runAt": "end" } ],
  "permissions": { "cookies": "read", "cookiesAdjustable": true,
                   "web": { "navigate": ["*"], "downloads": { "page": "event", "user": "event" },
                            "linkMenu": ["download"] }, "tasks": true } }
```

- **單一網站**（外網 WebView，2026-12-22）：主畫面的 `pages` 寫 `url` 時，用同一個 `RichBrowser`，只是 `isSingle`：
  - 網址列不能輸入（只顯示網域和鎖頭）、沒有分頁、不開放附加腳本、不存分頁；每次從 `url` 開始。
  - 網站開的彈窗是第二個 WebView，蓋住原頁，按左邊的 ✕ 或網頁自己關掉就回原頁。插件照樣收到 `tabCreated`、`tabClosed`。
  - 插件呼叫 `browser.open()`、關掉網站本身會得到錯誤。其他（`scripts`、下載、嗅探、代理、cookie、事件）和 RichWebview 一樣。
  - 連到 `navigate` 以外的網站時，問使用者要不要用系統的瀏覽器打開。
- 開法：
  - 插件沒有主頁面：插件清單的「執行」直接打開瀏覽器。
  - 插件有主頁面也有瀏覽器：主頁面右上角多一個 Safari 按鈕，瀏覽器從下面蓋上來。
  - `indium://browse?url=` 在「網頁下載」開一個新分頁；它被移除或停用時，用第一個有瀏覽器的插件。
- 每個插件一個瀏覽器（`AppModel.browser(for:)`），app 開著時一直留著，關掉插件畫面不會關分頁。
  - 分頁存在 `PluginState/<插件>/browser.json`，重開 app 時還原。還原的分頁要切過去才載入。
  - 網站資料用插件自己的 `WKWebsiteDataStore`（`webDataStoreID`），和其他插件、Safari 分開。
  - 刪除插件時先關掉它的瀏覽器、刪掉 `browser.json`，再刪網站資料。
- 畫面：
  - 2026-12-23 起網頁佔滿畫面，控制項浮在下方，照 Safari 的順序排（`BrowserBar`，使用者定的）：`<` `>`｜選單、網址、重新載入｜分頁。沒有上一頁時 `<` 的位置是關閉瀏覽器的 ✕（分頁留著）；點網址會全選（使用者定的）。
  - 網址列顯示網站名稱和鎖頭（http 顯示警告；允許過的憑證在網域下面用紅字寫「不安全」），點一下可以輸入網址或搜尋（Google）。
  - 網址左邊的選單：不再允許這張憑證、新分頁、下載列表（結束插件並看下載）、使用者腳本、關閉。有腳本在這一頁執行時，上面有數字。
  - 插件宣告的按鈕在網址列上方另成一塊；只有一顆時連名稱一起顯示。
  - 往下捲縮成只剩網域，往上捲、回到頂端或點一下就恢復；開著旁白時不縮。打不開的提示在控制項上方。
  - 網頁知道哪裡被擋住：安全區域加上控制項的高度，iOS 26 起再加 `obscuredContentInsets`。所以頁尾捲得出來，網頁自己固定在底部的東西會在控制項上面。
    iOS 17 到 25 只有安全區域，重新載入後可能要捲一下才對（沒有這些版本的模擬器，還沒測）。
  - 分頁總覽是縮圖格子。換分頁前先拍目前分頁的縮圖。
  - 插件的工具列按鈕打開 `panel`：插件自己的頁面，用插件網頁的同一套（`PluginWebView`，`ext://`）。
    沒有 `panel` 的按鈕送 `toolbar` 事件給操作邏輯。按鈕上可以有操作邏輯設的數字（`setBadge`，最多 4 個字）。
  - 新建任務視窗和底部的提示在插件畫面上也看得到（`newTaskSheet`、`banner`）。
- 網頁的行為：
  - 影片：網頁寫了 `playsinline` 就留在網頁裡播，沒寫才全螢幕，和 Safari 一樣（`allowsInlineMediaPlayback`；插件的介面頁也是）。
  - `target=_blank` 和 `window.open` 開新分頁，用 WebKit 給的設定，所以新頁面有 `window.opener`（登入、付款的彈出視窗要用）。
    `window.close()` 關掉分頁，回到開它的那一頁。
  - 主框架只能開 `web.navigate` 列的網站，其他的不開並顯示提示。`about:`、`blob:`、`data:`、`javascript:` 以外的 scheme 都不在網頁裡開。
  - 其他 App（使用者 2026-12-25 定：由插件決定）：`web.openApps` 是 `off`（預設）、`on`、`event`（送 `openApp`，回傳 `true` 才跳）。
    不跳的時候，通用連結留在網頁裡（`WKNavigationActionPolicy.allowHere`，WebKit 沒有公開名稱的值，Firefox 也這樣寫），App 自己的 scheme 沒有作用；
    跳的時候，通用連結由 WebKit 開，scheme 由 app 開。登入視窗、隱藏的網頁、交給任務的分頁一律不跳。
    「網頁下載」「網頁媒體」有設定「允許網頁打開其他 App」，預設關。
  - `magnet:` 連結當成下載。
  - JS 的 `alert` / `confirm` 用網站名稱當標題。
  - 長按連結：在新分頁開啟、下載連結（插件在 `linkMenu` 宣告 `download` 才有）、插件自訂的項目（送 `menu` 事件）、拷貝連結。
  - User-Agent 加上 Safari 的 `Version/… Mobile/… Safari/…`，網站（尤其 Google 登入）才不會擋內嵌的瀏覽器。
- 注入的腳本（`scripts`）：
  - 只讀插件資料夾裡的檔案。
  - WebKit 會把 user script 放進每一頁，所以每支腳本外面包一層比對規則的 JS（和 `PluginPageScript.applies` 一樣：
    match pattern 比 scheme、host、path，連接埠不管；pattern 的 path 裡有 `?` 時連查詢字串一起比，和 Chrome 一樣；
    `includes`／`excludes` 是對整個網址的萬用字元或正規表示式）。`requires` 的檔案在同一個範圍先跑。
  - 預設跑在插件自己的 content world（`indium:<插件>`）；`web.script: "page"` 才跑在網頁的 world。
  - 宿主開放的附加腳本也放進來，見上面「使用者腳本和附加腳本」。
- 下載：
  - 兩種來源：
    - `page`：網頁自己觸發的下載（點連結回應是附件、`download` 屬性、blob）。
    - `user`：使用者長按選的「下載連結」。
  - 每種來源的處理方式由 `web.downloads` 宣告（`WebPermissions.handling`，DMCore）：
    - `off`：不下載，顯示提示。
    - `on`：標成附件的、瀏覽器顯示不了的（`PageResponse.isFile`，DMCore）打開新建任務視窗，連結和大小已填好；沒宣告時就是這個。
    - `event`：操作邏輯判斷是不是下載，是的話由它建立任務（`download` 事件，見下面「操作邏輯和瀏覽器」）；插件沒有操作邏輯時當 `on`。
      預裝的「網頁下載」和「網頁媒體」是這種，規則在它們自己的設定裡。
  - 新增下載視窗開著時又有一筆要問的，排在後面，這個關掉後再開（`AppModel.presentNewTask`），不會蓋掉使用者正在填的。
  - 能在瀏覽器外重做的請求（GET、磁力連結）交給內建引擎（`planBuiltin`），不會轉給其他插件。
    請求帶上這個插件網站資料裡的 cookie、網頁的 User-Agent 和 Referer。
    Referer 是畫面上那一頁（`pageURL`，不是正要前往的網址），去掉 `#…` 和帳號密碼（`BrowserRequest.refererValue`）。
    任務的來源記成這個插件和那一頁。
  - 走本機代理的插件（下面），導覽觸發的下載（包括 POST 表單）由代理接手，不經過這裡。
  - 長按「下載連結」和 `<a download>`（http、https）2026-12-22 起走背景路線（下面「本機代理」的「背景路線」）：App 自己用背景
    session 發，回應標頭到了才開視窗。磁力連結照舊。
  - 只有網頁做得出來的下載（blob:、data:、沒走代理時的 POST 表單）交給 WebKit 引擎（前景）。視窗裡不能換引擎。
  - 已經在清單裡的種子不會再加一次，提示會說它已經在下載列表。
- WebKit 會等導覽決策（`decidePolicyFor`）回覆才繼續，所以決策函式裡不能等 WebView 做事，例如等 JS 執行結果或讀 cookie，否則會卡住。
  做法是先回覆 `.cancel`，之後再讀 cookie 和 UA、建立任務。
- 插件設定頁的「清除網站資料與登入」清掉這個瀏覽器的 cookie、儲存空間和快取，開著的分頁重新載入。

### 操作邏輯和瀏覽器（`RichBrowser+Operation.swift`，App；`OperationLogicHost.post`，DMRuntime）

插件同時有操作邏輯（`env: "js"`、`entry`；守護進程就是它自己）和 `browser` 時，瀏覽器把發生的事送給它，它也能操作瀏覽器
（architecture-next.md 第 10 節第 3、4、8 點）。沒有操作邏輯的插件照宣告運作，不收事件。

```js
indium.on('tabCreated', async (e) => { if (e.reason === 'window' && !e.url.startsWith('https://ok.example/')) await e.tab.close(); });
indium.on('toolbar', async (e) => indium.browser.setBadge(e.button, String(await e.tab.evaluate(() => document.images.length))));
indium.on('download', async (e) => { await indium.tasks.create({ files: [{ ref: e.ref, name: 'x.zip' }] }); });
```

| 事件 | 什麼時候 | 帶什麼 |
|---|---|---|
| `tabCreated` | 使用者按「＋」或從 `indium://browse` 開（`user`）、網頁開新視窗（`window`）、長按「在新分頁開啟」（`link`）、插件開的（`plugin`） | `tab`、`reason`、`url`、`opener` |
| `tabClosed` | 使用者關（`user`）、`window.close()`（`page`）、插件關（`plugin`）、擁有它的任務結束（`task`）。插件更新時整個瀏覽器關掉，不送 | `tab`、`by` |
| `tabActivated` | 切到這個分頁，包括關掉分頁後換到的那一頁 | `tab` |
| `navigation` | 頁面載入完成（`finished`）或失敗（`failed`，被取消的不算） | `tab`、`state`、`error` |
| `toolbar` | 按了沒有面板的工具列按鈕 | `button`、`tab`（目前的分頁） |
| `menu` | 長按選單裡插件自訂的項目（`linkMenu` 的 `{ id, title, contexts }`，目前只有連結） | `item`、`url`、`tab` |
| `message` | 注入的腳本呼叫 `host.post(資料)`（1 MB 以內的 JSON） | `data`、`url`、`mainFrame`、`tab` |
| `download` | 攔到下載，宣告的是 `event` | 請求代號 `ref`、`by`、`content`、`url`、`method`、`headers`（只有 Referer）、`response`（名稱、大小；代理接手的還有 `status`、`type`）、`can`、`tab` |
| `sniff` | 本機代理看到插件在 `web.sniff` 宣告的媒體（見下面「本機代理」） | `ref`、`kind: "sniffed"`、`media`（`hls`、`dash`、`video`、`audio`）、`url`、`response`（`status`、`type`、`size`）、`can`、`tab`、`from` |

- 事件會啟動沒在跑的操作邏輯。同一個瀏覽器的事件照發生的順序送到（`send` 一個接一個 `post`，`post` 在 MainActor 上直接把
  腳本排進 JS 執行緒，`JSRuntimeHost.submit`）。
- 事件裡的 `tab`（還有 `opener`）是分頁物件：`id`、`url`、`title`、`loading`、`active`、`progress`、`discarded`，加上
  `navigate(url)`、`reload()`、`back()`、`forward()`、`stop()`、`activate()`、`close()`、`state()`、`evaluate(函式或函式內容, arg)`。
  `evaluate` 跑在插件腳本的 world（`web.script` 決定），結果要能轉成 JSON；分頁內容還沒載入時回錯誤。
- `indium.browser`（宣告了 `browser` 才有，否則 TypeError）：`tabs()`、`open({ url, active })`、`present()`（插件畫面開著時才行：
  關掉面板，有主頁面的插件把瀏覽器蓋上來）、`setBadge(按鈕, 文字)`、`openPanel(按鈕)`（瀏覽器在畫面上時才行）、`closePanel()`、
  `backgroundRoute({ timeout })`（2026-12-22，下一個導覽走背景路線，見「本機代理」）。
- `host.post` 只在有操作邏輯的插件的頁面裡有，定義在注入腳本的 world；網頁自己已經有 `host` 時不蓋掉。
- `download` 事件：
  - 能重新發出的請求（GET、磁力）給一個代號 `ref`，`can.reissue` 是 true。操作邏輯可以把 `{ ref }` 放進 `tasks.create`，
    app 換成自己留著的請求（cookie、User-Agent、Referer 都在 app 這邊，插件看不到）。代號用一次，事件回答完就失效。
  - 只有網頁做得出來的（blob、data、POST）`can.reissue` 是 false；2026-12-23 起也有代號，用它建立的任務只能是一個檔案，交給 `builtin/webobj`。
  - 網頁和 iframe 要打開的每個回應都送（2026-12-24 起），`asked` 是 false，由插件判斷；使用者或網頁明說要下載的（「下載連結」、`<a download>`、
    `blob:`、`magnet:`）`asked` 是 true。`response` 有 `status`、`name`、`type`、`size`、`attachment`、`canShow`。
  - 插件用 `ref` 建立任務就是下載，打開新建任務視窗；處理函式結束時沒有建立，就是網頁的。沒有處理函式、出錯或 5 秒內沒回答，
    app 用 `PageResponse.isFile`（標成附件、瀏覽器顯示不了）。
  - 本機代理攔到的：代理停住回應等插件判斷，`can.resume` 說能不能續傳。用 `ref` 建立任務時直接接手這個回應，不再請求一次
    （資料夾任務或指定別的引擎時才重新請求）；使用者取消就交回網頁。
- 分頁物件還有 `requests()`：分頁**目前這一頁**嗅探到的媒體（和 `sniff` 事件同樣的物件；2026-12-23 起換頁後只算新的那一頁），
  代號到分頁關掉前都能用。換頁時送 `navigation`，`state` 是 `committed`。
- `indium.browser.record("mse", 開關)`、`indium.browser.detect("fullscreen", 開關)`（`web.sniff` 要有 `mse`、`fullscreen`；不給開關只問現在是不是開著，沒設定過是 `null`；瀏覽器記在 `browser.json`）：見「MSE 錄製」。

### 本機代理：接手下載和嗅探（`DMSniff`，DMKit；`DMProxy`，DMApple；`WebProxyService`、`RichBrowser+Proxy.swift`，App）

2026-12-20 起（第 17 節階段 6，第 10 節「代理接手」、「嗅探」）。

- **連線被系統收走**：App 暫停或手機鎖定時，iOS 可能收走監聽的 socket，而且不一定通知監聽器。所以每次回到前景、還有走代理的網頁打不開時，
  `WebProxyService.restartIfDead` 會自己連一次看還有沒有人聽；沒有就重新啟動，再載入那一頁一次。`WebProxyTunnel` 每次使用前也先看。
- 程式來自 iDroid 的 WebProxyServer（GPL-2.0-or-later，Indium 用 GPLv3），改了什麼寫在
  `Packages/DMApple/Sources/DMProxy/README.md`。
- 哪些插件走代理：`web.downloads` 不是全部 `off`、`web.sniff` 不是空的（`WebPermissions.usesProxy`），
  或 cookie 是託管的（`cookies` 是 `none` 或 `managed`，`WebProxyService.keepsCookies`，2026-12-21 起）。
  - 這些插件的 `WKWebsiteDataStore.proxyConfigurations` 指到 127.0.0.1 上的 HTTP CONNECT 代理，每個插件一組帳號
    （`uid`，從 10000 起），代理靠它知道請求是哪個插件的。其他插件直接連線。
  - 代理用自己的金鑰簽每個網站的憑證來看 HTTPS 的內容。WebKit 問憑證時（`webView(_:respondTo:)`，瀏覽器、插件網頁、
    登入視窗都有）只接受這把金鑰簽的（`WebProxyService.credential`）。
  - WebKit 不把 127.0.0.1 和 localhost 送進代理，所以本機測試網站要用會解析到 127.0.0.1 的名稱（例如 `127.0.0.1.nip.io`）。
  - App 回到前景時重開代理。代理停掉時，不託管的插件先清掉 `proxyConfigurations`（網頁改成直接連），再重開；
    託管的插件不改直連（會少了登入），代理重開前連不上（`127.0.0.1:9`、`allowFailover = false`）。
- 每個回應的 head 到的時候，代理問 app（`WebProxyHandler.responded`），app 在 MainActor 交給那個插件的瀏覽器
  （`RichBrowser.proxied`）。插件沒有開著的瀏覽器時（例如只有登入視窗）直接放行。
  - 嗅探：插件在 `web.sniff` 宣告的媒體（`hls`、`dash`、`video`、`audio`、`all`），看回應的類型和網址判斷；HLS／DASH 的分段不算。
    每個分頁同一個網址記一次，最多 100 個，送 `sniff` 事件。分頁從請求的網址、Referer、來源網站猜，猜不到就算目前的分頁。
  - 接手：2xx（204、206 除外），是導覽或使用者長按下載的，而且是下載（`Content-Disposition: attachment`，或瀏覽器不會顯示的類型）。
    導覽看 `Sec-Fetch-Dest`（document、iframe）；http 網站 WebKit 不送這個 header，改看 `Accept` 是不是先要 HTML
    （`WebProxyRequest.navigation`）。網頁自己用 fetch 拿的檔案（例如 PDF 檢視器）不接手。
- 要問使用者的（2026-12-21 起 `ask`，2026-12-22 起每一筆都是「先問再接」）：
  - `RichBrowser.proxied` 是 async：代理等它回答才決定，這段時間回應停在代理裡，內容一個位元組都還沒動（代理還沒往下讀）。
  - App 打開新增下載視窗（`NewTaskRequest.held`，`HeldResponse`）：上面是「網頁要下載的檔案」（檔名、大小、類型、能不能續傳、網址），
    下面是引擎。
    - 「下載」、引擎是「自動」：接手這個回應（下面的流程），不再請求一次，顯示「已加入下載」。
    - 「下載」、選了別的引擎：那個引擎重新請求一次；代理收到 `DroppedResponse`，馬上停掉這個回應，網頁照樣收到 `X-Indium-Taken`、留在原頁。
      表單送出的（不是 GET）不能重新請求，引擎選單鎖在「自動」。
    - 「取消」或往下滑關掉：交回網頁（`.pass`），代理把回應照常轉給網頁。分頁記下這個網址（`returnedToPage`），
      伺服器回錯誤（狀態 400 以上）的一律讓網頁顯示，不當成下載（WebKit 會把 `.bin` 的 404 頁猜成不能顯示）。
      `decidePolicyFor response` 看到就看 `canShowMIMEType`：WebKit 顯示得了的直接顯示，就算標成附件；顯示不了的（例如
      `application/octet-stream`）取消，網頁留在原頁（2026-12-22 模擬器實測發現：一律 `.allow` 時 WebKit 會把二進位檔當文字顯示）。
  - 限制：視窗開著時網頁的請求一直在等（實測開 80 秒沒問題，見上面「實測第四輪」）。
- 接手的流程（使用者在視窗按了「下載」之後）：
  1. App 建一個 `builtin/http` 任務，項目直接是下載中。檔名從 `Content-Disposition`（包括 `filename*`，和其實是 UTF-8 的
     Latin-1 檔名），大小只在內容沒壓縮時有。`URLSessionEngine.adopt` 把內容寫進 `Staging/<項目>.partial`。
  2. 網頁收到原本的狀態碼和 header，加上 `X-Indium-Taken`，然後連線關掉；`decidePolicyFor response` 看到這個標記就取消，網頁留在原本那頁。
  3. WebKit 收到被切掉的回應會重試。代理 3 秒內收到同一個插件、同一個 method 和網址的請求時，回同樣的 head，不再找伺服器，
     所以伺服器只收到一次（POST 也只送一次）。
  4. 顯示「已加入下載」。（2026-12-21 以前 `auto`、`event` 是先接再問；`web.downloads` 是 `off` 的根本不接手。）
  5. 中斷時：能續傳的（GET、內容沒壓縮、`Accept-Ranges: bytes` 或有強 ETag／Last-Modified）用背景 URLSession 從斷掉的地方
     接著下載（`Range` 加 `If-Range`），暫停再繼續也是這樣。不能續傳的（POST 等）任務失敗：「下載中斷了，這個檔案不能續傳：請回到網頁重新下載」。
     續傳時帶插件網站資料裡的 cookie（任務記 `cookies: "jar"`）。
- **託管的 cookie**（2026-12-21，architecture-next.md 第 9 節「託管搬到代理層」）：
  - 每個託管的插件一個 `WebProxyCookieVault`（DMSniff），由 `WebProxyServer.keepCookies(_:for:)` 綁到它的帳號。
  - 回應：HttpOnly 的 `Set-Cookie` 收進存放區，從回應拿掉；沒標 HttpOnly 的照樣交給 WebKit，同名的一般 cookie 會把收著的拿掉。
    跨站子資源的回應裡的 HttpOnly cookie 直接丟掉，不收也不交給 WebKit。
  - 請求：把存放區裡符合的加進 `Cookie`，同名的取代 WebKit 送的。網域、路徑、Secure、到期由代理算；
    SameSite 看 `Sec-Fetch-Site`／`Mode`／`Dest`，http 網站 WebKit 不送這些時看 Referer；跨站的子資源請求不加。
  - 每個請求都經過 `carry`：上游是代理自己的連線（`WebProxyUpstream.exchange`，2026-12-22 起 HTTPS 也是）、
    WebSocket 的 handshake（`tunnel`，2026-12-22 起 101 回應裡 HttpOnly 的 `Set-Cookie` 也收）、接手的下載（`handOver`，不收 `Set-Cookie`）都一樣。
  - 只有有到期日的存成檔案（`Application Support/ProxyCookies/<插件 ID>.json`，檔案保護 `completeUntilFirstUserAuthentication`），
    session cookie 只在記憶體。刪除插件時一起刪。
  - App 替插件發的請求（`GM_xmlhttpRequest`）用另一組帳號（從 60000 起），當成同站，收著的 cookie 照樣帶上。
  - 換成託管時，WebKit 裡已經有的 HttpOnly cookie 搬進存放區；換成不託管（`read`）時，收著的還給 WebKit（從記憶體裡的存放區拿，
    session cookie 也在），存放區和檔案丟掉。
  - 使用者切換（2026-12-21）：插件在權限宣告 `cookiesAdjustable: true` 時，設定頁多一個「登入資料」區塊，開關是「託管登入資料」。
    - 選擇存在插件的偏好 `cookieCustody`。`PluginRegistry` 讀插件時套用：託管打開時保留宣告的模式（`read` 換成 `managed`），
      關掉時換成 `read`；`InstalledPlugin.declaredCookies` 記宣告的。切回和宣告一樣時刪掉偏好。沒宣告 `cookiesAdjustable` 的插件不理這個偏好。
    - `AppModel.setCookieCustody`：registry 重讀，代理重新 `attach` 那個插件的資料區（搬 cookie），開著的瀏覽器換成新的插件資料，
      分頁不關。代理、`GM_cookie`、網頁都不知道有這個開關：它們只看到插件現在的模式或 WebKit 裡有什麼。
    - 內建「網頁下載」2026-12-21 起宣告 `cookies: "read"` 加 `cookiesAdjustable`：預設不託管，`GM_cookie` 讀得到全部，可以在設定打開託管。
  - 效果：網頁的 JS、宿主的腳本、使用者腳本、`GM_cookie`、任何讀 WebKit 存放區的程式都拿不到 HttpOnly 的 cookie，
    這些地方都不知道有託管。app 自己要用 cookie 的地方經過 `PluginCookieJar`，兩份都看得到。
  - 限制：`localhost`、`127.0.0.1` 不經過代理，拿不到收著的 cookie（只影響本機測試）。
  - 驗證：DMApple 的 `WebProxyCookieTests` 5 個（收起和照傳、網域／路徑／SameSite、請求的位置、只存有到期日的、
    經過真的代理端到端）。模擬器（內建「網頁下載」）：伺服器設 `vis=1` 和 `hid=2; HttpOnly`，重新整理後伺服器收到兩個，
    網頁的 `document.cookie` 只有 `vis=1`。（當時 HTTPS 走 URLSession 轉送，只有建置過；2026-12-22 起 HTTP 和 HTTPS 是同一條路。）
- **一般路線**（2026-12-22，architecture-next 第 10 節「代理的兩條路」）：
  - 上游一律是代理自己的連線（`WebProxyUpstream`），拿掉了 HTTPS 的 URLSession 轉送（`forward` 和它的 delegate）。只有 HTTP/1.1。
  - 壓縮：送出的 `Accept-Encoding` 只留代理解得開的（gzip、deflate、br，`WebProxyContentCoding.acceptable`）。接手時代理自己解開
    （`WebProxyContentDecoder`：gzip、deflate 用 zlib，可以有好幾段 gzip；br 用 Compression），任務收到的是原本的檔案；
    壓縮過的照舊標成不能續傳、大小不知道。解不開的編碼不接手，交給網頁。
  - 判斷是不是下載：插件的事（2026-12-24 起，`RichBrowser.tell`）。代理和 WebKit 的退路（`RichBrowser.decide`）都把回應的標頭整理成 `PageResponse` 給它。
    判斷是網頁的回應記在分頁上（`BrowserTab.giveBack`），WebKit 接著問時不再問一次。
  - Cookie 存放區找不到 Referer 時看 `Origin` 判斷同站（WebSocket 的 handshake 沒有 Referer）。
- **背景路線**（2026-12-22）：
  - 長按「下載連結」、`<a download>`：App 自己發（`RichBrowser.downloadInBackground`），cookie 從插件的存放區和代理的保管區拿
    （`PluginCookieJar`），帶網頁的 User-Agent 和 Referer。背景 session 不能經過代理（App 被暫停時代理就停了），所以沒有用 header 標記。
  - 插件切換模式：`indium.browser.backgroundRoute({ timeout })`（要宣告 `operation.browser`，插件的網頁要經過代理）。接下來第一個導覽
    （頁面、iframe）交給背景 session，一次有效，逾時 5 到 600 秒（預設 60）；`backgroundRoute(false)` 關掉。網頁的圖片、XHR、串流不受影響。
    代理在 `answer` 裡把請求（method、header、加上保管區 cookie 的 `Cookie`、表單內容 `WebProxyRequest.body`）交給背景 session。
    代理只在有東西要交回、或那個插件的開關打開時才停下來問 App（`BackgroundRoutes`，鎖保護，不用進 MainActor），其他請求照舊直接送。
  - 暫定下載（`URLSessionEngine.provisional`、`ProvisionalDownload`，DMApple）：背景 session 先發，還沒有任務。第一次進度回呼
    （空內容時是結束時）拿到回應標頭。插件模式的導覽只在插件說是下載時才開視窗；使用者要求的（長按、`<a download>`）2xx 都問。
  - 視窗（`HeldResponse`，說明寫「已經在背景下載」）：
    - 「下載」：建 `builtin/http` 任務，引擎拿到 handle（`ArrivingResponse`），`URLSessionEngine.attach` 把進行中的下載掛到項目上，不再請求，App 進背景也繼續。
      對應記在 `provisional-downloads.json`，App 被系統重新啟動時也找得到項目。已經下載完的直接放好。
    - 選別的引擎：取消暫定下載，那個引擎重新請求。
    - 「取消」：瀏覽器顯示不了的類型（`PageResponse.canShow`）直接停掉下載，網頁留在原頁；其他的等下載完交回網頁。插件模式是代理直接回這個檔案；長按、`<a download>` 是讓分頁載入那個網址，代理用存好的檔案回
      （`RichBrowser.stash`，5 分鐘內有效，用一次就刪）。有轉址時先回 302 到最後的網址，再從檔案回，不再請求。
      交回的回應拿掉 `Set-Cookie`（背景 session 的 cookie 收不到）和已經解開的 `Content-Encoding`。
      插件的網頁沒經過代理時，長按的「取消」讓分頁重新請求。
  - 失敗：插件模式回 502（不改走代理自己的連線，表單可能已經送到伺服器）；長按顯示「下載失敗」。
  - 限制：插件模式網頁要等整個檔案下載完；中間幾跳的 `Set-Cookie` 拿不到；背景送帶內容的 POST 只在前景（單元測試）驗證過。
- 驗證（2026-12-20）：
  - DMApple 的 `WebProxyTests`（放行、接手的 GET 伺服器只收到一次、POST 只送一次、取消、導覽判斷）、
    `AdoptedTransferTests`（完成、中斷後用 Range 續傳、暫停再繼續、POST 中斷、刪除）。
  - 模擬器上的「媒體嗅探示範」插件：HLS 影片播放時嗅探到 `.m3u8`，換頁後嗅探到 `.mp4`，面板的「下載」各自變成任務；
    點附件連結，伺服器只收到一個 GET，檔名是 `季報告.bin`，內容和伺服器上的一樣，`download` 事件回 `kept` 同一個任務；
    POST 表單只送一次，得到 `export.csv`。
  - 模擬器上的「網頁下載」：同一個測試網站的 POST 表單只送一次，任務完成（`export (1).csv`，38 位元組）。
  - 模擬器上的「媒體嗅探瀏覽器」（2026-12-23 改名「網頁媒體」，2026-12-25 起是預裝插件 `App/PreinstalledPlugins/web-media`，英文名 WebMedia；任務和檔案預設用網頁標題命名）：首頁 `https://www.google.com` 經代理正常顯示；
    測試網站的 HLS 影片讓工具列數字變 1，面板列出 `index.m3u8`，按「下載」變「已加入」，得到 MP4（H.264＋AAC，3.04 秒）。
  - 轉給網頁的內容（伺服器的回應、`answer` 的內容）用 `WebProxyStream.send`：等連線收下一塊才讀下一塊。網頁離開時寫入失敗，
    代理就關掉到伺服器的連線；網頁收得慢時伺服器跟著慢，不會堆在記憶體。
  - 踩過的坑：WebKit 問憑證的方法是 `webView(_:respondTo:)`。寫成 URLSession 的 `didReceive challenge:` 也編譯得過，
    但 WebKit 不會呼叫，HTTPS 網站全部變成 -1202（憑證無效）。

### 不受信任的憑證（`CertificateStore`、`CertificateWarningView`，App；`CertificateExceptions`，DMCore）

使用者 2026-12-23 定的：自簽憑證要和 Chrome 一樣，讓使用者知情後自己選。

- 憑證不受信任時，瀏覽器用整頁警告蓋住分頁：原因、憑證名稱、期限、SHA-256 指紋；展開「進階」才有「繼續前往（不安全）」。
- 允許的是「這個插件的瀏覽器、這個主機和埠、這一張憑證」，記 7 天（`PluginState/<id>/certificates.json`）。憑證換了會再警告，並說和上次不一樣。
- 允許之後網址列一直有紅色的「不安全」，選單裡可以「不再允許」；清除網站資料、移除插件時一起清掉。
- 不能繼續的兩種：憑證已撤銷（iOS 查得出來時）、網站之前要求只用安全連線（HSTS）。允許過的網站說的 HSTS 不算數，否則憑證一換就再也進不去。
- 走代理的由代理的 `proceed` 問；WebKit 自己連的（不走代理的插件、本機的位址）在 `webView(_:respondTo:)` 問。兩邊用同一份。
- 只在插件的瀏覽器裡有效：登入視窗、插件自己的網頁、一般下載（系統的 URLSession）遇到不受信任的憑證照樣失敗。
- 網址列只打 IP、`localhost`、`.local`、`.lan` 等區網名稱時用 `http://`（`AddressInput`），其他用 `https://`。

### 網頁打不開

- WebKit 打不開網頁時留在原來的頁面。瀏覽器在網址列下面顯示一條「打不開 X：原因」，可以重試（不是 GET 的不行）或關掉
  （`PageFailure`、`PageFailureStrip`，`BrowserTab.failure`）。
- 經過代理的網頁，WebKit 只看得到連線斷掉；真正的原因問代理（`WebProxyServer.failure(for:)`：找不到主機、連不上、憑證無效、逾時）。
  代理只記導覽（`WebProxyRequest.navigation`，HTTP 網站沒有 `Sec-Fetch-Dest` 也算）。
- 接手下載時代理會切斷網頁的連線，那不算失敗（`BrowserTab.takenAway`）。

### 防火牆（`Firewall`、`FirewallRules`，DMCore；`CFirewall`；`FirewallView`，App）

**一疊，同一套格式**（使用者 2026-12-23，`NetworkPolicy`）：

```
連線 → app 的防火牆 → 插件的防火牆 → 任務的 firewall 參數 → 出去
```

| 層 | 規則從哪來 | 沒有規則符合時 | 誰執行 |
|---|---|---|---|
| app | 設定 → 防火牆設定；Indium SE 另有一條固定的 | 放行 | app |
| 插件 | 插件在 `plugin.json` 的 `firewall` 宣告的，加上使用者在它的設定頁改的 | 拒絕 | app |
| 任務 | `firewall` 參數：子任務自動帶入父插件的規則；使用者新建的在彈窗裡填，預設不限制 | 看參數 | 一個任務一個沙盒的由 app；daemon 類由它自己 |

- L3 看 IP 和埠，L4 看網域、可以用萬用字元。每一層都放行才連得出去，包括 libtorrent、FFmpeg、libcurl、ed2k 自己開的連線。
- daemon 類（一個東西服務所有任務，包括所有內建引擎）的參數必須有 `firewall`：app 分不出它的連線屬於哪個任務，所以由它在內部套每個任務的規則。
- 任務那一層靠 daemon 自己遵守，app 保證不了，所以列在插件目錄的審核要求（`website/STORE.md`「審查指南」），沒做到不收。
- 不替 BT、ed2k 開特例。父插件只放行幾個網域時，BT 的 peer 自然連不上；要用 BT 當子任務，就得宣告可以連任意位址。
- **一份規則怎麼判斷**：L3、L4 各由上往下，第一條符合的算數；任一份說擋就擋，沒有人說擋而且有人說放就放，都沒說看 `default`。
- 插件的宣告是 `permissions.firewall`，`network` 和 `sockets` 是它的簡寫；使用者在插件的設定頁改（`PluginState/<id>`）。任務的在新建視窗和任務詳細頁。
- **網頁的請求只看使用者改過的規則**：插件宣告的 `network` 管的是它的程式，它開的網站自己要連哪裡是網站的事（`web.navigate` 管能去哪裡）。
- **`builtin/gopeed`** 的一個任務可能有好幾個擴充經手，用它們合起來的規則（`FirewallRules.shared`）。
- **函式庫怎麼分任務**：`CFirewall` 的表分成 app、容器、函式庫、每個工作各一格（`FirewallScopes`、`LibraryRules`）。libtorrent 每個種子一格（擴充 `indium_filter.hpp`，連 web seed 的網址也看）；
  ed2k 每個檔案一格；Linux 的 socket 用 `SO_MARK` 標上任務的 `mark`。查到的位址記在放行的名稱底下，所以只放行網域的插件也能用自己連線的函式庫。

設定 → 防火牆設定，兩種版本都有（使用者 2026-12-22）。兩份規則，各自由上往下比對，第一條符合的生效，都不符合就放行：

- **L3**：方向（Outbound、Inbound）、協定（TCP＋UDP、TCP、UDP）、一或多個「網段:埠」、DROP 或 ALLOW。
  Outbound 的埠是對方的，Inbound 的埠是自己監聽的那一個。寫法：`0.0.0.0/0:5353`、`[::/0]:5353`、`192.168.1.0/24`、`*:6881-6889`；
  `*` 是所有 IPv4 和 IPv6。IPv4 對應的 IPv6 位址（`::ffff:1.2.3.4`）當成 IPv4。
- **L4**：網域（`example.com`、`*.example.com`、`*`）、DROP 或 ALLOW。位址不是網域，只看 L3。
- **Indium SE 固定的一條**（`FirewallRules.Packet.appStore`）：Outbound、5353 和 49152、所有位址，DROP。永遠排第一，不能改也不能刪。
  完整版沒有固定的規則，預設是空的。`::/0` 是補上的，只寫 `0.0.0.0/0` 時走 IPv6 就能繞過。

L3 的表在 C（`CFirewall`），整個行程一份：Linux 環境和 libtorrent 是預先編好的函式庫，從 C 的函式指標直接問同一份。

| 連線 | L4 | L3 |
|---|---|---|
| 插件的 `fetch`（`FirewallTransport`） | 每一次轉址都比對 | 規則和位址有關時走 App 內的通道（`WebProxyTunnel`），由它解析、只連放行的位址；只和埠有關時直接判斷 |
| 插件的網頁、`GM_xmlhttpRequest` | 本機代理連線前（`WebProxyGate`），擋下時回 403 和原因 | 同左 |
| `builtin/libcurl` 和帶代理、指紋的 `fetch` | 每一次轉址都比對 | 開 socket 之前 |
| Linux 環境 | 查 DNS 時（53 埠轉到 App） | `connect`、`sendto`、`accept`、收 UDP 時 |
| BitTorrent、ed2k | 查網域時 | 開檔關卡（`NativeGate`）；每個種子、每個檔案再看自己的 |
| 系統的背景下載（一般下載、HLS／DASH 的分段） | 開始前一次 | 開始前解析一次，有任何一個位址被擋就不下載 |

- **有自訂規則時，所有插件的網頁都走本機代理**，平常不走的也走；代理沒在跑時不直連。只有固定的那條時照舊。
- **Inbound**：只有 Linux 環境、BitTorrent 和 ed2k 會監聽。擋下的 TCP 連上後馬上重設；UDP 丟掉。迴路一律放行（App 靠它和插件說話）；
  三分鐘內送過 UDP 的對象，回覆也放行。
- **管不到的**：直接連 IP、或自己用加密 DNS 查的程式，只有 L3 有用；系統的背景下載開始之後的轉址；
  網頁裡連 `localhost`、`127.0.0.1` 的請求（WebKit 不把它們交給代理）和 WebRTC；App 自己拿插件目錄、更新的連線。
- 49152 是裝置配對服務常用的埠，不是保證的埠，所以固定的那條只擋得住常見的情況。

### Linux 環境（`runtime.env: "linux"`，`LinuxProgram`，DMLinux）

守護進程型插件也可以是一個 Linux 程式，app 用 ish-arm64 的分支（使用者模式的 ARM64 模擬器加 Linux 系統呼叫層，
GPLv3＋LICENSE.IOS）在自己的容器裡跑它。

```json
"runtime": { "env": "linux", "image": "alpine:3.22.8", "overlay": "overlay.zip",
             "init": "/opt/linux-fetch/daemon", "args": [], "port": 7310,
             "ui": { "serve": "runtime", "start": "/" },
             "parameters": ["firewall"],
             "permissions": { "network": ["*"], "sockets": ["tcp", "udp"] } }
```

- **映像檔**：`image` 只能是 app 內建清單裡的名稱加版本（`LinuxImageCatalog`；目前只有 Alpine 3.22.8 aarch64
  minirootfs，約 4 MB），不能寫 `latest`，上限 512 MB。第一次用到時下載，檢查大小和 sha256。
- **根目錄**（`LinuxEnvironment`；`ilx_root_open`）：每個插件一個，由上往下是 `overlay[ dbfs, erofs(插件), erofs(映像) ]`，三種都是核心的檔案系統
  （fork 的 `fs/overlay.h`、`fs/dbfs.h`、`fs/erofs.h`）。疊之前各層掛在容器看不到的地方（`/~1`…）。都在
  `Application Support/Indium/Linux`：
  - `images/<sha256>.erofs`、`plugins/<sha256>.erofs`：映像檔和插件包裡的 `overlay`，各轉一次，用同一份的插件共用，沒有插件用就刪掉。
    格式是不壓縮的 EROFS（`Linux/bridge/ilx_image.c` 直接從 tar、tar.gz 或 zip 轉；核心讀），檔案可以直接從映像對應到記憶體。
    zip 照 Unix 權限，沒有就目錄 0755、檔案 0644；`..`、經過符號連結的項目、裝置檔都略過。
    `overlay` 的資料夾蓋住映像裡的連結時（Debian 的 `/bin`）拒絕，不然連結後面的檔案會全部不見。
  - `storage/<插件>/root/`：寫過的東西，一個 `dbfs`，裡面是疊層的 `upper` 和 `work`。`fs.db`（SQLite）記名稱、屬性、連結和 64 KB 以下的內容，
    更大的內容各是一個 `data/<編號>`。映像裡刪掉的檔案和 Linux 一樣用 0:0 的字元裝置記著。所以 Linux 的檔名、權限、連結、改名都不經過主機的檔案系統，刪掉的空間會還回去。
    小檔案開著的時候在記憶體，關閉、`fsync`、每 5 秒和 App 離開前景時寫回。疊層的一個動作（例如第一次改映像裡的檔案）在資料庫裡是一筆交易，
    中途被結束或磁碟滿了就當作沒做。
  - `storage/<插件>/volumes/<雜湊>/`：`runtime.volumes` 的每個資料夾，格式一樣，第一次用到時複製當時的內容。
  - `storage/<插件>/root.json`：`root/` 是疊在哪兩層上面寫的。和現在的不同（插件或映像更新）就整個清掉重來，只留 volume 和
    `/indium/data`，清掉的檔案最多列 20 個在插件的紀錄。
- **掛載**：插件自己的資料夾（`PluginState/<id>/data`）在 `/indium/data`；每個在跑的任務的資料夾在
  `/indium/tasks/<任務 id>`，任務結束就卸載。另外有 `/dev`（null、zero、full、random、urandom、shm）、`/tmp`、`/proc`、
  主機 DNS 寫成的 `/etc/resolv.conf`。
- **影片編解碼**（`runtime.devices: ["video"]`；分支的 `fs/video.c`、`fs/video-device.c`，`Packages/DMMedia/Bridge/videotable.c`、`videocodec.c`）：
  `/dev/video0` 解碼、`/dev/video1` 編碼，照 V4L2 有狀態編解碼器的介面，現成的 ffmpeg 用 `h264_v4l2m2m` 這類編解碼器就能用。
  - 裝置整個在分支裡（佇列、控制項、事件、工作執行緒），但它沒有編解碼器：app 交給它一張函式表（`fs/video.h`，這裡是 `struct ilx_video`），沒有就沒有這兩個裝置。
  - 表的另一邊是 `videocodec.c`，用 libavcodec。硬體是一張張的表（`videohardware.h`），`videohardware.c` 列出每個平台有哪些、
    照什麼順序問。在執行的那台機器上才知道有沒有，每個串流都從頭問起，都不行就用軟體：

    | 平台 | 後端 | 解碼 | 編碼 |
    |---|---|---|---|
    | iOS、Mac | VideoToolbox（`videotoolbox.c`） | H.264、HEVC、VP9、AV1 | H.264、HEVC |
    | Android | MediaCodec（`mediacodec.c`） | H.264、HEVC、VP8、VP9、AV1，看手機 | H.264、HEVC、VP8、VP9，看手機 |
    | Windows | Direct3D 11、Media Foundation（`d3d11.c`），不分顯示卡廠牌 | H.264、HEVC、VP9、AV1、MPEG-2 | H.264、HEVC |
    | Linux | 依序：VA-API（Intel、AMD，`vaapi.c`）、NVDEC／NVENC（NVIDIA，`nvidia.c`）、系統的 `/dev/video*`（ARM 板子和筆電，`v4l2host.c`） | H.264、HEVC、VP8、VP9，前兩個還有 AV1、MPEG-2 | H.264、HEVC，VA-API 和 V4L2 還有 VP8 |

    - 兩種後端：一種是 libavcodec 拆流、硬體算圖（VideoToolbox、Direct3D、VA-API、NVDEC），畫面再搬回記憶體；另一種是系統整顆的編解碼器
      （MediaCodec、V4L2），要先知道畫面多大才能打開，所以自己讀串流的標頭（`videoheaders.c`），尺寸變了就重開一個。
    - Linux 的 libva 和 NVIDIA 的函式庫用到時才找（`valibrary.c`），沒有的機器一樣能開。NVIDIA 的驅動沒有 VA-API，所以另外接。
    - MPEG-4 一律用軟體，MPEG-2 在 Android 也是：Android 自己的 MPEG-4 解碼器不認得 B 畫格，會不聲不響給錯的畫面。
    - 左邊或上面有裁切的影片，VideoToolbox、MediaCodec、V4L2 不一定說得出畫面從哪裡開始，改用軟體。
    - 對 FFmpeg 的修改在 `Packages/DMMedia/patches/`（MediaCodec 的指定關鍵畫格、10 位元、卡住時放棄；V4L2 的停頓；Media Foundation 的舊 Intel 驅動、等待的上限）。
  - 軟體有什麼：iOS 和 Mac 用 App 裡那份 FFmpeg（`scripts/build-ffmpeg.sh`），沒有 H.264、HEVC 的軟體編碼器。其他平台編成一個函式庫
    （`Packages/DMMedia/build-platform.sh`，App 用 `ilx_set_video(indium_media_video())` 接上）：解 H.264、HEVC、VP8、VP9、AV1、MPEG-2、MPEG-4，
    編 H.264（OpenH264）、HEVC（Kvazaar）、VP8、VP9。
  - 硬體中途失敗時（App 進背景、驅動重啟），換清單上的下一個接手，最後是軟體；只有那一個時就重開它。解碼從上一張關鍵畫面重解一次，已經交出去的不再交；
    編碼把還沒出來的畫面重編，從那裡起是新的一段。程式看不出來，一張也不少。
  - **驅動當掉或卡住時**（`videoguard.c`）：Windows 和 Linux 的顯示卡驅動在 App 的程序裡，它當掉 App 就跟著結束。iOS、Mac、Android 的在系統的另一個程序裡，
    V4L2 的在核心裡，當掉只是一個錯誤，由上一項接手，不用另外處理。
    - **先在別的程序試**：App 每次執行，每種工作（解或編、格式、後端，編碼再加上尺寸）第一次用硬體之前，把自己的程式再開一次（`Indium --try-video …`，`Program.main` 的第一件事），
      在那裡編或解幾張。沒有做完就結束、超過 10 秒、或硬體的部分超過 4 秒，這次執行就不用那個硬體。試跑開不起來不算硬體的錯。結果不留到下次，所以更新驅動不用另外處理。
    - **記得誰當過**：硬體工作時記在 `Support/Log/video.txt`（`works`），做完擦掉。App 當掉、而且可能是驅動（`CrashReport.mayBeDriver`）時，下次啟動改成 `fault`，
      同一版驅動不再用那個硬體做那種工作；App 換版本就重新來過。App 是被關掉的不算。
    - 還是會結束 App 的只剩試跑正常、之後才當的驅動，每種工作一次。驅動卡住而不回來時，App 自己攔不住，只有 Windows 的編碼會在 5 秒後放棄（`patches/ffmpeg-mediafoundation.patch`）。
  - **在一台機器上確認硬體**：`build-platform.sh` 也編出 `videotest`，直接執行就會列出每種格式由誰編解碼、和軟體的結果是否每張相同。
    環境變數：`INDIUM_VIDEO_HARDWARE` 只用哪個（`none` 是都不用）、`INDIUM_VAAPI_DEVICE` 用哪張卡、`INDIUM_VIDEO_LOG=1` 印出選了誰、
    `INDIUM_VIDEO_LOSES_HARDWARE=<編號>` 假裝硬體在那一張失去（測試用），`INDIUM_VIDEO_FAULT` 假裝驅動在試跑時（`trial-crash`、`trial-abort`、`trial-hang`）或在那一張（編號）當掉。
    它也先試跑，`INDIUM_VIDEO_UNTRIED=1` 就不試。
  - 上限：同時 8 個，緩衝區一共 384 MB。
- **檔名**：App 的資料夾裡外看到的一樣（`FolderAbilities`），磁碟放不下的名稱給 `EINVAL`、`EILSEQ`、`ENAMETOOLONG`，連結、管線、裝置給 `EPERM`。
  容器自己的根目錄收 Linux 的所有名稱。每個掛載點能放什麼在 `/sys/fs/indium/<major>:<minor>/`，`/proc/self/mounts` 寫 `direct` 或 `escape`。
- **和 Linux 一樣**：`DMLinuxTests/files` 照種子做幾千個隨機的檔案操作，`linux.txt` 是真的 Linux 做同樣操作的結果（`record.sh`），容器要一模一樣。
- **關在裡面**：用 Linux 自己的命名空間和控制群組，沒有自己的做法（2026-12-29，使用者定的；之前是核心裡的容器編號）。

  | 誰的 | 什麼時候做 | 有什麼 |
  |---|---|---|
  | 根目錄（`ilx_root_open`） | 開根目錄時 | 掛載、使用者的命名空間。裡面只有自己的東西，沒有別的插件的，也沒有主機的 |
  | 容器（`ilx_start`，`enter_container`） | 每次啟動 | 程序、網路（連到主機的網路）、主機名稱（`localhost`）、IPC、控制群組的命名空間；控制群組 `/indium/<編號>` |

  - 程式是 root，但只在自己的使用者命名空間裡：可以 `chown`、掛 `tmpfs`、`proc`，不能掛主機的資料夾（`real` 給 `EPERM`）、不能建裝置檔。
  - 橋接層用控制群組認出是哪個插件的程序：防火牆、送信號、`mount -t indium`、當掉時記是誰都看它。
  - 它的第一個程序是 1 號。Linux 不把沒有處理函式的信號給 1 號，所以 app 送 SIGTERM 而程式沒有處理時，橋接層改送 SIGKILL。
  - app 掛的資料夾，容器卸不掉。`/proc/mounts` 不寫主機的路徑，沒有 `/proc/ish`。
  - 一個根目錄同時只有一個容器，再啟動給 `EBUSY`。
  - `DMLinuxTests/jail` 是一個試著跑出來的程式。
- **啟動**：以 root 跑 `init` 和 `args`，工作目錄 `/`，環境變數 `PATH`、`HOME=/root`、`LANG=C.UTF-8`、
  `INDIUM_PROTOCOL=0`、`INDIUM_PORT`、`INDIUM_DATA`、`INDIUM_TASKS`。stdout、stderr 一行一行進插件的紀錄。
  程式要用 `AF_VSOCK` 聽 `port`，app 每 0.1 秒試一次，最多 60 秒（第一次要下載和展開映像檔，另外最多 15 分鐘）。
- **映射著的檔案被截短**：容器自己的檔案先改紀錄，沒人映射了才截主機的（`fs/dbfs.c`）；直接用主機檔案的資料夾照截。讀到不在的部分時，程式和在 Linux 一樣收到 `SIGBUS`（Windows 主機上是讀到 0），App 不會被結束。
- **具名管線**在核心的記憶體裡（fork 的 `fs/fifo.c`，`generic_openat` 開），檔案系統只記名稱，主機上沒有。
- **設定的檔案**：`/indium/settings` 是記憶體裡的唯讀掛載（和 `/sys` 一樣是沒有資料夾的 `dbfs`），App 用 `ilx_setting` 換掉裡面的檔案。`LinuxProgram.settingsChanged` 先換檔案，
  這段期間要給程式的訊息先排著，換完才送。`secret` 欄位不放。
- **通訊**：vsock 上每行一個 JSON（fork 的 `fs/vsock.c`）。只有 app 和容器自己開得了連線（`ilx_connect`，直接交一對主機 socket），埠是它的網路命名空間的，
  所以不必密碼，也不佔裝置的埠。app 先送 `hello`，之後兩邊都是 `call`（介面的函式名稱和參數）和 `reply`。
  程式呼叫時不寫 `id` 就沒有回答；app 呼叫的只有 `engine.add`、`daemon.request` 一定要回答。`engine.start` 多帶 `folder` 和 `mark`。
- **頁面**：`ui.serve: "runtime"` 時整頁（不只 `/api/…`）都交給程式回答，入口是 `ui.start`。
- **一個接一個**：同一個插件的容器共用根目錄和掛載點，下一個要等上一個收乾淨才啟動（`LinuxEnvironment.close`／`waitUntilClosed`）。
  2026-12-22 以前，閒置關掉的 Linux 插件在同一次執行期間再也啟動不了：準備根目錄時對已經掛著 procfs 的 `/proc` 再建一次資料夾，回 EPERM。
- **何時在跑**：和 QuickJS 的守護進程一樣，閒置 30 秒結束；結束時先送 SIGTERM，5 秒後 SIGKILL，
  卸載所有資料夾，釋放容器編號（最多 63 個）。程式自己結束時，還在跑、不是在等子任務的任務標成失敗。
- **網路**（容器的 socket 都經過分支的 `fs/netpolicy.h`，App 用 `ish_netpolicy_set_decider` 決定）：
  - 問 App、插件、任務的防火牆（見上面「防火牆」）。任務的看 socket 的 `SO_MARK`：程式替任務開的 socket 要標上 `start` 給的 `mark`；標了不是自己的就擋。
  - 送往迴路以外 53 埠的 TCP、UDP 都轉到 App 的小 DNS（`LinuxNameServer`；橋接層要核心轉向，容器看到的還是原本的位址），
    不管程式寫的是哪一台伺服器：先比對 L4，擋下的回 NXDOMAIN；其他交給系統查（`DNSServiceQueryRecord`，VPN 和 DNS 描述檔照樣有效）。
    容器看到的來源位址還是它問的那一台。`.local` 會變成 mDNS，所以 L3 擋 5353 時一律回查無此名稱，否則最多等 2 秒。
  - 迴路（127.0.0.0/8、::1）都可以連。`listen` 才能在迴路以外的位址聽。
  - 其他 socket 類型（raw 等）都擋。只放行網域時，靠小 DNS 記住那些網域查到的位址（`indium_fw_learn`），連那些位址就算連那個網域。
  - 被 iOS 收回的 socket（見「被暫停過之後」）：fork 的 `fs/sockrestart.c` 用和開檔關卡一樣的規則，在 `bind`、`listen`、`setsockopt` 的當下記下來，
    `ilx_sockets_resume` 換成同樣設定的新 socket（號碼不變），等它的 poll 重新登記，卡在 accept 和 poll 裡的重新開始等。
    原本 iSH 只在暫停前記下聽連線的名字，回來時只重新 bind，沒有 `listen`、UDP 和 kqueue 的登記，而且沒有人呼叫；改寫成這樣。
    誰在等也改成每次等待記一次（原本每個 poll 成員記一次，等待中成員有增減就對不上，task 結束後還留在清單上），task 結束時拿掉。
- **不是安全邊界**：所有容器在同一個行程、同一個模擬器裡。模擬器有錯的話，命名空間擋不住。
- **建置**：`Linux/meson.build` 把分支當子專案（`subprojects/ish`，`build.sh` 做的連結，指向 `ISH_SRC`），和 `Linux/bridge/` 編成一個函式庫；
  介面在 `Linux/include/indium_linux.h`。`Linux/build.sh` 編 macOS、iOS 模擬器、iOS 三份並做成 xcframework；
  `Linux/build.sh linux-arm64|linux-x64|android-arm64|windows-x64|windows-arm64` 編其他平台的共用函式庫。
  `Linux/test/ilx_test.c` 是在每個平台上跑的測試。`Linux/bridge/` 是 MIT。
- **分工**：分支只放通用的功能，自己就能編譯使用（`ish` 命令列）。只有 Indium 用的都在 `Linux/bridge/`，從核心的接入點接上：
  檔案系統用 `fs_register()`（容器自己掛的 `indium`），連線的規則用 `ish_netpolicy_set_decider`，影片用 `video_set_codecs`，容器用 `kernel/ns.h` 和 `kernel/cgroup.h`。
  分支的測試在 `tests/regress/`（`regress_overlay`、`regress_fifo`、`regress_sock_rules` 也能在真的 Linux 上跑）。
- **速度**：iPhone、iPad 和 Mac 的 Indium SE 逐段直譯；**Mac 完整版把客體的程式翻成機器碼**（分支的 `-Djit=true`，只有 macOS 那份有編進去）。
  由 `LinuxBackend.translates` 決定（環境變數 `ISH_JIT`），沒開就是直譯；系統不給可執行的記憶體時也退回直譯。
  Mac 上 Go 寫的測試程式（2026-12-26）：解壓 deflate 276 → 1244 MB/s、排序 67 → 202 MB/s；sha256 734 → 584 MB/s，這種本來就一個指令做很多事的反而慢一點。
- **範例**：`Samples/indium-plugin-linux-fetch`（多連線下載，Go）：`mfetch://` 連結用好幾條 Range 連線一起下載，
  自己回整個介面（環境資訊、進度、防火牆測試）。

### 引擎裡的 native code 出錯（`CCrash`、`CrashRecorder`、`CrashReport`、`RunWatch`，DMCore；`LastRun.swift`，App）

C、C++、Rust 出錯會結束整個 App，攔不住的就記下是誰、在哪裡，下次啟動再處理。

- **接得住的**：`Wasm/host` 和 `Packages/Ed2kKit/rust` 的 panic 在 App 呼叫的邊界接住（`caught.rs`、`caught()`）。WASM 的程式結束、任務失敗。ed2k 的
  panic 多半在引擎自己的工作裡，所以由 panic hook 送出 `broken` 事件，`Ed2kEngine` 結束引擎、讓任務失敗，下次開始是新的引擎。
  libtorrent 的例外在 `ltbridge.cpp` 接住。
- **標籤**（`RunLabel`：引擎、插件、任務）：做事的執行緒先標上。JS、WASM 每個程式一條執行緒；FFmpeg 每次執行一條（`RunLabel.current` 是 TaskLocal）；
  libtorrent 在它的通知裡標自己的執行緒；容器的執行緒是核心開的，用 `ilx_current()` 問是哪個容器。
  ed2k、libcurl 和 FFmpeg 自己開的執行緒沒有標籤，看呼叫堆疊經過哪個 framework；FFmpeg 只有一個使用者時才算得出是誰。
- **出錯時**（`crash.c`）：不配置記憶體、不拿鎖，把訊號、位址、標籤、呼叫堆疊、正在做的其他工作寫進開好的 `Support/Log/crash.txt`，再把原本的處理方式放回去，讓它照樣結束，
  所以系統的報告不變。有標籤的執行緒另有一塊訊號用的堆疊，堆疊爆掉也寫得出來；沒有標籤的（容器的執行緒）寫不出來。
  C++ 沒接住的例外、Objective-C 的例外和核心的 `die()` 會附上原因。
- **下次啟動**（`AppModel.settle`，在任何引擎之前）：
  - 插件的：寫進它的紀錄（App、`fatal`），停用它，通知使用者。
  - 內建引擎的：引擎照常，它的任務先暫停（`TaskStore.hold`），種子也先不放進 session。
  - 認不出來的：只寫進 App 的紀錄（設定 → 關於 → 紀錄）。
  - 連續兩次在啟動後 20 秒內閃退：所有任務先暫停。
- **系統結束的**沒有機會寫。`run.json` 記著在不在畫面上、記憶體不足的時間，下次啟動推斷後寫進 App 的紀錄；滑掉 App 看起來一樣，所以不處理。
  MetricKit 送來的報告也寫進去。
- **紀錄**（`LogFile`）：一行一個 JSON，有時間、誰寫的（`plugin`、`app`）、等級、內容，留 300 筆。`PluginLogger` 直接呼叫是 App 寫的，`.plugin()` 是插件寫的，插件寫不出 `fatal`。
- **查是哪個函式**：`scripts/trace-crash.py` 吃分享出來的紀錄，用建置識別碼找程式。獨立的 framework 編譯時在 `Vendor/symbols` 留一份帶名稱的。
- Windows 的在 `crash_windows.c`。

### 權限（plugin.json）

每一區各自宣告（`AreaPermissions`）：

```json
"operation": { "env": "js", "entry": "operation.js",
  "permissions": { "network": ["*.example.com"], "cookies": "read", "tasks": true,
                   "web": { "navigate": ["*"], "script": "page" } } },
"engine": { "env": "js", "entry": "engine.js", "permissions": { "network": ["cdn.example.com"], "storage": true } }
```

目前有作用的：

- `network`：能連的主機：`fetch`、`runtime.webview`、子任務，以及 Linux 程式。是 `firewall` 的簡寫（見上面「防火牆」）。
- `firewall`：完整的規則，排在 `network`、`sockets` 前面看。
- `tasks`：`indium.tasks`。解析的結果不看它。
- `web.navigate`、`web.downloads`、`web.linkMenu`、`web.script`：插件的瀏覽器照它們做，見上面「插件的瀏覽器」。
- `web.sniff`：要嗅探的媒體；有它或 `web.downloads` 不是全部 `off` 時，插件的網頁走本機代理，見上面「本機代理」。

`cookies` 決定能不能帶上登入（`managed`）、讀得到 cookie（`read`）；`engines` 只檢查別的插件的引擎（內建的誰都能用）；`sockets` 是底層連線，三種環境都要宣告；
設定頁把各區的權限寫成一句話給使用者看。
從市場安裝時，索引裡審查過的 `permissions` 是上限（`PluginManifest.limit(to:)`，存在 `PluginState/<id>/reviewed.json`，每次載入都套用），見 [market.md](market.md) 的「用戶端檢查」。

**來源和作者**（2026-12-22）：索引的每一筆有 `release`：插件包是市場從原始碼做的，還是作者自己編譯的（可以是閉源），加上作者公鑰和簽過章的發佈用 commit。
`MarketService.prepare` 用 `InstalledRelease` 檢查作者簽章，裝好後記在 `PluginState/<id>/release.json`。
更新時作者公鑰不同、或版本比較舊就拒絕（插件目錄畫面跳出說明）；來源比已安裝的弱（從原始碼編譯變成作者提供，或變成閉源）一定先問。
`MarketInstallView`、插件設定頁的「來源」和列表的標籤都從它來。側載的插件沒有這份紀錄。

**下架和撤銷**（2026-12-20；2026-12-21 改成只擋安裝）：市場清單的每一筆可以有 `minimumVersion` 和 `revocationReason`，
比最低版本舊的就算撤銷，`"inf"` 是下架。`MarketService` 把每份驗過的清單存在 `MarketIndexes/<市場 ID>.json`
（下一次拉到就覆蓋），啟動時把每個插件的最低版本和原因交給 `PluginRegistry.setMinimumVersions`。
被撤銷的版本不能再安裝（「插件管理」不列出、`MarketClient.downloadBundle` 拒絕），已經裝好的照常執行：
`MarketService.revocationMessage` 組出「已下架：原因」，插件管理、設定頁頂端和 `AppModel.run` 的提示都用它。
**插件管理**（`PluginManagerView`，使用者 2026-12-22 定）：「插件」分頁右上角的「管理」。下拉拉清單、搜尋；已安裝的可以更新、停用／啟用、移除。
還沒安裝的平常不列出：設定的「搜尋未安裝的插件」（預設開）讓搜尋也找它們，「顯示未安裝的插件」（預設關）直接列出來。分頁上的數字是可以更新的插件數。
打開「插件管理」每次都重新拉清單。更新源被使用者刪掉的插件也算下架（`PluginRegistry.hasNoSource`）。細節見 [market.md](market.md)。

### 寬螢幕（`WideView`，App；使用者 2026-12-26 定）

- 寬和高都是 regular 時（iPad）並排：左邊側欄，中間清單或設定的分類，右邊任務的資訊或那一項設定。其他時候是標籤列，手機橫放也是。
- 兩種版面用同一份畫面：`DownloadsList`、`TaskDetailView`、`PluginsView`、`SettingsView` 拆出來的各段。插件的設定（`PluginSettingsView`）多了
  放在右邊的樣子：沒存的修改放在 `AppModel.settingsDrafts`，換頁再回來還在。
- 使用者在哪裡都記在 `AppModel`（`selectedTab`、`taskFilter`、`downloadsPath`），視窗變窄變寬時接得上。寬的時候 `downloadsPath` 的第一個是右邊的任務。
- 直拿放不下三欄（寬度不到 1000）時側欄收起，叫出來蓋在上面。
- 不用 `NavigationSplitView`：它把同一欄裡兩個畫面的標題列併成一條。也不用 `inspector`：直拿時蓋住清單，轉向時會關掉。
- 別的地方打開下載頁時（連結、插件），篩選回到「全部」，新的任務才看得到。

### Mac 版（`App/Mac`；target `Indium-Mac-Full`、`Indium-Mac-Store`）

macOS 14 起，只有 Apple 晶片。核心和大部分的畫面跟 iPhone 是同一份，視窗是自己的（`DesktopShell`、`Windows`）。

- **主視窗**：左邊側欄（全部、下載中、需要處理、已完成、插件），中間清單，右邊任務的資訊。插件、「打開網頁」、登入、播放器、設定都是自己的視窗。
- **選單列和右鍵選單**：`TaskCommands` 兩邊共用。空白鍵是快速查看。Dock 圖示顯示進度，下載完或失敗時通知（前景不通知）。
- **儲存位置**：預設是使用者的「下載項目」，可以換；換到哪裡用 security-scoped bookmark 記。
- **結束**（`⌘Q`）：有下載在進行時先問。結束時 `URLSessionEngine.quit()` 把每個下載的續傳資料存好，下次打開接著下載。
- **許可**：

  | | 完整版 | Indium SE |
  |---|---|---|
  | 沙盒 | 沒有 | 有（`App/Mac/Store.entitlements`） |
  | BitTorrent、ed2k | 有 | 沒有 |
  | 插件的程式 | 編成機器碼 | 直譯 |

  完整版的 `allow-jit` 給 Linux 環境用；WASM 的引擎是先寫好再改成可執行，要另一個 `allow-unsigned-executable-memory`，沒有它一跑就當掉（`App/Mac/Full.entitlements`）。
- **測試**：`AppTests/MacTests` 在 App 自己裡面跑，用它自己的視窗的畫面認字、送滑鼠事件，不需要輔助使用的權限。資料放在指定的家目錄（`CFFIXED_USER_HOME`），不碰使用者的。
  `AppTests/MacStoreTests` 在沙盒裡跑。要用固定的憑證簽名：沒有簽名的每次編譯都算另一個 App，macOS 會每次重問權限。

### 多語言

- **app 的文字**：程式裡直接寫英文，英文就是查表的 key。SwiftUI 的文字直接寫，其他地方用 `L("…")`（`DMCore/LocalText.swift`）；
  表在 `Translations/App/Localizable.xcstrings`，小工具另有一份。有十一種語言：英文、繁體中文、簡體中文、日文、韓文、西班牙文、法文、
  德文、義大利文、葡萄牙文（巴西）、俄文；其他語言看到英文。語言跟著系統，也可以在 iOS 設定裡單獨改。
  `L` 裡的 `\(count: n)` 會照單複數選字；`Firewall||settings` 的 `||` 後面只用來分開別的語言不同的兩句，不顯示。
  key 只用 ASCII，畫面上的彎引號和「…」寫在表裡的 `en`。
- **程式碼只有 ASCII**：翻譯資料夾（`Translations/`、`locales/`）、文件、別人的授權條款和 QuickJS 的原始碼以外，
  只能有可以印出來的 ASCII 字元。`scripts/check-ascii.py` 檢查。
- **插件的文字**：`plugin.json` 的 `language`（原文的語言，沒寫是未知）、`defaultLanguage`（預設標記），加上 `locales/<語言>.json`，語言不限。
  `LanguageTag.choose` 照使用者的語言順序選，再來是預設標記、英文、原文；原文語言未知時跳過英文。載入插件時選一次，畫面不用管語言。
  翻譯檔只能換文字，不能動欄位、預設值和權限。
- **Gopeed 擴充**沒有語言資訊，標成未知，不當成英文；移植的人可以在登錄檔的 `port` 補。使用者腳本的 `@name:ja` 這類標頭當成各語言的文字。
- **插件的程式**：JS 讀 `indium.languages`、`indium.language`，WASM 的 `start` 和 Linux 的 `hello` 帶同樣的兩個欄位，網頁讀 `navigator.language`。
  程式自己的句子可以放在翻譯檔的 `texts`，用 `indium.texts`（WASM、Linux 是 `texts`）拿到選好的那一種。
- `scripts/check-localization.py` 檢查漏翻和對不上的翻譯。

## 兩種版本

| | Indium SE（`STORE_BUILD`） | 完整版（`FULL_BUILD`） |
|---|---|---|
| 發佈管道 | App Store | 歐盟的 AltStore PAL（預計），其他地區用 AltStore、SideStore 等 |
| 更新源 | 固定 `se.json`，沒有設定頁 | 設定 → 更新源：預裝官方兩份清單和「未簽名插件」，都可以刪除、停用、新增 |
| 從資料夾安裝插件 | 程式碼整段編譯掉 | 有（更新源「未簽名插件」開著時），標示為「未簽名」 |
| BitTorrent | 沒有：不連結 TorrentKit，沒有註冊 `magnet:` 和 `.torrent` | 有（`HAS_BITTORRENT`） |
| 防火牆 | 固定擋 5353 和 49152，可以再加規則 | 預設沒有規則 |
| 上限（使用者 2026-12-24 定） | 免費時下載數 3、任務數 3；App 內購買三檔，一次付費永久解鎖 | 沒有上限，完全免費 |
| 主畫面上的名稱 | Indium SE | Indium |
| Bundle ID | `org.hujk.indium` | `org.hujk.indium.full` |

- 兩種版本是 `project.yml` 裡的兩個 target（`Indium-Store`、`Indium-Full`），用同一份原始碼，各有自己的 Info.plist。
  分成兩個 target 而不是兩個 build configuration，是為了讓 Indium SE 的執行檔完全不連結 libtorrent。
  2026-12-20 以前完整版叫「側載版」（`Indium-Sideload`、`SIDELOAD_BUILD`、`org.hujk.indium.sideload`）。
- **上限和解鎖**（Indium SE）：`Allowance`（DMCore）是同時下載數和任務數，沒有值就是不限；`AppModel.allowance` 在 Indium SE 看
  `Purchases.owned`（買過的階數加起來是哪一檔），在完整版固定是不限。
  - 免費 3／3，`org.hujk.indium.unlock.tier1` 是 5／10，`tier2` 是 10／不限，`tier3` 是不限／不限（初階、進階、無限）。
    升級只付差價，用另外三個項目 `tier1to2`、`tier1to3`、`tier2to3`；有哪一檔照買過的階數加起來算。都是非消耗性項目。
  - **任務數**算下載列表上還沒下載完的列（`TaskStore.unfinishedCount`）：完成和做種中的不算，一組檔案算一個，子任務不算。
    只有新增下載視窗檢查：現有的加上這次的行數超過上限，「下載」就變成「購買」（`NewTaskView.missing`）。設定裡不顯示這個上限。
  - **同時下載數**：`AppModel.maxConcurrent` 存使用者選的，`concurrentDownloads` 是實際用的（不超過上限），協調器用後者。
    沒解鎖的選項有鎖頭，選了就開購買視窗；買到夠用的那檔才切換。
  - 購買視窗是 `PurchaseView`，開的時候說明原因（`PurchaseNeed`），需要的解鎖了就自己關掉。「還原購買」在同一個視窗。
  - 全 app 只有 `Purchases` 聽 `Transaction.updates`。買過哪檔記在 `UserDefaults`，開 app 時再向 StoreKit 確認。
    回到前景時再查一次還沒完成的交易和已購清單（`catchUp`），以免漏掉通知。
    退款的通知到的當下，`Transaction.currentEntitlements` 還會列出那一筆，所以重算時要排除它。
  - 本機測試：`StoreKit/Indium.storekit` 和 `IndiumStoreTests`。測試商店會漏掉緊接在購買後（約 10 毫秒內）的退款或核准通知，測試裡要隔一下。
- `BuildFlavor`（`.store`、`.full`）在設定頁的「版本類型」顯示「Indium SE」或「完整版」。
  主畫面的名稱在 `project.yml` 的 `APP_DISPLAY_NAME`，程式用 `BuildFlavor.appName` 讀；「檔案」app 的資料夾也叫這個名字，所以顯示的路徑跟著它。
- 只有完整版才有的功能用 `#if !STORE_BUILD`（BT 用 `#if HAS_BITTORRENT`）包起來，不只是把介面藏起來。
  BT 的進入點（`addMagnet`、`addTorrentFile`）在 Indium SE 也存在，只回「Indium SE 不支援 BitTorrent」，
  解析結果裡同時有種子和一般檔案時，略過種子、照樣加入其他檔案。
- 網址 scheme 是 `indium://`。
- `indium://install?list=<清單網址>&id=<插件 id>`（市場網頁的「在 Indium 安裝」）：「插件」分頁打開「插件管理」，
  最上面列出這個插件和它的權限（`AppModel.marketFocus`、`MarketService.focus`）。只認已經加入的市場，由使用者按安裝。
