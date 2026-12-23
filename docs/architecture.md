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
│ TaskCoordinator：任務、選引擎、委託傳輸    │
├──────────┬──────────┬─────────────────┤
│ 插件網頁  │ 操作邏輯  │ 插件的瀏覽器      │
│ WKWebView │ QuickJS  │ RichBrowser     │
│ ext://    │ resolve  │ （分頁、攔截下載）│
├──────────┴──────────┴─────────────────┤
│ 引擎：URLSession（背景）                 │
│       WebKit・libtorrent（前景）          │
│       插件的引擎：Gopeed 轉換的、JS、WASM  │
│       守護進程：QuickJS、Linux 容器         │
│       （等傳輸時不用前景）                 │
└───────────────────────────────────────┘
```

程式分成這幾塊：

- `Packages/DMKit`：跨平台的 core，不用任何 Apple 專屬的框架，在 macOS 和 Linux 上都能用 `swift test` 測試。平台的差異經過它定義的接口。
  - `DMCore`：任務模型、儲存、任務協調器（`TaskCoordinator`）和選引擎的規則（`EngineSelector`）、插件 manifest、網址規則、網路權限；
    插件格式第二版和 Gopeed 轉換（`GopeedConversion`）；
    傳輸引擎的接口（`DownloadEngine`、只能前景的 `ForegroundOnlyEngine`）；
    HTTP 用戶端接口（`HTTPTransport`，見下面「HTTP 用戶端接口」）和它的 URLSession 實作；以接口為底的下載引擎（`HTTPDownloadEngine`）
  - `CQuickJS` + `DMRuntime`：JS 執行環境、插件的操作邏輯（`PluginOperations`）和引擎（`GopeedEngine`、`ScriptEngine`）、
    守護進程型插件（`DaemonEngine`）、Gopeed 相容層；網頁的接口（`PluginWebPageProvider`）、媒體的接口（`MediaMuxer`）
  - `DMWasm`：WASM 環境（`WasmEngine`），用 WasmKit 0.2.2 直譯 WASI preview 1 模組
  - `DMLinux`：Linux 環境（`LinuxDaemonEngine`、`LinuxEnvironment`），底下是 ish-arm64 分支編成的
    `Binaries/IndiumLinux.xcframework`（`Linux/build.sh` 產生，只有 iOS 和 macOS）
  - `DMMarket`：市場索引、簽章、插件包。簽章在 Apple 上用 CryptoKit，其他平台用 swift-crypto。
  - `DMTestSupport`：只給測試用的本機 HTTP 伺服器，和 HTTP 用戶端接口、下載引擎的共用測試案例（DMKit 和 DMCurl 都跑同一套）。
- `Packages/DMCurl`：HTTP 用戶端接口的 libcurl 實作（`CurlTransport`），給 Android、Windows、Linux 用。iOS app 不連它；
  它在 macOS 上也能編譯（SDK 有 libcurl），方便測試。
- `Packages/DMApple`：Apple 轉接層，用 Apple 的框架實作上面的接口：背景 URLSession 引擎（`URLSessionEngine`）、
  WKWebView 頁面（`PluginWebPages`）、AVFoundation 合併（`AVFoundationMuxer`）、Keychain（`KeychainSecrets`）。
- `Packages/TorrentKit`：BitTorrent 引擎（libtorrent），見 [TorrentKit/README.md](../Packages/TorrentKit/README.md)。
- `App/`：iOS 介面、WKWebView 插件執行、插件的瀏覽器（`App/Browser`）。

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
    （引擎照常寫：JS 換路徑時鎖住 `indium.fs`，Wasm 和 Linux 靠開著的資料夾，Linux 再告訴核心新路徑 `ilx_mount_moved`）。
- 資料夾任務在程式裡有兩種存法：
  - 全部檔案同一個引擎：一個 `DownloadTask`（`kind: folder`）。BT 的多檔種子、守護進程用 `tasks.create` 建立的都是。
  - 每個檔案各自選引擎：一個 `TaskGroup` 加上每個檔案一個 `DownloadTask`（`TaskBatch`）。解析器回傳多個檔案、或替整個結果取了名字時是這種，
    因為 Gopeed 擴充的事件是一個檔案一次。畫面、`tasks.mine()` 和 `task` 事件都把它當成一個任務。
- 解析器只回傳一個沒有名字、沒有子資料夾的檔案時，就是單檔任務。解析結果裡的磁力連結和 `.torrent` 各自成為 BT 任務；視窗選的資料夾會套用。
- 下載列表一個任務一列：進度、大小、速度、剩餘時間；引擎不同時顯示「多種引擎」。資料夾任務點進去看裡面的檔案，
  可以全部暫停、全部繼續、移除（保留檔案或連檔案一起刪）。檔案各自是 `DownloadTask` 的，也能只從任務移除一個；最後一個移除時任務也不見。
- 速度和剩餘時間（`TransferMeter`，DMCore；`AppModel.rateText`）：App 在畫面上時每秒看一次任務收到的位元組，取最近 5 秒的平均，所以不管哪個引擎都有。
  引擎自己回報速度的（`EngineProgress.downloadRate`、BT）用它的。大小不知道時不顯示剩餘時間。
- 任務狀態：排隊、下載中、已暫停、已暫停・需要前景、做種中、完成、失敗。
  - 「做種中」代表檔案已經下載完，但引擎還在提供上傳，App 不能回收這個引擎。
- 檔案的存放位置：
  - 存在 App 的 Documents 資料夾，「檔案」App 裡看得到。
  - 群組放在 `Documents/<群組資料夾>/`，裡面再照檔案的子資料夾放。資料夾任務放在 `Documents/<資料夾名>/`。
    資料夾名在建立時就決定，之後不改。BT 任務例外：拿到種子資訊後才決定它是檔案還是資料夾、叫什麼名字。
  - 每個群組有自己的資料夾：名字被別的群組用了、或磁碟上已經有這個資料夾（同一個連結解析兩次）時，
    加上「 (1)」「 (2)」。所以移除一個群組和檔案時，整個資料夾一起刪，不會刪到別的群組的檔案。
    舊資料裡可能有兩個群組共用一個資料夾，這時只刪自己的檔案，資料夾空了才刪。
  - 下載路徑（2026-12-22）：新建任務視窗可以選 Documents 底下的資料夾（`TaskPlacement`），任務和群組記在 `directory`，
    檔案或任務資料夾放進那裡（`StorageLayout.base(for:group:)`）。資料夾任務的名字在同一個資料夾裡也不重複（`freeFolderName`）。
    BT 任務也套用視窗選的名稱和資料夾（2026-12-22 起，拿到種子資訊後才放好）。
  - 任務名稱和檔名分開（2026-12-22）：單檔任務完成時，只有檔名本來是空的才把任務名稱改成檔名，使用者取的名稱不會被蓋掉。
    任務詳細頁可以改任務名稱；還沒放好的單檔任務（不在群組、一個檔案、還沒存好，`canMove`）也能改檔名和下載路徑（`TaskCoordinator.edit`）。
- 更新任務（2026-12-22）：只有資料夾任務能加檔案、子資料夾（`TaskCoordinator.addFiles`）。路徑清理後不會跑出任務資料夾，
  同名的加上「 (2)」。描述檔跟著加上新的請求，送 `update(描述檔)` 給引擎；內建 HTTP 引擎（URLSession 和 libcurl 版）
  在任務進行中直接開始新的檔案，已經完成、失敗的任務回到下載中。單檔任務回錯誤（`TaskUpdateError.notFolder`）。
  任務進行中加的檔案記在協調器（`addedWhileRunning`）：引擎還沒處理到 `update` 就回報「完成」時，沒回報過的新檔案不標成完成，
  任務重新開始一次；引擎重新開始後的「完成」照常算全部。
- 管理的插件（`managedBy`，2026-12-22）：守護進程用 `indium.tasks.create` 建立、使用者同意的任務記著那個插件，它拿得到 handle
  （見「提出任務」）。
- 任務檔 `Application Support/Indium/tasks.json`：
  - 內容是 `{ "version": 2, "groups": [...], "tasks": [...] }`。
  - 讀不懂的任務檔改名成 `tasks.unreadable-<時間>.json` 留著，不會被下一次存檔蓋掉。
- 每個任務記錄自己用哪個引擎。下載列表上的引擎標籤點下去會出現提示：
  - URLSession：「正在使用 URLSession 下載，可背景下載」
  - 其他引擎：「正在使用 X 下載，請保持前景」

## 引擎

| 引擎 | 背景 | 用途 |
|---|---|---|
| `builtin/http` | 可以 | 一般的 HTTP(S) 請求（可以指定 method 和內容），cookie、UA、Referer 明確寫在 header 裡。內建瀏覽器攔到的 GET 下載、本機代理接手的下載（GET、POST）都是它的任務。iOS 上是背景 URLSession，其他平台是 libcurl |
| `builtin/hls` | 可以（清單和分段是委託傳輸） | HLS（`.m3u8`）和 DASH（`.mpd`）：下載清單和分段、解密、合併成一個 MP4（見下面「HLS／DASH」） |
| `builtin/webkit` | 不行 | 網頁上的 `blob:`、`data:` 下載，和沒走本機代理的插件的 POST 表單下載（使用 WKDownload） |
| `builtin/libtorrent` | 不行 | BitTorrent：磁力連結、.torrent 檔 |
| 插件的引擎（id 是插件 id） | 等傳輸時可以 | 插件自己下載或產生的檔案，例如 Gopeed 擴充合併好的影音（見下面「插件的引擎」） |

libtorrent 和插件的引擎在 App 進背景時會停下來，把項目標成「已暫停・需要前景」；回到前景時自動接著做。
這些引擎實作 `ForegroundOnlyEngine`，由任務協調器在 App 進出前景時通知。插件的引擎只在跑 JS 時算前景工作
（`needsForeground`），正在等委託傳輸的任務在背景照常下載。

### 任務協調器（`TaskCoordinator`，DMCore）

- App 的新增、暫停、繼續、刪除都經過它；它把動作交給任務記錄的那個引擎。
- 群組：加入時每個任務交給自己的引擎；全部暫停、全部繼續、移除群組是對裡面每個任務做。
  群組資料夾不重複的名字也是加入時由它決定。移除群組的最後一個任務，等於移除整個群組。
- 內建引擎在 App 啟動時註冊，插件的引擎隨插件安裝、啟用註冊（`register(_:declaration:)`），移除、停用時拿掉（`unregister`）。
  任務記的內建引擎沒人註冊時（例如更新的版本存的任務），交給 `builtin/http`；插件的引擎沒有替代，任務停在「需要處理」。
  刪除沒有引擎的任務就只刪紀錄。
- App 進背景、回前景時，通知每個 `ForegroundOnlyEngine`。每次都通知，包括啟動後的第一次「回前景」：
  libtorrent 靠它接著做重開前中斷的項目；插件的引擎則在註冊時由 `restartRunning` 接回。
- 進度由內建引擎直接寫進 `TaskStore`，或由引擎經過契約回報（下面），`TaskStore` 就是列表讀的進度快取。
- **排隊**：同時下載的任務數有上限（設定 → 下載 → 同時下載數，預設 5，可以選「不限」）。超過的任務記下排隊的時間
  （`DownloadTask.queuedAt`），顯示「排隊中」，不交給引擎。前面的任務完成、暫停、失敗、變成做種中或被移除時，
  照排隊的先後開始下一個。佔名額的是已經開始、還在「排隊中」或「下載中」的任務；做種中、需要前景、需要處理的都不算。
  - 暫停排隊中的任務不用經過引擎：直接變成「已暫停」。繼續一個任務也要排隊。
  - App 在背景時，只能前景執行的引擎（libtorrent、插件的引擎）的任務繼續排隊，回前景才開始。
  - 排隊的狀態存在任務檔裡，App 重開後照樣排隊。
  - 回前景時，只能前景執行的引擎自己接回被中斷的任務，這時不看上限。

### 描述檔（`TaskDescriptor`，DMCore）

每個任務有一份描述檔（規劃文件第 3 節）：用哪個引擎、原本的輸入、建議的名稱、請求，以及 `cookies`、`options`、`settings`、`payload`。
- 解析器建立的任務在 `TaskBatch.from` 時就有描述檔；請求來自解析結果，`input` 是使用者給的網址。
- 0.4 以前存的任務沒有描述檔，用到時由檔案的請求組出一份（`effectiveDescriptor`）。
- 請求可以是網址加標頭，或是網頁區的請求代號 `{ "ref": … }`。代號要等階段 6 的本機代理才有，現在交給委託傳輸會回錯誤。
- 插件寫的描述檔可以只寫網址，其餘欄位有預設值。`JSONValue` 多了陣列和物件，給 `options`、`payload`、引擎存的狀態用。

### 引擎契約（`EngineContract.swift`，DMCore）

協調器用規劃文件第 5 節的訊息和引擎溝通：

| 方向 | 訊息 | 程式 |
|---|---|---|
| app → 引擎 | `start` | `start(EngineStart)`：描述檔、引擎上次存的狀態、委託傳輸的現況、任務資料夾 |
| | `update` | `update(_:_:)`：改過的任務選項，或換過的描述檔（協調器都存進描述檔，引擎沒在跑時下次 `start` 一起給） |
| | `stop` | `stop(_:reason:deadline:)`：原因是暫停、進背景或移除（帶要不要刪檔），期限預設 5 秒 |
| | 傳輸事件 | `transferEvent(_:_:)` |
| 引擎 → app | `progress`、`files`、`state`、`save`、`transfer` | `EngineHost`，由協調器實作 |

- 內建引擎（URLSession、WebKit、libtorrent）還是原本的 `start`、`pause`、`cancel`，由 `DownloadEngine` 的預設實作把訊息轉過去，行為不變。
- **任務資料夾**：引擎只能寫這裡。資料夾任務是它自己的資料夾（在群組資料夾裡面）；檔案、未知型和還沒取名的資料夾任務是
  `Staging/tasks/<任務 id>/` 這個工作資料夾，引擎回報完成時，協調器把回報過的檔案照一般規則（群組資料夾、重名加編號）
  搬到下載資料夾，再刪掉工作資料夾。
- **插件的程式不可信，app 自己也不能被它帶出去**（2026-12-23）：
  - 以前 Wasm 和 Linux 引擎可以在任務資料夾裡建符號連結，app 再照路徑寫入（委託傳輸）或搬檔案時會走到外面，
    能改掉或拿走別的插件的資料。現在兩種環境都不能在 app 的資料夾裡建連結（EPERM），啟動前也清掉舊的。
  - app 照引擎給的路徑寫、讀、搬之前，`EngineFolder` 再檢查一次：任何一層是符號連結就拒絕。
- `files` 回報的路徑對到任務的檔案；沒有的就新增一個檔案。`state` 的「需要使用者處理」對到新的任務狀態「需要處理」，附上說明。
- `progress` 裡位元組以外的部分（速度、階段、`taskInfo` 的值）放在 `TaskStore.liveProgress`，不存檔。

### 委託傳輸（`Transfers.swift`，DMCore；`BackgroundTransferService`，DMApple）

引擎請 app 把一個請求抓進任務資料夾裡的一個檔案（規劃文件第 5 節）。
- 協調器檢查路徑：不能是絕對路徑、不能有 `..`，最後一定落在任務資料夾裡。
- 每筆傳輸記在 `Application Support/Indium/transfers.json`（`TransferLedger`）：任務、請求、檔案、進度、結果。引擎下次 `start` 時拿到這份現況，
  所以 app 在傳輸途中被結束，引擎也知道哪些已經完成。任務完成或移除時，它的傳輸紀錄一起清掉。
- iOS 上由獨立的背景 URLSession（`<bundle id>.transfers`）抓，App 不在前景也會繼續；系統為了它重新叫醒 App 時，App delegate 把完成的回呼交給它。
  上次執行中、這次 session 裡已經沒有的傳輸，啟動時從續傳資料接著抓。
- 其他平台和測試用 `HTTPTransferService`（任何 `HTTPTransport`，只在前景），續傳的做法和 `HTTPDownloadEngine` 相同。
- 檔案的最後位置在完成時才算：App 的容器路徑可能在兩次啟動之間改變，所以不信存下來的絕對路徑，改由協調器從任務和檔案名稱算。
- 插件的引擎用它（Gopeed 擴充 `onStart` 改好的請求、`indium.transfer`）；HLS / DASH 引擎（階段 6）也會用。

### 背景許可和即時動態（iOS 26 起；`BackgroundPermitService`、`LiveActivityService`）

- **背景許可**：iOS 26 的 `BGContinuedProcessingTask`。使用者開始只能前景執行的任務（BT、插件的引擎跑 JS 時）時，協調器向 `BackgroundPermitProvider` 要一個；
  BT 是 libtorrent 自己加入的，加入後由 `TaskCoordinator.adopt` 接手（同時套用排隊）。App 回到前景、還有這類任務在下載時也會要。
  - 有許可時，App 進背景不通知 `ForegroundOnlyEngine`，引擎照常跑；系統顯示進度（每秒更新，標題是任務名稱或任務數和已下載量），使用者可以從那裡取消。
  - 這類任務都完成、暫停或只剩做種時，許可結束。許可結束時 App 若在背景，引擎照沒有許可時的做法停下（「已暫停・需要前景」）。
  - 識別碼是 `<bundle id>.continued`，寫在 Info.plist 的 `BGTaskSchedulerPermittedIdentifiers`，App 啟動時註冊。
  - iOS 17、18 沒有這個 API，iOS 模擬器也不支援（送出時回「BGTaskScheduler is not available on this platform」），這時和以前一樣，進背景就暫停。
- **即時動態**（Live Activity，`Widgets/` 的 WidgetKit extension，每個 app target 各嵌一份）：鎖定畫面和動態島顯示下載中、排隊中的任務數、
  最新的任務名稱、合計的進度和大小，以及有幾個需要 App 執行中。App 每秒從 `TaskStore` 更新；沒有任務在跑時結束，4 秒後消失。
  只能在 App 在前景時開始。設定 → 下載 → 即時動態可以關掉。App 被暫停時（只剩 URLSession 在背景下載）不會更新，下次被叫醒時才更新。

### 選引擎（`EngineSelector`，DMCore）

每個內建引擎有一份宣告（`EngineDeclaration`）：吃哪些網址（scheme，可以再限定副檔名）、能不能背景、能不能續傳、能不能送請求內容。

| 寫法 | 行為 |
|---|---|
| `auto` | 選最好的一個 |
| 引擎名稱 | 用它；它吃不下就回錯誤，不換別的。舊名字也認 |
| `ask` | 列出所有吃得下的，給使用者選（新建任務視窗的「引擎」清單用 `candidates`） |

- 一個任務裡的每個請求都要吃得下，引擎才算候選。解析結果的每個檔案各自是一個任務，各自選。
- 排序：比對得比較具體的優先（有限定副檔名的規則勝過只看 scheme 的），再來是能背景的，最後照宣告的順序。
  所以 `.torrent` 連結交給 libtorrent，不會被背景 URLSession 當成檔案存下來。
- `builtin/webkit` 是受限的引擎：只接網頁裡已經開始的下載，`auto` 和 `ask` 都不會選它，也不能用名稱指定。
- 沒註冊的引擎（libtorrent 起不來時）不會被選到。這時磁力連結會告訴使用者 BitTorrent 引擎無法啟動。
- 沒有引擎吃得下（例如 `ftp:`）就回「沒有引擎能下載這個網址」。以前這種網址會變成一個馬上失敗的 URLSession 任務。

`builtin/webkit` 例外：它不能暫停、不能續傳。按暫停、下載中斷、App 重開，項目都會標成失敗，要回到網頁重新下載。

插件解析出來的檔案，用插件指定的引擎（見下面「插件的引擎」）；沒指定的用上面的規則：磁力連結和 `.torrent` 各自成為
BitTorrent 任務，其餘每個檔案一個任務，選 URLSession。

- 插件的引擎只吃 http、https、`blob:`，而且只接「用名稱指定」的任務（`EngineDeclaration.namedOnly`），所以 `auto` 和
  `ask` 不會把一般連結交給它。插件另外宣告了 `engine.accepts.urls` 的話，相符的網址 `auto` 也會選它（網址規則勝過副檔名和 scheme）。
- 沒有指定引擎的 `blob:` 網址沒有引擎吃得下：它只有產生它的插件能讀。
- 以前 Gopeed 的 `onStart` 在 URLSession 那邊跑、產生 blob 再把任務轉交給「插件串流引擎」，這個特例和插件串流引擎都拿掉了。
- 插件的引擎被移除或停用時，它的任務停在「需要處理」，說明「…已移除或停用」，不會改用 URLSession 下載。

URLSession 引擎的細節：

- 每個 entry 對應一個 `URLSessionDownloadTask`。用 `taskDescription` 記錄它屬於哪個任務、哪個 entry。
  以 entry 為準：更新前開始的下載記的可能是轉換前的任務 id，回報時改找現在擁有這個 entry 的任務（`TaskStore.taskID(holding:hint:)`），暫停和取消也照 entry 比對。
- 暫停時把 resume data 寫到 `ResumeData/`。
- App 重新啟動時，只會接回啟動當下標記為「下載中」、但 URLSession 已經沒在跑的 entry。這樣不會跟使用者剛按下的新下載搶著執行。
- 使用者從 App 切換器把 App 滑掉時，系統會交回 resume data，這時把任務改成「已暫停」。
  其他錯誤若帶有 resume data 也會存下來，但項目記為失敗。
- 伺服器回 HTTP 4xx/5xx 時記為失敗，不會把錯誤頁面當成檔案存下來。

非 Apple 平台的 HTTP 引擎（`HTTPDownloadEngine`，DMCore）：

- 走 HTTP 用戶端接口；Android、Windows、Linux 上底下是 libcurl。iOS app 照用 URLSession 引擎，還沒用到它。
- 引擎 id 和 iOS 上一樣是 `builtin/http`；錯誤訊息和 URLSession 引擎一樣。`blob:` 網址直接失敗（「這個檔案要由插件產生…」）。
- 每個 entry 先寫到 `Staging/<entry>.part`，完成後搬到下載的位置。最多跟隨 16 次轉址。
- 續傳：伺服器給了強 ETag 或 Last-Modified，就記在 `ResumeData/<entry>`；下次開始時帶 `Range` 和 `If-Range` 接著下載。
  檔案變了或伺服器不支援，會回整個檔案，這時從頭寫。`416` 或 `Content-Range` 對不上，也從頭再下載一次。
- 每個主機同時最多 4 個下載，其他的排隊（狀態已經是「下載中」）。
- 程序結束時還在「下載中」的 entry，下次啟動會重新開始，有暫存檔就續傳。
- 進度每秒最多更新 5 次；資料停住時也會補上最後的進度。
- 錯誤訊息每個平台一樣：`HTTP 404`、「連不上伺服器」、「連線逾時」、「安全連線失敗」，後面括號是底層的細節。

### HTTP 用戶端接口（`HTTPTransport`）

插件的 `fetch`（`HTTPFetch`）、媒體下載（`MediaWorkspace`）、委託傳輸（Linux 上的 `HTTPTransferService`）、市場用戶端（`MarketClient`）都經過它，不直接用 URLSession。

- `send(HTTPRequest) async throws -> HTTPResponse`：拿到狀態碼和標頭就回來，內容（`HTTPBody`）逐段讀，可以中途取消。
  讀取的 Task 被取消，或內容沒讀完就丟掉，傳輸也會停。
- 不自動跟隨轉址、不用 cookie 罐、不用快取。轉址由 `send(_:followingRedirects:check:)` 處理：
  依 Fetch 標準的規則（303 和 POST 的 301/302 改成 GET；換來源時拿掉 Authorization），每一跳都先呼叫 `check`，插件的網路權限在這裡檢查。
- `timeout` 是閒置逾時：連線，或連續這麼久沒有收到資料。
- 錯誤分成連不上、逾時、憑證、太大、轉址太多、回應無效幾類（`HTTPTransportError.Kind`）。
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
- **做種**：下載完自動做種（任務狀態「做種中」），可以「停止做種」或之後「繼續做種」。
- **前景限定**：進背景時存好 resume data、暫停整個 session；回前景時繼續，並馬上重新向 tracker、DHT、LSD 要 peer。
  - libtorrent 預設斷線的 peer 要 60 秒後才重試，這裡改成 3 秒，因為 iOS 每次進背景都會斷線。
- **加密**：OpenSSL 3.5 一起編進去，libtorrent 自己開 socket、自己做 TLS，所以支援 HTTPS tracker 和 HTTPS web seed。
  - 憑證鏈和主機名稱都會檢查。信任的 CA 是內附的 Mozilla 根憑證清單（iOS 沒有給 OpenSSL 用的系統憑證檔），透過 `SSL_CERT_FILE` 交給 OpenSSL。
  - 協定加密（MSE/PE）用 libtorrent 內建的實作。
  - SSL 種子要使用者有對應的憑證，還沒有介面。
- **加入方式**：`magnet:` 連結（App 註冊了這個 scheme，打開新建任務視窗）、用 App 打開 .torrent 檔（打開新建任務視窗，列出內容）、
  新建任務視窗貼上磁力連結或 .torrent 網址、內建瀏覽器裡點磁力連結。
- **先選檔案**（`add(..., selectFiles: true)`）：種子加進 session 時所有檔案的優先度是 0、任務暫停，`engineState` 記
  `bt.selectFiles`，任務狀態是「需要處理」（「選擇要下載的檔案」）。
  - `selectFiles(id, indices:)` 把選的檔案設成優先度 4、其餘 0，任務只留下選的檔案，然後開始下載並存 resume data。
    索引是 libtorrent 的檔案索引（`TorrentEngine.fileIndex(of:)`）。
  - 磁力連結還沒拿到檔案清單時也一樣：拿到後全部設成 0 再暫停，等使用者選。App 重開後照樣等著。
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
  - 做種：任務選了就照任務的，否則照設定。全域關掉做種時，做種中的任務停止做種。使用者按「開始做種」的任務
    不受設定和分享率上限影響，直到再停止。停止做種後馬上再開始，也會把還沒離開 session 的種子留下來。
  - App Store 版不列出這個插件（`PluginRegistry(excludedBuiltins:)`）。內建插件沒有「啟用」開關。
  - LSD、UPnP 不列出：iOS 上要多播的 entitlement，app 沒有。

### MSE 錄製（`RecordingEngine`，`builtin/recorder`；2026-12-23）

給自己拼分段播放、代理又認不出清單的網站。使用者定的：「這一頁的媒體」面板有開關；打開後網頁一創建 MSE 物件就先問要不要建立任務，
取消照原本的方式播，建立的話這個網頁原樣移進任務。

- 網頁裡的腳本 `App/Browser/MediaSourceScript.js`（網頁自己的 world、文件開始時、所有 frame，開關開著才注入）把
  `ManagedMediaSource`／`MediaSource` 換成我們的物件。使用者回答前它不發 `sourceopen`，所以什麼都不會播。
  - **取消**：物件背後接上真的，之後全部轉過去；同一個網址不再問。
  - **建立任務**：資料不進真的 MSE。我們的 `SourceBuffer` 只讀 `moov`、`moof` 裡的時間來回答 `buffered`，位元組原樣交給 app。
    `<video>` 也要跟著模擬（`currentTime`、`buffered`、`readyState`、`paused`、事件等），因為播放器看它決定下一段抓什麼。
  - **時鐘**是我們的，不必照 1 倍速：緩衝保持在播放器平常的八成以上（太低它會降畫質），播放器閒著不抓時才放掉更多。
  - 播到最後，還沒抓過的部分（網站從上次看到的地方開始）倒回去補；10 秒沒有東西進來就放棄那一段。
  - 只答應 MP4（`isTypeSupported`、`decodingInfo`），不讓網頁在 Worker 裡開 MSE。任務的網頁以為自己一直在畫面上。
- `MediaSourceHook`（一個瀏覽器一個，名稱是隨機的）把訊息分給每個網頁的 `MediaSourceRecorder`；分段經 `MediaRecordingWriter`（DMCore）
  照原樣寫進 `Staging/recordings/<代號>/<第幾個來源>/`，加一份記錄（時間位移、視窗、`abort`）。只會往後加，所以 app 被關掉後資料還在。
- `RecordedMovie`（DMCore，純 Swift）把它拼成一般的 MP4，不重新編碼：後來的分段取代重疊的部分，換畫質時一軌多個格式，
  兩軌都沒有的空洞收掉。每個媒體來源一個檔案，最長的用任務的名字（廣告是另一個檔案）；不到 1 秒的不要。
- 類型是「未知」：只錄到一支是檔案任務，兩支以上（前面有廣告）是同名的資料夾任務，最長的那支用影片的名字。
- 任務（`RecordingSession`）拿著網頁本身，沒人看時放在視窗最底層。播完 4 秒後沒有別的來源就存檔；直播要自己按結束。
  假物件的事件一律排到網頁目前的呼叫之後才發（跟瀏覽器一樣），否則網頁在 `endOfStream()` 之後才掛的 `ended` 監聽會漏掉。
  不能續傳：app 被關掉、網頁的程序死掉後，只能把收到的部分存成影片。有 DRM（`encv`、`enca`）就失敗並說明。
- 背景：沒有東西在播，所以 WebKit 沒有影片可以暫停；app 本身要靠 iOS 26 的持續處理任務（`BackgroundPermitService`），沒有就停在
  「需要前景」。**不用無聲音訊**（使用者定，2026-12-23）。iPhone 上的背景行為還沒實測；模擬器沒有持續處理任務，也不會真的凍結 app。
- 總大小是可選的（`TaskEntry.expectedBytes`）：直播、伺服器沒給長度的檔案都沒有。這時只顯示已收到和速度，不畫進度條、不算剩餘時間
  （一條空的進度條看起來像 0%）。持續處理任務的進度條例外：系統規定要有進度，沒有進展的會優先被結束，所以
  `TaskTotals.systemProgress` 把未知的部分當成「永遠還有 1 GB」，條會動但不會滿。
- 測試：`MediaRecordingTests`（真的 H.264、AAC，逐格核對）、`MediaSourceScriptTests`（真的 WebKit 頁面）。

### HLS／DASH（`StreamEngine`，DMCore；`AppleStreamTools`、`TransportStreamRemuxer`，DMApple）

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
    `SegmentTimeline` 含 `r`）、`SegmentList`、只有 `BaseURL` 的單一檔案；`BaseURL` 從 MPD 一路繼承下來。選最高畫質的影像和一個音訊。
  - 不做的，任務失敗並說明：直播（HLS 沒有 `#EXT-X-ENDLIST`、DASH `type="dynamic"`）、`AES-128` 以外的加密（SAMPLE-AES、DRM）。
- 下載：每個清單、金鑰、分段都是一個委託傳輸，放在任務工作資料夾的 `stream-parts/`。同時最多 4 個，金鑰先抓。
  一個檔案失敗重試 3 次，還是不行時任務失敗：「下載失敗（檔名）：原因」，已經下載的留著，繼續時接著做。
- 進度存在任務的 `engineState`（`StreamEngine.Plan`：階段、清單、軌、已完成的檔案和大小），重開 app 從這裡接著做；完成後清掉。
- 合併（背景執行緒）：每一軌照順序接起來，需要時解密。MPEG-TS 的軌重新封裝成 MP4（`TransportStreamRemuxer`：自己解
  PAT／PMT／PES，H.264、HEVC、AAC，用 AVAssetWriter 直接寫入，不重新編碼）；影像和音訊分開的再用 `MediaMerger` 合成一個檔；
  單一 fMP4 軌直接放好。完成後刪掉 `stream-parts/`。
- 檔名：描述檔的名稱去掉 `.m3u8`／`.mpd` 加上 `.mp4`；名稱太一般（`index`、`playlist`、`master` 等）時用網站名稱。
- 進度文字：「讀取播放清單」、「分段 x/y」、「合併中」；大小在收到 3 個分段後估算。
- 刪除任務：停掉傳輸，刪掉工作資料夾和任務記錄（選了刪檔案時也刪成品）。
- 解密、轉檔、合併由平台提供（`StreamMediaTools`）：iOS 是 `AppleStreamTools`（CommonCrypto 的 AES-128-CBC、上面的重新封裝、
  `MediaMerger`）。沒有工具的平台只做不用解密、不用轉檔的（例如單軌 fMP4、DASH 單一檔案）。
- 驗證（2026-12-20）：DMCore 的 `StreamTests`（清單解析，引擎用假的工具跑加密 TS、主清單加獨立音軌、DASH、失敗、直播）；
  DMApple 的 `StreamToolsTests`（ffmpeg 做的加密 H.264＋AAC 和 HEVC＋AAC 片段，輸出用 AVFoundation 讀、每一幀都能解碼）；
  模擬器上從嗅探到的 `.m3u8` 下載成 MP4（ffprobe：H.264 160x120 75 幀、AAC 立體聲、3.04 秒，`ffmpeg -f null` 解碼沒有錯誤）。

### 插件的引擎（`GopeedEngine`、`ScriptEngine`、`DaemonEngine`，DMRuntime；`WasmEngine`，DMWasm）

有引擎區的任務插件和守護進程型插件，每個啟用的插件註冊一個引擎，id 就是插件 id（`PluginService.syncEngines`）。安裝、移除、
啟用、停用插件時重新同步；新註冊的引擎接回上次還在下載的任務（`TaskCoordinator.restartRunning`）。

- **Gopeed 轉換的擴充**：`GopeedEngine`。一個檔案一個任務：

  | 時間點 | Gopeed 事件 | 之後 |
  |---|---|---|
  | 開始或繼續 | `onStart` | 改好的請求交給委託傳輸；`blob:` 網址由建立它的 runtime 產生，直接存進任務資料夾 |
  | 傳輸失敗 | `onError` | 擴充呼叫 `ctx.task.continue()` 就用改過的請求再委託一次（blob 從 `onStart` 重來）；最多連續 5 次 |
  | 存好之後 | `onDone` | 任務完成 |

  哪些擴充的事件會跑，和 Gopeed 一樣看 manifest 的 `match.urls`（比對原始網址）或 `match.labels`（比對請求的 label）；
  轉換時只留下這個擴充自己的腳本，所以只會跑它自己的。
- **為 Indium 寫的插件**：`ScriptEngine`，每個任務一個 QuickJS runtime，跑引擎區的 `entry`（API 見下面「插件的 JS API」）。
  引擎區 `env: "wasm"` 的是 `WasmEngine`，每個任務一個 WASM 模組（見下面「WASM 環境」）。
- **守護進程型**：`DaemonEngine`，整個插件一個 QuickJS runtime（見下面「守護進程型插件」）。
- `ScriptEngine` 和 `DaemonEngine` 的回報（`indium.progress` 等）和 `indium.fs` 是同一份程式（`EngineOps`）：
  引擎區的 runtime 只服務一個任務；守護進程的每個呼叫帶任務代號。
- `start` 多帶 `files`：任務的每個檔案（`name`、`path`、`size`），引擎照它把檔案寫在任務資料夾的 `path/name`。
- 引擎回報的檔案都不是任務新增時那一個（例如壓縮檔解開成別的檔案），第一個就頂替它（同一個項目改名），
  之後的再加新項目。只有一個檔案的任務才用檔名當任務名稱。
- **前景**：JS 只在前景跑。正在等委託傳輸的任務不算「只能前景的工作」，進背景時 runtime 結束、傳輸照常進行，
  完成或失敗時 app 被叫醒再開 runtime 處理。還在跑 JS 的任務標成「已暫停・需要前景」，iOS 26 起先試背景許可。
- 任務的進度、狀態、要記住的資料（`save`，重開後從 `savedState` 接著做）都照引擎契約回報。

## 插件

插件格式第二版（`plugin.json`，`PluginManifest`，DMCore），照規劃文件第 4 節：

| 欄位 | 說明 | 目前 |
|---|---|---|
| `type` | `task`（任務型）、`daemon`（守護進程型）或 `script`（附加腳本型，見下面「使用者腳本和附加腳本」） | ✅（守護進程型只有 `js`） |
| `accepts` | 吃哪些輸入：網址規則、副檔名、scheme | ✅ |
| `operation` | 操作區：操作邏輯（`entry`，`onResolve`）和介面網頁（`pages`） | ✅ |
| `engine` | 引擎區：`env: "js"`、`env: "wasm"`，或 `modules: ["gopeed"]`（轉換的 Gopeed 擴充） | ✅ |
| `runtime` | 守護進程型的執行環境：`env`、`entry`、`pages`、`permissions`；`linux` 另有 `image`、`overlay`、`init`、`args`、`port`、`ui` | `js` ✅；`linux` ✅ |
| `settings`、`newTask`、`taskOptions`、`taskInfo` | 宣告的欄位（見下面「宣告的欄位」） | settings、taskOptions ✅ |
| `accounts` | 登入的網站（登入頁、判斷登入完成的 cookie），見下面「登入」 | ✅ |
| `operation.browser` | App 畫的瀏覽器（分頁、網址列、插件的工具列按鈕），見下面「插件的瀏覽器」 | ✅ |
| `operation.scripts` | 注入瀏覽器網頁的 JS（match pattern、`includes`／`excludes`／`excludeMatches`、`requires`、`runAt`、`frames`） | ✅ |
| `operation.pages` | 插件的畫面，第一個是主畫面：`entry` 是插件包裡的 HTML，`url` 是一個網站（外網 WebView，見「插件的瀏覽器」）。兩個只能寫一個；寫 `url` 的不能同時有 `browser` | ✅ |
| `operation.browser.attach` | 開放哪些附加腳本跑在這個瀏覽器：`auto`（自動載入）、`manual`（勾選後載入），值是 `"*"` 或插件 ID、`<市場>/*` 的清單 | ✅ |

- 每一區有自己的權限（`AreaPermissions`）。
- 插件可以停用（插件設定頁的「啟用」）：不解析連結，引擎也拿掉。

### 宣告的欄位與標準設定頁

- 欄位類型：`string`、`number`、`boolean`、`select`（`string` 有 `options` 也算）、`secret`、`account`、`action`。
- 插件清單的設定按鈕打開 app 的標準設定頁（`PluginSettingsView`）：啟用開關、`settings` 的欄位、
  不支援的功能（轉換時記下的）、各區的權限、版本和作者、插件的紀錄。
- `secret` 的值存在 Keychain（`KeychainSecrets`，`AfterFirstUnlockThisDeviceOnly`），不寫進設定檔；移除插件時一起刪掉。
- `required` 的欄位沒填，插件清單顯示「需要設定」（缺的是 `account` 時顯示「需要登入」）。
- 任務詳細頁顯示正在跑這個任務的引擎宣告的 `taskOptions`。改了就以 `update` 送給引擎，也存進描述檔的 `options`，
  引擎沒在跑時下次 `start` 一起給。`action` 欄位是按鈕，送出 `true`。
- `account` 欄位是「登入」一列，登入後變成「已登入」和選單（重新登入、登出）。插件宣告了帳號但沒有 `account` 欄位時，設定頁另外列一區「登入」。
- 插件的紀錄：擴充的 `gopeed.logger`、`indium.log` 和引擎錯誤，每個插件留最近 300 行（`PluginState/<插件>/log.txt`）。

### 登入

- **登入視窗**（`App/Accounts/LoginView.swift`）：app 畫的網址列和鎖頭，裡面是真的網站，用插件自己的網站資料。
  宣告的 `doneWhenCookie` 出現或換了值就自己關掉；沒宣告時由使用者按「完成」。視窗裡不跑插件的腳本。
- **什麼時候打開**：設定頁按「登入」；新建任務時操作邏輯回 `indium.needsLogin(...)`，開完自動重試；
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
- **整個插件一個操作邏輯**：第一個請求時啟動，之後的請求都由同一個 runtime 回答（狀態留著），閒置 2 分鐘停掉。
  插件停用、移除或更新時也停掉（`PluginService.syncEngines`）。解析新建任務的一行仍然各開一個 runtime。
- 一個請求最久 15 分鐘（`tasks.create` 要等使用者）；JS 每段執行仍然是 60 秒上限。
- 還沒做：串流回應和 server-sent events（現在整個回應一次交回）。

### 提出任務（`indium.tasks`）

| 呼叫 | 權限 | 說明 |
|---|---|---|
| `indium.tasks.create({ name?, files, folder?, engine?, origin?, request? })` | `operation.permissions.tasks` | 建立任務的唯一入口。打開新建任務視窗，使用者可以改、可以取消（回 `null`）。`files` 和 `onResolve` 回的格式一樣，也可以只寫網址或 `{ ref }`。一個任務：`folder` 沒寫時，多個檔案是資料夾、一個檔案是檔案。`engine` 寫 `self` 或引擎 ID；沒寫由 app 選，單檔時使用者可以換。回 `{ id, managed }`；守護進程的資料夾任務會拿到能用的 handle（`managed: true`）。App 在背景時回錯誤 |
| `indium.tasks.handle(id)` | 同上 | runtime 重新啟動後拿回 handle；不歸這個插件管時回 `null` |
| `handle.add(files)`、`info()`、`pause()`、`resume()` | 同上 | 加檔案（只有資料夾任務；App 在背景也行，因為不是新任務）、讀狀態和檔案、暫停、繼續（要前景）。不能改名、搬位置、刪檔、刪任務 |
| `indium.tasks.onAnswer((request, handle) => …)` | 同上 | `create` 的視窗開著時 runtime 被結束（例如 App 進背景），使用者的回答在下一次啟動時交回；`request` 是 `create` 時給的名字。只在記憶體裡，App 結束就沒了（任務還在 `tasks` 裡） |
| `indium.tasks.mine()` | 同上 | 這個插件建立或解析的任務、跑在它引擎上的任務，和列表看到的一樣（檔案各自選引擎的資料夾任務算一個，引擎不同時 `engine` 是 `mixed`）：`id`、`title`、`state`、`received`、`expected`、`engine` |

- 插件交來的單一檔案，視窗的「自動」只用內建引擎，不會再轉給別的插件解析（瀏覽器交來的下載也是）。
- `{ ref }`：`download` 事件或嗅探給的代號，app 換成自己留著的請求。
- 守護進程的資料夾任務只用一個引擎（之後加的檔案也走它）；其他插件的，每個檔案各自選引擎。
- 等使用者回答的時間不算閒置（`OperationLogicHost.waitForUser`）：插件的 runtime 不會因為閒置被結束。
- handle 的判斷在 `PluginTaskHandles`（DMRuntime）：守護進程型、插件開著、任務的 `managedBy` 是它。任務詳細頁顯示
  「由「X」管理」和「收回管理權」；停用或解除安裝插件時一起收回（`TaskCoordinator.releaseHandles`）；任務刪掉就沒了。
- `indium.on('task', (e) => …)`（2026-12-22）：這個插件的任務（`mine()` 列的，加上它有 handle 的）換狀態或被刪掉（`state: "removed"`）時收到
  `{ task }`，欄位和 `mine()` 一樣。進度不送，要的話問 `mine()`。只送給正在跑的 runtime，不為了它啟動，也不延長閒置時間
  （`PluginTaskEvents`、`OperationLogicHost.notify`）。Linux 的守護進程沒有。

### 新建任務視窗（`NewTaskView`、`NewTask.swift`，App）

- 文字框一行一個連結（http、https、`magnet:?`）；不是連結的行標紅，「下載」按不下去。`PasteButton` 把剪貼簿接在後面。
- 「引擎」（`NewTaskEngine`）：
  - `auto`：每一行各自選（`plan(url, engine: .auto)`）：先 `PluginOperations.resolve`，沒有結果時磁力連結和 .torrent
    交給 BitTorrent，其他用 `EngineSelector` 的 `auto`。和以前貼上連結的行為一樣（`addURL` 就是它）。
  - `plugin(id)`：只交給這個插件（`resolve(_:options:using:)`）。它沒有操作邏輯、只有引擎時，這一行就是交給它引擎的一個檔案。
  - `builtin(id)`：用這個內建引擎直接下載這一行。
  - 清單（`engineChoices`）：`PluginOperations.accepting(url)` 和 `EngineSelector.candidates` 對每一行取交集，只列出吃得下每一行的。
- 選了插件時顯示它的 `newTask` 欄位；送出的值是使用者改過的，其餘用欄位的預設值。這些值傳給 `onResolve` 的
  `options`，插件沒給檔案自己的 `options` 時也放進每個檔案的描述檔。
- 「預覽」（`LinePlan`）：
  - 插件解析的結果列出檔案，可以取消勾選；加入時只加勾選的（`addResolved(_:keep:)`）。
  - 種子：先用「先選檔案」加進 BitTorrent 引擎，拿到檔案清單後列出來。按「下載」時把勾選的交給 `selectFiles`；
    還沒拿到清單就按下載，任務留在「需要處理」，在任務詳細頁選（`TorrentSection` 的「選擇要下載的檔案」）。
    預覽用的種子沒被下載（取消、改了那一行或換了引擎）就刪掉。
  - 直接下載的行顯示檔名和引擎。
- 「下載」一行一行加入；失敗的行留在視窗，附上錯誤，成功的行拿掉。
- 打開方式：下載列表的「+」、`indium://add?url=…`（可以有多個 `url=`，一個一行）、從別的 App 打開的 `magnet:`。
  後兩者只把連結填進視窗（`AppModel.newTask`），由使用者按下載。用 App 打開 .torrent 檔也是（2026-12-22）：內容先讀進 `AppModel.openedTorrents`，視窗顯示檔名並自動列出檔案。
- 所有建立任務的路都經過這個視窗（2026-12-22，architecture-next 第 7 節「新任務一律經過使用者」）：插件的
  `tasks.create`，網頁下載（代理接手前先問、長按「下載連結」、`<a download>`、WebKit 存的 blob／data），
  `GM_download`。等視窗回答的地方用 `AppModel.askNewTask`（回新加的任務 ID）。沒有不經過視窗的路。
  App 在背景時建立任務直接回錯誤（`AppModel.requireForeground`，看 `scenePhase`），更新已有的任務不受影響。
- 固定欄位：「任務名稱」（預設檔名）、「檔名」或「資料夾名稱」、「下載位置」（`DocumentsFolderPicker`：Documents 底下的資料夾，
  可以新增；註腳寫出在「檔案」App 裡的位置）。
  - **任務的資料夾不能選**（2026-12-22，`OwnedFolders`）：資料夾任務的資料夾和它裡面的都不行，因為刪除那個任務和檔案時整個資料夾會刪掉。
    選擇器把它們顯示成灰色，寫出是哪個任務的；按「下載」時再檢查一次（`TaskCoordinator.checkFolder`）；改路徑（`edit`）也檢查。
    沒問使用者就加進來的，協調器改放最上層。任務移除之後，留下的資料夾就能選。
  - **記住上次的資料夾**（2026-12-22，`AppModel.lastDirectory`）：每個引擎各記一個，「自動」用它將會選的那個引擎。資料夾不見了、或變成任務的，就回到最上層。
- 引擎的欄位：`PluginField.advanced` 的欄位收在「顯示詳細資料」裡（必填又沒值的不收）。HTTP 引擎宣告 Cookie 和自訂標頭兩個
  advanced 欄位，套用到請求上（`NewTask.requestFields`），不當成插件的選項。
- 三種開法：一般（一行一個連結）；網頁停住的回應（`HeldResponse`，只有一行，「取消」交回網頁，網頁才做得出來的不能換引擎）；
  插件的提議（`PluginResolution`，引擎由插件選好，列出檔案）。`tasks.create` 的提議是一個資料夾任務，守護進程的會寫「之後由這個插件管理」。

### 操作邏輯的 `resolve`（`PluginOperations`，DMRuntime）

- 新建任務視窗的「自動」：啟用的插件裡 `accepts` 相符、而且有操作邏輯的，依相符程度（網址規則 > 副檔名 > scheme）
  依序跑 `onResolve`，用第一個有結果的。指定了插件時只跑那一個（`using:`）。
  - 前一個失敗或沒有結果就換下一個。插件用 `MessageError` 丟出的錯誤會直接顯示給使用者，不再往下試。
  - 都沒有結果、而且有插件丟了一般錯誤時，顯示第一個錯誤（「「插件名稱」無法解析這個網址：…」），不改成直接下載這個網址。
    Gopeed 這時會交給內建解析，但它的新建任務視窗會先讓使用者看到結果；我們會直接下載，存成一個網頁檔。
    沒有插件認領、或認領的插件沒有結果也沒有錯誤，才直接下載這個網址。
- 結果是檔案清單，每個檔案可以指定引擎（`engine: "self"` 是插件自己的引擎）和 `options`（進描述檔）。
  轉換的 Gopeed 擴充：有 `onStart` / `onError` / `onDone` 腳本會處理的檔案（網址或 label 相符），引擎就是這個擴充自己的，
  其他的照一般規則選（大多是 URLSession，在背景也能下載）。
- **網址規則**和 Gopeed 相同：`<scheme>://<host><path>`，只比對路徑、不含 query，路徑結尾的 `/` 可有可無（`/watch/*` 比對得到 `/watch?v=1`）；`*` 代表任意字元。`*` scheme 只算 http 和 https。`magnet:?xt=…*` 這種規則比對磁力連結。

### Gopeed 擴充的轉換（`GopeedConversion`，DMCore）

- Gopeed 擴充的資料夾裡沒有 `plugin.json`（側載），或市場紀錄寫 `compat: "gopeed@2"`，載入時就轉成第二版的任務型插件：
  - `onResolve` 的網址規則成為 `accepts.urls`；有 `onResolve` 就有操作區，有 `onStart` / `onError` / `onDone` 就有引擎區，
    兩區都用 `gopeed` 模組。
  - 權限：網路來自市場審過的紀錄，沒有紀錄（側載）就是任何網站。腳本裡用到 `webview` 就給「在網頁裡執行程式」，
    引擎區只能開不顯示的頁面；用到 `getCookies` / `setCookie` 就給「讀取登入資料」。
  - 設定沿用 Gopeed 的 `settings[]`；市場紀錄可以把同名欄位改成 `secret`，也可以列出不支援的功能（`unsupported`）。
- 轉換結果快取在 `PluginState/conversions/`，以轉換器版本和檔案大小、修改時間為鍵。不改擴充的任何檔案。
- 相容層提供的 Gopeed API：
  - 全域物件 `gopeed`：events、info、host.env、logger、settings、storage
  - `runtime.webview`：見下面「插件的網頁（runtime.webview）」
  - `MessageError`：插件丟出這個錯誤時，訊息會顯示給使用者
  - 工作事件裡的 `ctx.task.meta.req` 有 `setUrl`、`putLabel`、`putHeader` 等方法，`onError` 另有 `ctx.task.continue()`。
  - `runtime.blob` 和 `runtime.ffmpeg`：見下面「Blob 網址與影音合併」。
- 實測：Gopeed 官方 YouTube 擴充 2.0.1 原檔不改，經轉換後解析、取得 PoToken、下載 SABR 影音串流並合併，
  由它自己的引擎完成（`YouTubeExtensionTests`，預設跳過；iPhone Air 模擬器上也跑過）。
- 市場組織 fork 的五個 Gopeed 擴充（youtube、twitter、pixiv、telegram、baiduwp）原檔不改，從安裝、轉換、解析跑到下載完成，
  選引擎和 app 相同（`GopeedForkTests`，要網路，預設跳過）。twitter、pixiv 的檔案由 URLSession 下載，
  youtube、telegram 由各自的引擎下載。baiduwp 要百度開放平台的帳號，只測沒帳號時會正確報錯。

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
  - App Store 版沒有側載，只走市場（規則 2.5.2）。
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
indium.operation.onResolve(async (input, options) => ({ name, tasks: [{ name, request, engine, options }] }));
indium.operation.onRequest(async (req) => ({ status: 200, body: { ok: true } }));   // 頁面的 /api/…
await indium.tasks.create({ files: ['https://example.com/a.zip'] });   // 使用者取消時是 null
indium.engine.onStart(async (start) => { const id = await indium.transfer({ request, file }); indium.save({ id }); });
indium.engine.onTransfer(async (event) => { if (event.type === 'finished') indium.state('completed'); });
indium.engine.onUpdate(...); indium.engine.onStop(...);
```

- 回報：`indium.progress`、`indium.files`、`indium.state`、`indium.save`；`indium.cancelTransfer(id)`；`indium.setFileName(name)`。
  `start` 帶 `kind`（`file`、`folder`、`unknown`）和 `name`（使用者取的名字，沒有就是 null）。
- `indium.fs` 只能讀寫任務自己的資料夾（守護進程：插件自己的資料夾）：`writeText`、`appendText`、`readText`、
  `writeBase64`、`appendBase64`、`readBase64(path, offset?, length?)`（一段最多 16 MB）、`size`、`exists`、`move`、
  `remove`、`list`。
- `indium.storage`、`indium.settings`、`indium.log`、`MessageError`。
- 守護進程另外有 `indium.daemon.onTasks`、`indium.daemon.onAdd`、`indium.task(id)`（見「守護進程型插件」）。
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
- **橋接**：JS 和 Swift 之間只有兩個原生函式，一個同步、一個非同步。Web API 都是在 JS 前置腳本裡用這兩個函式實作的：
  - fetch、XHR、URL、TextEncoder、計時器、AbortController、Blob、FormData
  - 安全的 `crypto.getRandomValues`
- **`fetch` 的規則**：
  - 每次轉址都重新檢查 `NetworkPolicy`。
  - 不使用 App 的 cookie；需要 cookie 時由插件自己放在 header 裡。
- **Gopeed 相容層**：每個事件都開一個新的 runtime（有 blob 網址的除外，見下一節）。
- **為 Indium 寫的插件**：操作邏輯每次 `resolve` 開一個，引擎每個任務一個，守護進程整個插件一個（`PluginScripts`）。
- **`crypto.subtle.digest`**：SHA-1、SHA-256、SHA-384、SHA-512（CryptoKit；其他平台 swift-crypto）。HMAC、金鑰、加解密還沒有。
- **串流**：前置腳本有最基本的 `ReadableStream`（預設 reader、pull、cancel、async 迭代、`Blob.stream()`）。`fetch` 的 `response.body` 是 `ReadableStream`，但 fetch 會先把整個回應下載完，再一次交出。

### WASM 環境（`env: "wasm"`，`WasmEngine`、`WasmInstance`，DMWasm）

引擎區可以是一個 WASI preview 1 模組（例如 Go 的 `GOOS=wasip1 GOARCH=wasm`），每個任務一個。
直譯器是 WasmKit 0.2.2（MIT）：0.3 以後要 iOS 18／macOS 15，這個專案要支援 iOS 17，所以固定在 0.2.2，
swift-system 也固定在 1.5.x（1.6 以後和 WasmKit 0.2 的 SystemExtras 衝突）。

- **檔案**：任務資料夾掛在 `/task`，只看得到它；`..` 走不出去（WASI 的路徑解析一層一層檢查）。stdin 是空的，
  stdout、stderr 一行一行進插件的紀錄。
- **記憶體**：上限預設 256 MB（`MemoryLimiter`）。WasmKit 的記憶體存取不檢查邊界，`indium` 匯入的每個緩衝區
  都先檢查在不在記憶體裡，不在就讓模組陷入錯誤。
- **`indium` 匯入**（JSON 訊息，鍵照字母排序）：

  | 匯入 | 做什麼 |
  |---|---|
  | `next(buf, cap) -> len` | 等下一則訊息（`start`、`update`、`stop`、`transfer`），寫進緩衝區 |
  | `poll(buf, cap) -> len` | 同上，沒有訊息就回 0，不等 |
  | `call(req, reqLen, buf, cap) -> len` | 一個要求（`progress`、`files`、`state`、`save`、`transfer`、`cancelTransfer`、`setFileName`、`log`），回答寫進緩衝區；錯誤回 `{"error": …}` |
  | `result(buf, cap) -> len` | 上一則太長、放不進緩衝區的訊息或回答：回傳的長度大於 `cap` 時，用更大的緩衝區再拿一次 |

- **委託傳輸**：要 `permissions.transfers`。`transfer` 的回答是傳輸代號；完成或失敗用 `transfer` 訊息送來。
  只在等傳輸的模組會被結束，傳輸完成時用新的 `start`（帶 `transfers`）重新啟動。
- **停止**：`stop` 訊息之後模組要自己結束；過了期限強制結束（`kill`，下一次匯入呼叫就停）。
- **WasmKit 0.2 的坑**：WASI 不會關閉模組開的檔案，執行完由 App 關掉 3–255 號檔案描述元；
  `Store.resourceLimiter` 是 SPI（`@_spi(Fuzzing) import WasmKit`）。
- **範例**：`Samples/indium-plugin-unpack`（下載後解壓縮，Go）。下載 zip、tar、tar.gz、gz，解開後照壓縮檔的資料夾放好；
  擋掉絕對路徑和 `..`，解開超過 8 GB 或 10 萬個檔案就停。Mac 上 release 版 8 MB 的 gzip 約 2.5 秒；模擬器上 3 MB 的 tar.gz 幾秒內完成。

### 守護進程型插件（`type: "daemon"`，`DaemonEngine`，DMRuntime）

整個插件一個 QuickJS runtime（`runtime.env: "js"`）：吃新建任務視窗的輸入、跑這個插件所有的任務、回答自己頁面的 `/api/…`。

```js
indium.daemon.onTasks((tasks) => { /* 啟動後第一件事：[{ task, title, state, descriptor, saved }] */ });
indium.daemon.onAdd(async (input, options) => ({ name, files: [{ name, path, size, request }] }));
indium.engine.onStart((start) => { const t = indium.task(start.task); /* t.progress / files / state / save / transfer / fs */ });
indium.operation.onRequest(async (req) => ({ … }));   // 頁面（runtime.pages）的 /api/…
```

- **新增**：新建任務視窗把輸入交給 `onAdd`（`PluginOperations.daemonAdd`），回的每個檔案都是這個守護進程的任務；
  檔案沒寫 `request` 就用輸入。一個檔案、沒有資料夾時是一個任務，否則一組。`accepts.schemes` 宣告的
  協定（例如 `ipfs:`）新建任務視窗和 `indium://add` 都收。
- **任務**：`start`、`update`、`stop`、`transfer` 和引擎區一樣，只是每則都帶 `task`。回報用 `indium.task(id)`。
  事件處理要很快回來，工作在 runtime 裡繼續跑。處理失敗的任務標成失敗。
- **資料夾**：`indium.fs` 是插件自己的資料夾（`PluginState/<id>/data`），所有任務共用；`indium.task(id).fs` 是那個任務的資料夾。
- **何時在跑**：有任務在跑（包括在前景等委託傳輸）、頁面或新建任務視窗在問它。都沒有 30 秒就結束，
  下次有事再啟動，先收到 `tasks`，再收到要接著做的任務的 `start`。
- **背景**：只在等委託傳輸的任務讓傳輸繼續、runtime 結束；傳輸完成時用新的 `start`（帶傳輸結果）接著做。
  其他還在跑的任務標成「需要前景」。
- **提出任務**：宣告 `permissions.tasks` 的守護進程也有 `indium.tasks.create`、`mine`（`OperationLogicHost.registerTasks`）；
  `engine: "self"` 是自己。
- **任務 handle**（2026-12-22）：`indium.tasks.create` 建立、使用者同意的資料夾任務歸這個守護進程管，可以 `add`、`info`、`pause`、
  `resume`（見「提出任務」）。描述檔換過時 `update` 也帶 `files`，守護進程照新的檔案清單繼續。等使用者回答時 runtime 不會因為閒置結束；
  視窗開著時 runtime 被結束的，答案在下次啟動時用 `answer` 事件交回（`tasks.onAnswer`）。
- **範例**：`Samples/indium-plugin-ipfs`（IPFS 示範）：用委託傳輸從 trustless gateway 下載 CAR，用 CID 驗證每個區塊的
  sha2-256，存進共用的區塊庫，再照 UnixFS（dag-pb、raw）組回檔案和資料夾；區塊都在就不再連網。
  有自己的介面（區塊庫狀態、任務、貼連結新增）。
  2026-12-22 起一個任務可以有很多檔案（一個 CID 一個，CAR 暫存成 `ipfs-<CID>.car`，做完的記在 `save`）。頁面多了「加到收藏」：
  第一次用 `tasks.create` 建「IPFS 收藏」資料夾任務，handle 的 id 存在 `indium.storage`（所以多宣告了 `permissions.storage`），
  之後的連結用 `handle.add` 加進去，不再問；handle 失效（收回、刪掉、停用）時再問一次。

### Blob 網址與影音合併（`gopeed.runtime.blob` / `ffmpeg`）

- `blob.createObjectURL(opener, { contentType })` 回傳 `blob:gopeed/<id>`。opener 是插件的函式，每次下載時才呼叫，回傳 `ReadableStream`、`Blob`、bytes 或 `ffmpeg.merge()` 的結果。
- **runtime 的壽命**：opener 活在建立它的 JS runtime 裡，所以：
  - 有 blob 網址的 runtime 不會在事件結束時關掉，由 `GopeedBlobRegistry` 保留到網址被 revoke。
  - App 重開後這些網址全部失效。像 Bilibili、YouTube 擴充那樣在 `onStart` 重新建立網址的插件可以接著下載；沒有這樣做的，會顯示「插件產生的串流已失效」。
  - 刪除插件時，它的 blob 網址和 runtime 一起釋放。
- **下載**：blob 網址由擴充自己的引擎（`GopeedEngine`）打開，直接寫進任務資料夾，在前景執行。
- **`ffmpeg.merge({ video, audio })`**：iOS 上沒有 FFmpeg，改用 AVFoundation 把一條視訊軌和一條音訊軌放進 MP4，不重新編碼（`AVFoundationMuxer`，DMApple，實作 DMRuntime 的 `MediaMuxer`；沒有合併器時呼叫會回 NotSupportedError）。
  - 輸入可以是 `{ url, headers }`（App 經過 HTTP 用戶端接口下載，Apple 上是 URLSession；同樣受網路權限限制，不帶 cookie），或 `inputs({ signal })` 回傳的 `ReadableStream`。
  - 兩個輸入都先完整存到暫存檔，再合併。進度顯示的是輸入下載了多少。
  - fragmented MP4 的 moov 若寫了總長度（YouTube 的 SABR 串流就是），AVFoundation 會把長度算兩次，影片後半段停在最後一格。合併前會把這種暫存檔 moov 裡的長度欄位清成 0（`FragmentedMP4`），讓 AVFoundation 從片段計算長度。
  - 只支援 `format: "mp4"`；輸入要是 AVFoundation 讀得懂的 MP4 / fMP4（.m4s）/ M4A / MOV，編碼是 H.264、HEVC、AAC 這類。WebM、MKV 不支援。
  - `args` 只認 `-shortest` 和 `-metadata title=…`（以及 artist、album、comment、description、date），其他選項會略過並記在 log。
  - 合併輸出只在被讀取時才開始，和 Gopeed 一樣。

### 插件的瀏覽器（`RichBrowser`、`RichBrowserView`、`BrowserScripts`，App）

插件在操作區宣告 `browser`，App 就給它一個瀏覽器（architecture-next.md 第 10 節第 8 點的 RichWebview）。
內建的「網頁下載」現在只有這份宣告（`App/BuiltinPlugins/webdownload/plugin.json`），沒有自己的程式。

```json
"operation": { "env": "web",
  "browser": { "title": "瀏覽器", "home": "https://www.google.com",
               "toolbar": [ { "id": "info", "icon": "info.circle", "title": "說明", "panel": "panel.html" } ] },
  "scripts": [ { "matches": ["https://*.example.com/*"], "file": "inject.js", "runAt": "end" } ],
  "permissions": { "cookies": "read", "cookiesAdjustable": true,
                   "web": { "navigate": ["*"], "downloads": { "page": "on", "user": "on" },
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
  - `indium://browse?url=` 在「網頁下載」開一個新分頁。
- 每個插件一個瀏覽器（`AppModel.browser(for:)`），app 開著時一直留著，關掉插件畫面不會關分頁。
  - 分頁存在 `PluginState/<插件>/browser.json`，重開 app 時還原。還原的分頁要切過去才載入。
  - 網站資料用插件自己的 `WKWebsiteDataStore`（`webDataStoreID`），和其他插件、Safari 分開。
  - 刪除插件時先關掉它的瀏覽器、刪掉 `browser.json`，再刪網站資料。
- 畫面：
  - 2026-12-23 起網頁佔滿畫面，控制項浮在下方，照 Safari 的順序排（`BrowserBar`，使用者定的）：`<` `>`｜選單、網址、重新載入｜分頁。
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
  - `target=_blank` 和 `window.open` 開新分頁，用 WebKit 給的設定，所以新頁面有 `window.opener`（登入、付款的彈出視窗要用）。
    `window.close()` 關掉分頁，回到開它的那一頁。
  - 主框架只能開 `web.navigate` 列的網站，其他的不開並顯示提示。`about:`、`blob:`、`data:`、`javascript:` 以外的 scheme 都擋掉。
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
    - `on`：打開新建任務視窗，連結和大小已填好；沒宣告時就是這個。
    - `event`：先問操作邏輯是不是下載（`download` 事件，見下面「操作邏輯和瀏覽器」），是的話一樣打開視窗；插件沒有操作邏輯時當 `on`。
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

插件同時有操作邏輯（`env: "js"`、`entry`）和 `browser` 時，瀏覽器把發生的事送給操作邏輯，操作邏輯也能操作瀏覽器
（architecture-next.md 第 10 節第 3、4、8 點）。沒有操作邏輯的插件照宣告運作，不收事件。

```js
indium.on('tabCreated', async (e) => { if (e.reason === 'window' && !e.url.startsWith('https://ok.example/')) await e.tab.close(); });
indium.on('toolbar', async (e) => indium.browser.setBadge(e.button, String(await e.tab.evaluate(() => document.images.length))));
indium.on('download', async (e) => { await indium.tasks.create({ files: [{ ref: e.ref, name: 'x.zip' }] }); });
```

| 事件 | 什麼時候 | 帶什麼 |
|---|---|---|
| `tabCreated` | 使用者按「＋」或從 `indium://browse` 開（`user`）、網頁開新視窗（`window`）、長按「在新分頁開啟」（`link`）、插件開的（`plugin`） | `tab`、`reason`、`url`、`opener` |
| `tabClosed` | 使用者關（`user`）、`window.close()`（`page`）、插件關（`plugin`）。插件更新時整個瀏覽器關掉，不送 | `tab`、`by` |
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
  - 只有網頁做得出來的（blob、data、POST）沒有代號，`can.reissue` 是 false，只能回答。
  - 回答：`false` 是「不是下載」，交回網頁；其他回答、或 10 秒內沒回答，都打開新建任務視窗問使用者。插件已經用代號建立任務時，app 不再處理這筆下載。
  - 本機代理攔到的下載（2026-12-22 起也是「先問再接」）：代理停住回應，先送 `download` 事件（`response` 有 `status`、`type`，
    `can.resume` 說能不能續傳）。插件用 `ref` 建立任務時網頁留在原頁、這個回應丟掉；回 `false` 交回網頁；其他回答都打開新建任務視窗，
    使用者按了才接手。
- 分頁物件還有 `requests()`：分頁**目前這一頁**嗅探到的媒體（和 `sniff` 事件同樣的物件；2026-12-23 起換頁後只算新的那一頁），
  代號到分頁關掉前都能用。換頁時送 `navigation`，`state` 是 `committed`。
- `indium.browser.record("mse", 開關)`（宣告 `web.sniff` 有 `mse` 才行；不給開關只問現在是不是開著）：見「MSE 錄製」。

### 本機代理：接手下載和嗅探（`DMSniff`，DMApple；`WebProxyService`、`RichBrowser+Proxy.swift`，App）

2026-12-20 起（第 17 節階段 6，第 10 節「代理接手」、「嗅探」）。

- **連線被系統收走**：App 暫停或手機鎖定時，iOS 可能收走監聽的 socket，而且不一定通知監聽器。所以每次回到前景、還有走代理的網頁打不開時，
  `WebProxyService.restartIfDead` 會自己連一次看還有沒有人聽；沒有就重新啟動，再載入那一頁一次。`WebProxyTunnel` 每次使用前也先看。
- 程式來自 iDroid 的 WebProxyServer（GPL-2.0-or-later，Indium 用 GPLv3），改了什麼寫在
  `Packages/DMApple/Sources/DMSniff/README.md`。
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
  - 判斷是不是下載：設定的「網頁下載的判斷」（`DownloadGuess`，DMCore，存在 UserDefaults）：`Content-Disposition: attachment`、
    WebKit 顯示不了的類型、超過指定大小（10 MB 到 1 GB，預設關）、副檔名清單。代理和 WebKit 的退路（`DownloadCapture`）用同一份。
  - Cookie 存放區找不到 Referer 時看 `Origin` 判斷同站（WebSocket 的 handshake 沒有 Referer）。
- **背景路線**（2026-12-22）：
  - 長按「下載連結」、`<a download>`：App 自己發（`RichBrowser.downloadInBackground`），cookie 從插件的存放區和代理的保管區拿
    （`PluginCookieJar`），帶網頁的 User-Agent 和 Referer。背景 session 不能經過代理（App 被暫停時代理就停了），所以沒有用 header 標記。
  - 插件切換模式：`indium.browser.backgroundRoute({ timeout })`（要宣告 `operation.browser`，插件的網頁要經過代理）。接下來第一個導覽
    （頁面、iframe）交給背景 session，一次有效，逾時 5 到 600 秒（預設 60）；`backgroundRoute(false)` 關掉。網頁的圖片、XHR、串流不受影響。
    代理在 `answer` 裡把請求（method、header、加上保管區 cookie 的 `Cookie`、表單內容 `WebProxyRequest.body`）交給背景 session。
    代理只在有東西要交回、或那個插件的開關打開時才停下來問 App（`BackgroundRoutes`，鎖保護，不用進 MainActor），其他請求照舊直接送。
  - 暫定下載（`URLSessionEngine.provisional`、`ProvisionalDownload`，DMApple）：背景 session 先發，還沒有任務。第一次進度回呼
    （空內容時是結束時）拿到回應標頭。插件模式的導覽只在判斷是下載時才問；使用者要求的（長按、`<a download>`）2xx 都問。
  - 視窗（`HeldResponse`，說明寫「已經在背景下載」）：
    - 「下載」：建 `builtin/http` 任務，`URLSessionEngine.attach` 把進行中的下載掛到項目上，不再請求，App 進背景也繼續。
      對應記在 `provisional-downloads.json`，App 被系統重新啟動時也找得到項目。已經下載完的直接放好。
    - 選別的引擎：取消暫定下載，那個引擎重新請求。
    - 「取消」：瀏覽器顯示不了的類型（`DownloadGuess.displayable`）直接停掉下載，網頁留在原頁；其他的等下載完交回網頁。插件模式是代理直接回這個檔案；長按、`<a download>` 是讓分頁載入那個網址，代理用存好的檔案回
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
  - 模擬器上的「網頁下載」（內建）：同一個測試網站的 POST 表單只送一次，任務完成（`export (1).csv`，38 位元組）。
  - 模擬器上的「媒體嗅探瀏覽器」（`Samples/indium-plugin-web-media`）：首頁 `https://www.google.com` 經代理正常顯示；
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

設定 → 防火牆設定，兩種版本都有（使用者 2026-12-22）。兩份規則，各自由上往下比對，第一條符合的生效，都不符合就放行：

- **L3**：方向（Outbound、Inbound）、協定（TCP＋UDP、TCP、UDP）、一或多個「網段:埠」、DROP 或 ALLOW。
  Outbound 的埠是對方的，Inbound 的埠是自己監聽的那一個。寫法：`0.0.0.0/0:5353`、`[::/0]:5353`、`192.168.1.0/24`、`*:6881-6889`；
  `*` 是所有 IPv4 和 IPv6。IPv4 對應的 IPv6 位址（`::ffff:1.2.3.4`）當成 IPv4。
- **L4**：網域（`example.com`、`*.example.com`、`*`）、DROP 或 ALLOW。位址不是網域，只看 L3。
- **App Store 版固定的一條**（`FirewallRules.Packet.appStore`）：Outbound、5353 和 49152、所有位址，DROP。永遠排第一，不能改也不能刪。
  完整版沒有固定的規則，預設是空的。`::/0` 是補上的，只寫 `0.0.0.0/0` 時走 IPv6 就能繞過。

L3 的表在 C（`CFirewall`），整個行程一份：Linux 環境和 libtorrent 是預先編好的函式庫，從 C 的函式指標直接問同一份。

| 連線 | L4 | L3 |
|---|---|---|
| 插件的 `fetch`（`FirewallTransport`） | 每一次轉址都比對 | 規則和位址有關時走 App 內的通道（`WebProxyTunnel`），由它解析、只連放行的位址；只和埠有關時直接判斷 |
| 插件的網頁、`GM_xmlhttpRequest` | 本機代理連線前（`WebProxyGate`），擋下時回 403 和原因 | 同左 |
| Linux 環境 | 查 DNS 時（53 埠轉到 App） | `connect`、`sendto`、`accept`、收 UDP 時 |
| BitTorrent | 不看 | Asio 的 socket 呼叫（`Bridge/indium_socket.h`，`scripts/build-libtorrent.sh` 改的） |
| 系統的背景下載（一般下載、`indium.transfer`、HLS／DASH 的分段） | 開始前一次 | 開始前解析一次，有任何一個位址被擋就不下載 |

- **有自訂規則時，所有插件的網頁都走本機代理**，平常不走的也走；代理沒在跑時不直連。只有固定的那條時照舊。
- **Inbound**：只有 Linux 環境和 BitTorrent 會監聽。擋下的 TCP 連上後馬上重設；UDP 丟掉。迴路一律放行（App 靠它和插件說話）；
  三分鐘內送過 UDP 的對象，回覆也放行。
- **管不到的**：直接連 IP、或自己用加密 DNS 查的程式，只有 L3 有用；系統的背景下載開始之後的轉址；
  網頁裡連 `localhost`、`127.0.0.1` 的請求（WebKit 不把它們交給代理）和 WebRTC；App 自己拿插件目錄、更新的連線。
- 49152 是裝置配對服務常用的埠，不是保證的埠，所以固定的那條只擋得住常見的情況。

### Linux 環境（`runtime.env: "linux"`，`LinuxDaemonEngine`，DMLinux）

守護進程型插件也可以是一個 Linux 程式，app 用 ish-arm64 的分支（使用者模式的 ARM64 模擬器加 Linux 系統呼叫層，
GPLv3＋LICENSE.IOS）在自己的容器裡跑它。

```json
"runtime": { "env": "linux", "image": "alpine:3.22.8", "overlay": "overlay.zip",
             "init": "/opt/linux-fetch/daemon", "args": [], "port": 7310,
             "ui": { "serve": "runtime", "start": "/" },
             "permissions": { "network": ["*"], "sockets": ["tcp", "udp"] } }
```

- **映像檔**：`image` 只能是 app 內建清單裡的名稱加版本（`LinuxImageCatalog`；目前只有 Alpine 3.22.8 aarch64
  minirootfs，約 4 MB），不能寫 `latest`，上限 512 MB。第一次用到時下載，檢查大小和 sha256 後存在
  `Application Support/Indium/Linux/images/<sha256>.tar.gz`。
- **容器**：所有 Linux 插件共用一個 fakefs（`Linux/fs`，SQLite 存權限和擁有者）。每個插件的根目錄是 `/c/<插件>/root`：
  映像檔加上插件包裡的 `overlay`（tar、tar.gz 或 zip；zip 照 Unix 權限，沒有就目錄 0755、檔案 0644；
  `..`、經過符號連結的項目、裝置檔都略過）。
  映像檔或 overlay 改了（看 sha256）才重建，否則沿用，所以程式寫進根目錄的東西會留到下次更新。
- **掛載**：插件自己的資料夾（`PluginState/<id>/data`）在 `/indium/data`；每個在跑的任務的資料夾在
  `/indium/tasks/<任務 id>`，任務結束就卸載。另外有 `/dev`（null、zero、full、random、urandom）、`/tmp`、`/proc`、
  主機 DNS 寫成的 `/etc/resolv.conf`。
- **關在裡面**（fork 裡用 `task->container` 判斷，2026-12-23）：容器裡的程式是 root，但不能 `mount`、`umount`
  （以前可以用 `real` 掛載 app 沙盒裡的任何資料夾，卸載 tmpfs 還會讓 app 結束），看不到也不能發信號給別的容器的程序
  （以前可以讀寫它們的記憶體），`/proc/mounts` 不寫主機的路徑，沒有 `/proc/ish`。`DMLinuxTests/jail` 是一個試著跑出來的程式。
- **啟動**：以 root 跑 `init` 和 `args`，工作目錄 `/`，環境變數 `PATH`、`HOME=/root`、`LANG=C.UTF-8`、
  `INDIUM_PROTOCOL=0`、`INDIUM_PORT`、`INDIUM_TOKEN`、`INDIUM_DATA`、`INDIUM_TASKS`。stdout、stderr 一行一行進插件的紀錄。
  程式要聽 `127.0.0.1:port`，app 每 0.1 秒試一次，最多 60 秒（第一次要下載和展開映像檔，另外最多 15 分鐘）。
- **通訊**：TCP 上每行一個 JSON。app 先送 `hello`（帶 `token`），之後 `tasks`、`event`（`start` 多帶 `folder`）、
  `call`（`add`、`request`）；程式回 `op`（`progress`、`files`、`state`、`save`、`cancelTransfer`、`setFileName`，參數同 `indium.*`）、
  `reply`、`log`，`call` 的 `transfer` 是委託傳輸。回報經過和 JS 引擎相同的 `EngineReport`。
- **頁面**：`ui.serve: "runtime"` 時整頁（不只 `/api/…`）都交給程式回答，入口是 `ui.start`。
- **一個接一個**：同一個插件的容器共用根目錄、掛載點和通訊埠，下一個要等上一個收乾淨才啟動（`LinuxEnvironment.close`／`waitUntilClosed`）。
  2026-12-22 以前，閒置關掉的 Linux 插件在同一次執行期間再也啟動不了：準備根目錄時對已經掛著 procfs 的 `/proc` 再建一次資料夾，回 EPERM。
- **何時在跑**：和 QuickJS 的守護進程一樣，閒置 30 秒結束；結束時先送 SIGTERM，5 秒後 SIGKILL，
  卸載所有資料夾，釋放容器編號（最多 63 個）。程式自己結束時，還在跑、不是在等委託傳輸的任務標成失敗。
- **網路**（容器的 socket 都經過 fork 的 `sock_policy_hook`）：
  - 先問 App 的防火牆（見上面「防火牆」），再看插件自己的權限。
  - 送往迴路以外 53 埠的 TCP、UDP 都轉到 App 的小 DNS（`LinuxNameServer`，fork 的 `sock_set_dns_relay`），
    不管程式寫的是哪一台伺服器：先比對 L4，擋下的回 NXDOMAIN；其他交給系統查（`DNSServiceQueryRecord`，VPN 和 DNS 描述檔照樣有效）。
    容器看到的來源位址還是它問的那一台。`.local` 會變成 mDNS，所以 L3 擋 5353 時一律回查無此名稱，否則最多等 2 秒。
  - 迴路（127.0.0.0/8、::1）都可以連。其他位址要 `network` 有 `*`，再看 `sockets` 有沒有 `tcp`／`udp`
    （有 `*` 沒寫 `sockets` 時兩個都有）。`listen` 才能在迴路以外的位址聽。
  - 其他 socket 類型（raw 等）都擋。網域名單在 socket 層看不到，目前只認 `*`。
- **chroot**：分支修了絕對路徑的符號連結和 `..` 會走出 chroot 的問題（`fs/path.c`）。這只是把檔案分開，不是安全邊界：
  所有容器在同一個行程、同一個模擬器裡。
- **建置**：`Linux/build.sh` 用 meson 編分支的 macOS、iOS 模擬器、iOS 三份靜態庫，加上 `Linux/bridge/ilx_bridge.c`
  （MIT，介面在 `Linux/include/indium_linux.h`），做成 xcframework。分支的路徑用 `ISH_SRC` 指定。
- **範例**：`Samples/indium-plugin-linux-fetch`（多連線下載，Go）：`mfetch://` 連結用好幾條 Range 連線一起下載，
  自己回整個介面（環境資訊、進度、防火牆測試）。

### 權限（plugin.json）

每一區各自宣告（`AreaPermissions`）：

```json
"operation": { "env": "js", "entry": "operation.js",
  "permissions": { "network": ["*.example.com"], "cookies": "read", "tasks": true,
                   "web": { "navigate": ["*"], "script": "page" } } },
"engine": { "env": "js", "entry": "engine.js", "permissions": { "transfers": true, "storage": true } }
```

目前有作用的：

- `network`：`fetch`、`runtime.webview` 能開的網站。
- `tasks`：`indium.tasks`。解析的結果不看它。
- `transfers`：引擎能不能用委託傳輸（`indium.transfer`）。可以抓任何網址，不看 `network`。
- `web.navigate`、`web.downloads`、`web.linkMenu`、`web.script`：插件的瀏覽器照它們做，見上面「插件的瀏覽器」。
- `web.sniff`：要嗅探的媒體；有它或 `web.downloads` 不是全部 `off` 時，插件的網頁走本機代理，見上面「本機代理」。

`cookies`、`engines` 只定義了格式，還沒有地方檢查；`sockets` 只有 Linux 環境看（見上面「Linux 環境」）；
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

## 兩種版本

| | App Store 版（`STORE_BUILD`） | 完整版（`FULL_BUILD`） |
|---|---|---|
| 發佈管道 | App Store | 歐盟的 AltStore PAL（預計），其他地區用 AltStore、SideStore 等 |
| 更新源 | 固定 `store.json`，沒有設定頁 | 設定 → 更新源：預裝官方兩份清單和「未簽名插件」，都可以刪除、停用、新增 |
| 從資料夾安裝插件 | 程式碼整段編譯掉 | 有（更新源「未簽名插件」開著時），標示為「未簽名」 |
| BitTorrent | 沒有：不連結 TorrentKit，沒有註冊 `magnet:` 和 `.torrent` | 有（`HAS_BITTORRENT`） |
| 防火牆 | 固定擋 5353 和 49152，可以再加規則 | 預設沒有規則 |
| 贊助（App 內購買） | 設定頁「贊助開發」，三個消耗性項目，不解鎖任何功能 | 沒有 |
| 主畫面上的名稱 | Indium | Indium |
| Bundle ID | `org.hujk.indium` | `org.hujk.indium.full` |

- 兩種版本是 `project.yml` 裡的兩個 target（`Indium-Store`、`Indium-Full`），用同一份原始碼，各有自己的 Info.plist。
  分成兩個 target 而不是兩個 build configuration，是為了讓 App Store 版的執行檔完全不連結 libtorrent。
  2026-12-20 以前完整版叫「側載版」（`Indium-Sideload`、`SIDELOAD_BUILD`、`org.hujk.indium.sideload`）。
- `BuildFlavor`（`.store`、`.full`）在設定頁的「版本類型」顯示「App Store 版」或「完整版」。
- 只有完整版才有的功能用 `#if !STORE_BUILD`（BT 用 `#if HAS_BITTORRENT`）包起來，不只是把介面藏起來。
  BT 的進入點（`addMagnet`、`addTorrentFile`）在 App Store 版也存在，只回「App Store 版不支援 BitTorrent」，
  解析結果裡同時有種子和一般檔案時，略過種子、照樣加入其他檔案。
- 網址 scheme 是 `indium://`。
- `indium://install?list=<清單網址>&id=<插件 id>`（市場網頁的「在 Indium 安裝」）：「插件」分頁打開「插件管理」，
  最上面列出這個插件和它的權限（`AppModel.marketFocus`、`MarketService.focus`）。只認已經加入的市場，由使用者按安裝。
