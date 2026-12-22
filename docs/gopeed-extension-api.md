# Gopeed 擴充能做什麼（盤點）

這份文件盤點 Gopeed 擴充能用的每一項功能，給 規劃文件 第 14 節的轉換、
以及插件系統的設計用。2026-12-20 讀的：GopeedLab/gopeed 的 main 分支、官方開發文件、npm 上的型別套件，
以及 Gopeed 商店上全部 46 個擴充。Gopeed 是 GPLv3，這裡只描述行為，沒有抄程式碼。

標記：沒有標的是讀原始碼確認的；（測試）是 repo 裡的測試佐證；（文件）是只有文件或型別提到；
（推論）是照程式碼推的，沒有實際執行。路徑都是 GopeedLab/gopeed 裡的路徑。

**以程式碼為準。** 官方開發文件（gopeed.com/docs/dev-extension）只寫到 2023 年左右的功能。
npm 上的型別套件 `gopeed` 1.7.0 比 Gopeed 2.0 舊，沒有 `runtime.*`、`host`、`onDone`、`task.meta.req` 的方法。
webview、blob、ffmpeg 只寫在 repo 裡的 README 和範例。

## 1. manifest（`pkg/download/extension.go`）

- **身分**：`author@name`；沒有 `author` 時就是 `name`。不能含 `/`、`\`，不能是 `.`。
- **必填**：`name`、`title`、`version`。`version` 是字串，不檢查是不是 semver。
- **選填**：`author`、`description`、`icon`（擴充資料夾裡的相對路徑）、`homepage`、`repository`（`url`、`directory`）。
- **認不得的欄位一律忽略。**
- **`scripts[]`**：每一筆是 `event`、`match`、`entry`。
  - `event` 只有 `onResolve`、`onStart`、`onError`、`onDone`。
  - `entry` 必須是擴充資料夾裡的相對路徑。
  - 沒有其他選項：沒有逾時、權限、優先順序。
- **`match`**：
  - `urls[]`：Chrome 風格的網址樣式。和 Chrome 不同的地方：scheme 寫 `*` 會比對任何 scheme；路徑不含 query；
    `*.example.com` 也比對到 `example.com` 本身；可以指定 port；`magnet:` 對後面整段做萬用字元比對。
  - `labels[]`：請求帶著這個 label 的鍵就算符合，不看值。
  - 比對的是請求的 `rawUrl`；`rawUrl` 是空的才用 `url`。
  - `urls` 和 `labels` 都空時，這個腳本永遠不會被觸發。
- **`settings[]`**：`name`、`title`、`description`、`required`、`type`、`value`（預設值）、`options[{label, value}]`。
  - `type` 只有 `string`、`number`、`boolean`。有 `options` 時畫成下拉選單。沒有多選。
  - `required` 會讀進來，但 Gopeed 的介面不檢查。
  - 更新時按 `name` 對應新舊設定：標題、說明、選項換成新版的；型別變了就把值重設成新的預設值；新增的加進來，拿掉的刪掉。

## 2. 事件（`pkg/download/extension.go` 的 `doTrigger`；`pkg/download/downloader.go`）

### 共通

- **每個符合的腳本開一個全新的 JS 執行環境**（goja），重新執行整支 entry，再呼叫它註冊的處理函式。
  每次都從磁碟重讀 entry，所以開發模式改了 JS 立刻生效。
- **順序**：照擴充的安裝順序，同一個擴充照 `scripts` 的順序，一個接一個執行。停用的擴充跳過。
- **所有擴充共用同一個 `ctx`**：後面的擴充看得到前面的擴充對 `ctx.req`、`ctx.res` 的修改。
- **逾時**：一次事件（載入腳本加上等處理函式結束）預設最多一分鐘（`pkg/download/model.go` 的 `ExtensionEventTimeout`）。
  只有嵌入 Gopeed 的程式能改，介面和 manifest 都改不了。逾時時關掉執行環境，後面的擴充也不再執行。
- **事件結束時**：執行環境、計時器、它開的網頁都關掉，除非還有 blob 網址在用它（見 4.2）。
  處理函式返回後還沒等完的非同步工作會被中止。（測試）
- **錯誤**：一般的例外只記在記錄裡，換下一個擴充；只有 `MessageError` 會交給 Gopeed。
- （推論）`MessageError` 只保留最後一個執行的腳本丟出的那一個；處理函式的登記表在同一次觸發裡被所有擴充共用。

### onResolve

- **什麼時候**：只在「解析」時觸發：新建任務視窗、REST 的 resolve、MCP、命令列的 `gopeed resolve`。
  「直接下載」、批次建立、瀏覽器擴充靜默擷取的任務**不會**觸發。
- **`ctx.req`** 可以直接讀寫：`url`、`rawUrl`、`extra`、`labels`、`proxy`、`skipVerifyCert`。
  這裡沒有 `setUrl` 這類方法（那是 `onStart`、`onError` 才有）。觸發前 `labels` 先設成空物件。
- **不設 `ctx.res`**：改過的 `ctx.req` 原樣交給內建的協定解析。商店裡有 7 個擴充這樣用，例如 tor 擴充在這裡加代理。
- **設 `ctx.res`**：至少要有一個檔案，每個檔案都要有名稱，否則記一筆警告後忽略。
  檔名裡不合法的字元被換掉；總大小由 Gopeed 重算；每個檔案的 `req.rawUrl` 沒寫時沿用原本的 `rawUrl`，
  所以之後的 `onStart`、`onError` 還能用原頁面的網址比對。
- 找到結果後不會停下來，所有符合的擴充都會跑，最後寫的那個算數。
- **丟 `MessageError`**：解析失敗。介面在那一行旁邊顯示紅色圖示，訊息只在滑鼠移上去時看得到。
- **丟一般錯誤**：記下來，改由內建的解析處理。（測試）

### onStart

- **什麼時候**：每次任務開始都觸發：第一次開始、暫停後繼續、app 重開後自動續傳、`onError` 裡呼叫 `continue()`。
  排隊中的任務要真的開始跑才觸發。
- **在開始抓之前**，下載會等它結束。任務還沒解析過時，它也在內建解析之前，所以能改寫「直接下載」建立的任務。
- **`ctx.task`** 是一份複本，**只有 `meta.req` 是真的**。改名稱、路徑、`meta.res`、`meta.opts` 都沒有效果。
- 改網址**不會換協定**：HTTP 任務改不成 BT。
- **丟 `MessageError` 或逾時**：任務失敗，接著觸發 `onError`。一般錯誤被忽略，照常下載。
- 這裡沒有 `continue()`。

### onError

- **什麼時候**：每次任務失敗：抓檔出錯、`onStart` 丟 `MessageError` 或逾時、blob 來源出錯。使用者按暫停不算。
- 執行時任務已經標成錯誤，Gopeed 等它跑完才把錯誤通知介面和 webhook。所以它可以悄悄修好，使用者看不到錯誤。
- **`ctx.task.continue()`**：讓任務繼續，會再觸發一次 `onStart`。
- **換網址**：Gopeed 把新網址套到原本的下載上，並釋放舊的 blob 網址。blob 來源出錯時會照新網址重建下載，這時可以換協定。
- 沒有內建的重試上限，擴充自己用 label 計次。
- `ctx.error` 在 JS 裡的確切形狀沒有確認。

### onDone

- **什麼時候**：任務標成完成、存檔、通知介面、釋放 blob 之後，webhook、使用者腳本、自動解壓縮之前。它跑完那些才繼續。
- `ctx.task` 是複本，`meta.req` 是真的；改 labels 會反映在記憶體裡（測試），但之後不再存檔，重開後可能不見（推論）。
- 回傳值和錯誤都被忽略。

## 3. 請求、結果、任務（`pkg/base/model.go`、`pkg/protocol/*/model.go`）

- **請求**：`url`、`rawUrl`、`extra`、`labels`（字串對字串）、`proxy`（`mode`：跟隨、不用、自訂，加上主機、帳密）、`skipVerifyCert`。
- **各協定的 `extra`**：
  - HTTP：`method`、`header`（鍵名是 `header`，不是 `headers`；商店裡有 2 個擴充寫錯，被忽略）、`body`（字串）。
  - BT：`trackers`。FTP：`tls`。ed2k：沒有。HLS：沒有讀。
- **結果（`res`）**：`name`（不是空的就成為資料夾）、`size`（會被重算）、`range`、`files[]`、`hash`。
  每個檔案：`name`、`path`（子資料夾）、`size`、`req`。
- **選項（`opts`）**：路徑、檔名、選哪些檔案，以及 HTTP 的連線數、自動轉 BT、自動解壓縮、壓縮檔密碼、校驗碼。
  **擴充設不了選項**：結果裡沒有 `opts`，`onStart` 改了也沒用。
- **結果怎麼變成任務**（Flutter 介面）：使用者勾的每個檔案各建一個任務，請求用 `file.req`，檔名、大小、
  資料夾（`res.name` 加 `file.path`）來自結果；多個檔案、又有 `res.name` 時建成一組。
  帶了 `file.req` 時，使用者在視窗裡填的標頭、代理不會併進去。建好的任務在開始時會重新解析，
  所以結果裡的 `size`、`range` 只用在顯示和預估。（推論）
- **`ctx.task.meta.req` 的方法**（只有 `onStart`、`onError`；`pkg/download/extension_task_request.go`）：
  `setUrl`、`setLabels`、`putLabel`、`delLabel`、`setMethod`、`setBody`、`setHeaders`、`putHeader`、`delHeader`（HTTP），
  `setTrackers`（BT）。用在別的協定上什麼都不做。代理、略過憑證檢查沒有方法，但可以直接賦值（推論）。
  型別套件宣告了 `task.pause()`，程式裡沒有。
- **協定由網址決定**：`ftp:`、結尾 `.m3u8`（HLS）、`http(s):`、`magnet:` 和 BT 的 `data:` 網址、`ed2k:`。
  所以結果可以是這些網址，由內建協定下載。`http(s)` 的 `.torrent` 先當一般檔案抓，再靠「自動轉 BT」變成 BT 任務。

## 4. `gopeed.runtime`

### 4.1 webview（`pkg/download/extension_runtime_webview.go`、`pkg/download/engine/webview/runtime.go`）

- `isAvailable()`；`open(選項)` 回一個頁面，不能用時丟錯。
- **`open` 的選項**：`headless`（**預設是 false，也就是顯示**）、`debug`、`title`、`width`、`height`、`userAgent`。
  網頁資料放哪、走哪個代理由 Gopeed 決定，擴充設不了。
- **頁面的方法**：
  - 回 Promise 的：`on(事件, 函式)`（回取消訂閱的函式）、`addInitScript`（只套用在之後的載入）、
    `goto(網址, {timeoutMs, waitUntil: load | domcontentloaded})`、`close()`。
  - 在 Gopeed 裡是同步的：`execute(函式或字串, 參數…)`（函式會被轉成字串送進網頁，不能用外面的變數；
    結果要能轉成 JSON；會等網頁裡的 Promise）、`focus`、`click`、`type`、
    `waitForSelector`（預設 10 秒，逾時回 false）、`waitForFunction`（逾時回 null）、
    `getCookies`、`setCookie`、`deleteCookie`、`clearCookies`（清掉整份）、`url()`、`content()`（整頁 HTML）。
- **事件**：`url-changed`（網址、是否同一份文件）、`load`、`load-error`、`closed`（使用者關的還是程式關的）。
  只管主文件；不補送目前的狀態；不等處理函式。
- **沒有**：攔截或讀取網頁的請求、截圖、上傳檔案、攔下載、多分頁、iframe 事件、上一頁和下一頁。
- **網頁資料**：每個擴充一份，跨事件、跨頁面共用；更新時保留，移除時刪除。
- **網路**：經過 Gopeed 在本機開的轉送代理，只是為了套用使用者設的代理，不做過濾。`goto` 不限制網址和 scheme。
- **壽命**：跟著事件的執行環境，事件結束就關。執行環境被 blob 留住時，頁面也還活著（推論）。
- **畫面**：Windows、Linux 是獨立的原生視窗；macOS、Android、iOS 是 app 中間的浮動層。
  標題列顯示 `open` 給的 `title` 和一個關閉鈕，沒有網址列、沒有上一頁和重新整理。使用者可以操作。

### 4.2 blob：用 JS 產生檔案（`pkg/download/engine/inject/stream/stream.js`、`internal/blob/registry.go`）

- `createObjectURL(Blob 或開啟函式, {contentType, size, range})` 回一個本機網址，放進 `files[].req.url` 就成為一個下載任務。
  開啟函式收到要讀的範圍，回一個 ReadableStream。直接傳 ReadableStream 會被拒絕（測試）。
  `range` 是 true 時 `size` 必須是確切的長度。另有 `revokeObjectURL`。
- **這是擴充用 JS 產生檔案的唯一方法。**
- **壽命**：建立它的執行環境被留住，直到用它的任務都放掉，或被收回；沒有任務來拿的，10 分鐘後失效。
  **app 重開後就失效**，擴充要在 `onError` 重建再 `setUrl` 加 `continue()`（測試裡就是這樣示範）。
- 不走代理。允許範圍讀取時，讀取錯誤可以容忍一次。

### 4.3 ffmpeg（`pkg/download/engine/inject/ffmpeg/`、`pkg/download/engine/ffmpeg/`）

- `merge({video, audio, subtitle, inputs, format, args, signal, …})` 回一個 ReadableStream。預設不重新編碼。
  格式：mp4（fragmented）、mkv、webm、mpegts。`args` 只收白名單裡的輸出選項。
- `convert({input, output: {format, video: {codec}, audio: {codec}}})`：格式 mp3、m4a、mp4、webm、mkv；
  編碼 h264、vp8、vp9、aac、mp3、opus、alac，或直接複製。
- **輸入**：網址加標頭（走 Gopeed 的代理和 UA，不帶 cookie），或 `inputs()` 回的 ReadableStream。
- 能力旗標：`supportsInputFactory`、`supportsProducerProgress`、`supportsSubtitleInput`、`supportsChapters`。
- 內嵌的 FFmpeg 5.1 跑在 WASM 上；每個程序最多同時兩個、各 512 MiB；輸入先分段存在暫存資料夾；
  **輸出不能範圍讀取，也不能續傳**。
- 典型用法：blob 的開啟函式回 `ffmpeg.merge(...)`，blob 網址放進結果的檔案裡。合併的進度會自動算進任務。

## 5. 執行環境裡的 API（`pkg/download/engine/engine.go`、`pkg/download/engine/inject/`、`pkg/download/engine/polyfill/`）

- **`fetch`**（含 Request、Response、Headers、FormData）：
  - 回應內容可以串流讀；請求內容會先整個收齊再送。
  - 轉址：跟隨（最多 20 次）、錯誤、手動（拿得到真的 3xx 和 Location）。
  - **每個執行環境一個記憶體裡的 cookie 罐**，不跨事件，也不和 webview、ffmpeg 共用。
  - **標頭不設限**：Cookie、Host、Referer、Origin、UA 都能設。沒有 CORS（推論）。
  - 可以用 `signal` 中止。
  - `__gopeed_setFingerprint('chrome' | 'firefox' | 'safari' …)`：偽裝 TLS 指紋。型別有寫，文件沒有。
- **XMLHttpRequest**：建在 fetch 上，只有非同步。
- **其他**：`URL`、`URLSearchParams`、`Blob`（全部在記憶體）、`TextEncoder`、`TextDecoder`（只有 UTF-8）、
  `crypto.getRandomValues`（用 `Math.random`，不是安全的亂數）、`crypto.randomUUID`、
  `AbortController`（含 `timeout`、`any`）、`Event`、`EventTarget`、計時器、`ReadableStream`、`WritableStream`、`TransformStream`、
  `MessageError`。`window`、`global` 指向全域物件。
- **沒有**：`crypto.subtle`、`atob`、`btoa`、`Buffer`、`process`、`structuredClone`、`WebSocket`、`localStorage`、
  `IndexedDB`、`Worker`、`performance`、DOM。官方的 webpack 外掛會替擴充打包 `Buffer`、`atob` 這類東西。
- 全域的 `URL.createObjectURL` 只是一個墊片，對 Blob 回 `data:` 網址，和 4.2 的 blob 無關。
- 文件沒寫的：`console`（輸出到程序的標準錯誤，不進擴充記錄）、`require()`（推論：可能讀得到磁碟上的 .js、.json）、
  建立巢狀執行環境的 `__gopeed_create_vm()`。

## 6. 設定、儲存、記錄、資訊

- **`gopeed.settings`**：照型別轉好的一份快照，沒有值時是 null。**JS 裡唯讀**，只有介面、REST、MCP、命令列能改。
- **`gopeed.storage`**：`get`、`set`、`remove`、`keys`、`clear`，都是同步的，只存字串。
  每個擴充一份，存在 Gopeed 的資料庫裡；更新時保留，移除時刪除。
- **`gopeed.logger`**：`debug`（只在開發模式輸出）、`info`、`warn`、`error`。寫進記錄檔，前面加擴充的身分。
  **app 裡沒有記錄檢視器**，只有「打開記錄資料夾」。
- **`gopeed.info`**：`identity`、`name`、`author`、`title`、`version`。
- **`gopeed.host.env`**：`version`（Gopeed 的版本，開發版是 `dev`）、`os`、`arch`。商店裡有 3 個擴充用它擋太舊的 Gopeed。

## 7. Gopeed 的介面和生命週期（`ui/flutter/lib`）

- **安裝**：
  - 貼 git 網址（支援 `#子資料夾`），淺層複製，排除 `.git`、`node_modules`。
  - 從商店：清單來自 `gopeed.com/api/extensions`；裝的是預設分支的最新版，不是商店收錄時的那個 commit。
  - 本機資料夾（開發模式）：只有桌面版，要連點五下「從網址安裝」才出現；直接引用那個資料夾。
  - 深層連結 `gopeed:///extension?params=…`：不經確認就安裝。
  - 同一個身分再裝一次會直接蓋掉原本的。
- **更新**：打開擴充頁、按重新整理、安裝或升級後才檢查；沒有定期檢查。版本只比字串相不相同。會先確認，但不顯示新版號。
- **啟用、停用**：每個擴充一個開關。**移除**：先確認；刪網頁資料（失敗就不移除）、擴充資料夾、儲存、紀錄。
- **設定表單**：布林是開關，有選項的是下拉選單，數字是數字欄，其他是文字欄。不檢查必填，沒有密碼欄。
- **解析結果**：檔案樹加勾選框，預設全選，可以只看影片、音訊、圖片；只有單一來源、單一檔案時能改名。
- **背景**：Android 有常駐的前景服務；iOS 只有兩個預設關閉的選項，而且只在有任務在跑時有用。
  解析和 webview 的工作在 iOS 背景時沒有保護（推論）。
- **商店**：每小時用 GitHub 主題 `gopeed-extension` 自動收錄，版本號變了才重新同步，**沒有審核**。

## 8. 各平台能用什麼

| 平台 | webview | ffmpeg |
|---|---|---|
| Windows、Linux 桌面 | 可以，獨立視窗 | 可以 |
| macOS | 交給 Flutter 的浮動層，要 macOS 14 | 可以 |
| Android | 交給 Flutter，要系統支援多份網頁資料和代理設定 | 可以 |
| iOS | 交給 Flutter，要 iOS 17 | 可以；效能沒有確認 |
| 網頁版、Docker | **不能用** | 伺服器上可以 |
| 命令列 | 指定 RPC 時才可以 | 可以 |

## 9. 擴充做不到的事

- **自己的畫面**：只有設定表單、webview 頁面、`MessageError` 的文字。沒有對話框、通知、選單。
- **其他事件**：沒有進度、暫停、取消、刪除、app 啟動、定時這些事件，只有那四個。
- **常駐**：事件結束執行環境就銷毀，只有 blob 能讓它多活一陣子。
- **建立任務**：唯一的方法是 `onResolve` 回結果，任務由 Gopeed 的介面建立。
- **控制任務**：不能查詢或控制別的任務；自己的任務只能在 `onError` 裡 `continue()`。
- **改選項**：路徑、檔名、連線數、解壓縮、校驗碼都改不了。`onStart` 不能換協定。
- **檔案系統**：沒有，`onDone` 也讀不到下載好的檔案。
- **socket**：沒有 TCP、UDP、WebSocket，也不能開伺服器。只有 HTTP(S)。
- **權限**：Gopeed 沒有權限模型，fetch 和 webview 連得到任何主機，包括 localhost 和區域網路。
- **多語系**：manifest 沒有多語系的標題和說明。
- 擴充之間靠身分分開儲存和網頁資料，但同一個 `author@name` 可以蓋掉別人已經裝的擴充。

## 10. 商店的擴充實際用了什麼（46 個，靜態分析）

| 功能 | 幾個擴充 |
|---|---|
| `onResolve` | 46 |
| `onStart` | 15（11 個用 labels 比對） |
| `onError` | 9（7 個呼叫 `continue()`） |
| `onDone` | 3 |
| 宣告設定 | 40，共 173 項：字串 123、布林 31、數字 19 |
| 要使用者貼 cookie、token 或密碼（明文字串欄位） | 30 |
| `storage` | 14 |
| `MessageError` | 24 |
| webview | 3，**全部是不顯示的頁面**；只用到 `goto`、`execute`、`close`、cookie、`addInitScript` |
| ffmpeg | 2（都只用 `merge`） |
| `runtime.blob` | 3 |
| `req.setUrl` | 6；直接改 `meta.req` 的 8 |
| `setHeaders`、`putHeader`、`setMethod`、`setBody`、`setTrackers` | 0 |
| fetch | 41；自己帶 Cookie 標頭的 17；偽裝 TLS 指紋的 2 |
| 結果有多個檔案 | 35 |
| 結果是 HLS | 2；是磁力連結、種子、ed2k、FTP 的 0 |
| 不回結果、交給內建解析 | 7 |

常見的做法：

- **登入**：都是請使用者貼 cookie 或 token，用 storage 快取 token、自己更新；沒有一個用互動式登入。
- **會過期的連結**：在 `onStart` 判斷過期就重新取得（看 label、網址裡的期限、試抓一段、或記下取得的時間），
  或在 `onError` 重新取得再 `setUrl` 加 `continue()`，重試次數記在 label。
- **labels 當狀態用**：記自己的身分（給 `onStart` 比對）、重建連結要的 ID、重試次數、JSON 字串。
- **影音合併**（YouTube、Bilibili）：解析時先放一個佔位網址；`onStart` 才用 blob 的開啟函式加 `ffmpeg.merge` 產生真的內容。
  YouTube 在產生內容的途中開不顯示的頁面（到 `about:blank` 執行 JS），也就是**下載途中**用 webview。
- 最大的是 YouTube，打包後約 3.4 MB。
- 作者會自己做相容：先檢查方法在不在，不在就直接改欄位。

## 11. 還不確定的

- `require()` 是否真的讀得到本機檔案；`console` 輸出到哪裡。
- `onDone` 改的 labels 會不會被存下來。
- `ctx.error` 在 JS 裡的形狀；`MessageError` 不加 `new` 能不能用。
- 共用處理函式登記表、`MessageError` 被覆蓋這兩個怪現象的實際影響。
- iOS、Android 上 ffmpeg（WASM）的效能。
- 擴充造成的任務失敗被歸到哪個錯誤代碼。
- 全域的 `URL.createObjectURL` 回 `data:` 網址，可能讓 `gblob-sample`、`webview-sample` 在現在的 Gopeed 上不能用。
- 商店的統計是靜態分析，大型打包檔裡改過名字的呼叫可能沒算到。
