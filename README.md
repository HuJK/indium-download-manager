# Indium Download Manager

開源的下載管理器，目前是 0.4.1 alpha，有 iOS／iPadOS、macOS、Android、Windows、Linux 版。以 [GNU GPL 第 3 版](LICENSE) 授權，另外允許經由 App Store 這類商店發佈（[LICENSE.APPSTORE.md](LICENSE.APPSTORE.md)）、允許插件用任何授權（[LICENSE.PLUGINS.md](LICENSE.PLUGINS.md)）。功能重點：

- **背景下載**：iPhone、iPad 上用 URLSession，App 不在前景時也會繼續下載。斷線、睡眠之後自己接著抓。
- **插件**：插件只能從有審核的插件目錄安裝。
- **內建瀏覽器**：在網頁上登入後直接下載，cookie 和 UA 會一起交給下載器。

> 有兩個版本：App Store 上的「Indium SE」，和「完整版」。
> 主畫面顯示「Indium SE」和「Indium」，Bundle ID 是 `org.hujk.indium` 和 `org.hujk.indium.full`，
> 網址 scheme 是 `indium://`。
> 內建的官方插件目錄在 `https://indium-app.github.io/`，分 `se.json`（插件列表(SE)）和 `extra.json`（插件商店(Extra)）兩份清單，後者只有完整版有。

| 平台 | CPU | 安裝檔 | 說明 |
|---|---|---|---|
| iOS、iPadOS 17 起 | arm64 | IPA（未簽名） | 這份文件 |
| macOS 14 起 | arm64 | DMG | 這份文件 |
| Android 10 起 | arm64 | APK | [Android/README.md](Android/README.md) |
| Windows 10、11 | x64、arm64 | 安裝程式、可攜版 | [Windows/README.md](Windows/README.md) |
| Linux | x64、arm64 | Flatpak、deb、rpm、AppImage、tar.xz | [LinuxApp/README.md](LinuxApp/README.md) |

一份程式碼編出全部的平台：核心和 App 的邏輯是 Swift（`Packages/`），畫面在 Apple 上是 SwiftUI（`App/`），Android 是 Jetpack Compose（`Android/`），Windows 和 Linux 共用 Compose Multiplatform（[Desktop/README.md](Desktop/README.md)）。下面寫的功能，沒有特別說明的是 iPhone 版。

## v0.4 新增（alpha）

- **多語言**：App 有英文、繁體中文、簡體中文、日文、韓文、西班牙文、法文、德文、義大利文、葡萄牙文（巴西）和俄文，跟著系統的語言，也可以在 iOS 的「設定 → Indium → 語言」單獨改。插件可以附任意語言的翻譯。
- **改名成 Indium**：見上面。改了 Bundle ID，所以模擬器或手機上會是另一個 app，舊版的任務和插件不會帶過來。
- **授權**：整個專案改用 GPLv3，加上允許經由 App Store 發佈的附加許可。設定的「開放原始碼授權」第一項是本 app。
- **Indium SE 不含 BitTorrent**：BT 只在完整版。兩個版本是兩個 target，Indium SE 的執行檔不連結 libtorrent；
  在 Indium SE 貼磁力連結，和其他沒有引擎認得的連結一樣，顯示未知的 URL Scheme。
- **完整版**：預計試著上歐盟的 AltStore PAL。比 Indium SE 多了可以自己管理的更新源、官方的插件商店(Extra)（`extra.json`）、BitTorrent、ed2k、從資料夾安裝插件。
- **資料夾任務**：一個連結解析出多個檔案時是一個任務，點進去看裡面的檔案，每個檔案各自選引擎。
  可以全部暫停、全部繼續、移除（保留檔案，或連檔案一起刪）。同一個連結解析兩次，會放在不同的資料夾。
- **下載路徑**：可以選子資料夾當分類，每個引擎記住上次的選擇；現有任務的資料夾不能選，免得刪除那個任務時一起刪掉。
- **下載到外接硬碟**：也可以選 App 外面的資料夾，沒抓完的檔案直接寫在那裡，不佔手機空間；硬碟拔掉時任務停下來等，接回來自動繼續。
- **速度和剩餘時間**：所有引擎的任務都有。
- **插件解析失敗時顯示錯誤**：插件認領了網址卻解析失敗時，以前會改成直接下載那個網頁，現在顯示插件的錯誤。
- **選引擎改由任務協調器統一處理**：沒有引擎能下載的網址（例如 `ftp:`）在加入時就提示，不再變成一個馬上失敗的任務。
- **同時下載數**：設定 → 下載，可選 1、2、3、5、8、10 或不限（預設 5）。超過的任務顯示「排隊中」，前面的完成、暫停或失敗後自動開始。
  BT 任務也算在內，做種中的不算。
- **背景許可**（iOS 26 起）：開始 BT 任務時，向系統要求在背景繼續執行；系統會顯示進度，可以從那裡取消。
  BT 都下載完（只剩做種）就結束。iOS 17、18 和以前一樣，App 進背景時 BT 暫停，回前景自動繼續。
- **即時動態**：鎖定畫面和動態島顯示下載中的任務數、最新的任務和合計進度。設定 → 顯示下載進度可以關掉。
  拿到背景許可時系統會顯示自己的進度，這個就不顯示。
- **媒體播放器**：任務裡的影片和聲音可以直接播，不用等下載完；正在播的檔案最優先下載，下一個要播的第二。mkv、webm 這些系統不認得的格式也能播，可以選音軌和文字字幕。
- **子母畫面**：播放中的影片，或下載中的任務、進度和速度，可以浮在別的 App 上面。下載資訊的那個由下載頁右上角的按鈕打開；設定裡開了「子母畫面」，離開 App 時會自動打開。
- **插件格式第二版**：插件分成操作區（介面、瀏覽器）和引擎區（解析連結和檔案、下載），各區自己宣告權限。
- **Gopeed 擴充匯入時轉換**：Gopeed 擴充不用改，安裝時轉成第二版的任務型插件，原檔不動。
  官方 YouTube 擴充 2.0.1 經轉換後照常下載（模擬器實測）。
- **子任務**：插件的引擎可以請 App 的內建引擎替它下載，不會多一列任務，也不再問一次；App 進背景時照常下載，只有跑插件程式時需要前景。
  Gopeed 擴充的 `onStart` / `onError` / `onDone` 由共用的 `builtin/gopeed` 依安裝順序執行，下載就是它的子任務；`onResolve` 也和 Gopeed 一樣一個接一個。
- **插件的任務能開網頁、能問使用者**：引擎可以自己開看不到的網頁、接手插件瀏覽器的分頁，網頁裡找到的檔案直接交給子任務；
  中途也能跳出表單、網站或自己的頁面問使用者，拿到答案再繼續。沒在看那個任務時顯示「需要處理」並通知一次。
- **ed2k**（完整版）：貼上 `ed2k://` 的檔案連結就能下載，用 [njMule](https://github.com/njMule/njMule) 的引擎，支援伺服器和 Kad。只能在前景下載。
- **FFmpeg**：插件的引擎可以直接用 `ffmpeg` 和 `ffprobe`（`indium.ffmpeg`），合併、換容器、轉檔；H.264 和 HEVC 用系統的硬體編碼。Gopeed 擴充的 `merge` 能輸出 mkv、webm，也有 `convert`。
- **代理、偽裝成瀏覽器、不檢查憑證**：新增下載的「填其他參數」裡可以填，由 `builtin/libcurl` 下載（只能在前景）。插件和 Gopeed 擴充也能用（`__gopeed_setFingerprint`、`req.proxy`、`req.skipVerifyCert`）。
- **插件設定頁**：插件清單的設定按鈕打開 app 畫的設定頁：可以停用插件、填設定（密碼類的值存在 Keychain）、看插件要的權限和插件的紀錄。
  必填的設定沒填時，插件清單顯示「需要設定」。下載中的任務如果引擎有宣告選項或動作，顯示在任務詳細頁。
- **新建任務視窗**：
  - 一行一個連結，可以一次貼很多行；不是連結的行會標出來。同一個引擎的好幾行可以合併成一個任務，下載到同一個資料夾。
  - 「引擎」預設「自動」：每一行各自問認得它的引擎，插件和內建的一樣。也可以指定一個，清單只列出吃得下每一行的；選了插件就顯示它的新建任務欄位。
  - 引擎回了檔案清單的（相簿、BT 種子），列出來勾選要哪些。清單還沒出來也可以按「下載」，出來後再選。加入失敗的行留在視窗裡，附上錯誤。
  - 「打開檔案」：選一個檔案，照副檔名交給認得的引擎（完整版內建 `.torrent`、`.emulecollection`）。沒有引擎收檔案時不顯示。
  - 從別的 App 打開磁力連結、檔案或 `indium://add`，會打開這個視窗、填好內容，由你按下載。
- **一次建立是一個任務**：一個相簿、一堆合併的網址都是一列。每個任務同時下載的檔案有上限（設定 → 下載，預設 16）；有幾個檔案失敗時，重試只抓失敗的。
- **插件下架**：清單裡的每個插件可以設 `minimumVersion`，比它舊的版本不能再裝，設成 `inf` 就是下架。已經裝好的照常能用，App 會提醒並列出目錄寫的原因（`revocationReason`）。
  app 會記住每次拉到的清單，打開「插件管理」時重新拉，打開「插件」分頁時幾小時重新拉一次。上架過的插件不能從清單刪掉（範本的 CI 會擋）。
- **上限和解鎖**（只有 Indium SE）：免費時同時下載 3 個、還沒下載完的任務最多 3 個；App 內購買三檔，一次付費永久解鎖（初階：下載數:5 任務數:10；進階：下載數:10 任務數:不限；無限：兩個都不限）。
  完整版完全免費，沒有上限。
- **插件的瀏覽器和登入**：插件可以宣告一個有分頁的瀏覽器（預裝的「網頁下載」和「網頁媒體」）；登入視窗用插件自己的網站資料，
  解析時需要登入會自動打開，登入完自動重試。
- **嗅探和 HLS／DASH**：插件的瀏覽器可以掛本機代理，找出網頁裡的影片和音訊；HLS（含 AES-128）和 DASH 下載後存成 MP4。
  預裝插件「網頁媒體」（WebMedia，`App/PreinstalledPlugins/web-media`）就是這個，任務預設用網頁標題命名。
- **MSE 錄製**：網頁自己拼分段播放、找不到清單的影片，可以在「這一頁的媒體」打開錄製，存成 MP4（不重新編碼）。
  不支援有 DRM 的影片；中斷後不能續傳。在 iPhone 背景錄製要靠 iOS 26 的背景許可，還沒實測。
- **任務類型**：檔案、資料夾，或「完成時決定」：下載完只有一個檔案就只留那個檔案，兩個以上放進同名的資料夾。
  使用者取的名稱優先；沒有取的話，引擎可以在下載途中用 `setFileName` 取名。引擎只能寫自己的任務資料夾，不能建立符號連結。
- **不受信任的憑證**：插件的瀏覽器遇到自簽憑證會先警告，由你決定要不要繼續；只對那一張憑證有效，記 7 天。
- **WASM 環境**：引擎和守護進程可以是 WASI 0.3 的 component（Rust 的 `wasm32-wasip3`、Go 的 `componentize-go`；底下也可以用 0.2），用 Wasmtime 執行，iOS 上是直譯。
  檔案、socket、HTTP、TLS 都是 WASI 標準的，經過 App 的防火牆。範例「下載後解壓縮」（`Samples/indium-plugin-unpack`，Rust）。
- **守護進程型插件**：整個插件一個常駐的 runtime，吃新建任務視窗的輸入、跑所有任務、回答自己的頁面。
  範例「IPFS（示範）」（`Samples/indium-plugin-ipfs`）：從閘道下載 CAR，逐塊驗證後組回檔案。
- **Linux 環境**：守護進程型插件可以是一個 Linux 程式，在自己的容器裡跑（ish-arm64 的分支；Alpine 3.22.8，加上插件的 `overlay.zip`）。
  程式用 vsock 和 App 溝通，別的 App 連不到；宣告了就能用手機的硬體編解碼影片（`/dev/video0`、`/dev/video1`）。介面也可以由它自己回。範例「多連線下載（Linux 示範）」（`Samples/indium-plugin-linux-fetch`，Go）。
- **防火牆**：L3 比對解析後的 IP 和埠（連出去、連進來），L4 比對網域。App、每個插件、每個任務各有一份，格式一樣，每一份都放行才連得出去；BT 和 ed2k 也算。
  Indium SE 固定擋 5353 和 49152。細節和管不到的地方見 [docs/architecture.md](docs/architecture.md) 的「防火牆」。
- **插件從哪裡來**：插件目錄裡標明每個插件是從原始碼編譯、作者自己編譯（未核對原始碼），還是未公開原始碼。
  每一版都有作者簽章；App 記住第一次安裝時的作者，不是同一位作者簽的更新不會裝。
  怎麼上架見 [market-template/CONTRIBUTING.md](market-template/CONTRIBUTING.md)。
- **網站**：App 說明、插件目錄和插件開發者文件在 [indium-app.github.io](https://indium-app.github.io)，
  原始碼在 `indium-app/indium-app-website`。改了 `market-template/` 之後跑 `scripts/sync-website.sh` 複製過去。
- **插件管理**：「插件」分頁右上角。下拉更新清單、搜尋，已安裝的可以更新、停用、移除；還沒安裝的用搜尋找，
  或在設定打開「顯示未安裝的插件」一次列出來。
- **網頁上的安裝連結**：插件目錄的網頁上每個插件有「在 Indium 安裝」，打開 App 的插件目錄、停在那個插件，列出權限，由你按安裝。
  只認已經加入的插件目錄；連結本身不會加入新的目錄，也不會自己安裝。

## v0.3 新增

- **Gopeed 官方 YouTube 擴充可以直接用**：[monkeyWie/gopeed-extension-youtube](https://github.com/monkeyWie/gopeed-extension-youtube) 2.0.1 原檔不改就能下載影片和播放清單（實測：模擬器和 Mac 都下載成功，影音合併正確）。
- **Gopeed `runtime.webview`**：
  - 擴充可以開真正的網頁（WKWebView）：導覽、注入腳本、執行 JS、讀寫 cookie、等待元素、監聽網址變化和載入事件。
  - 不顯示的頁面（headless）在背後執行；要給使用者看的頁面（例如登入、人機驗證）以表單畫面跳出，使用者關掉時擴充會收到通知。
  - 每個插件有自己的網頁資料（cookie、localStorage），刪除插件時一起刪除。頁面只能開到插件網路權限允許的網站。
  - 和 Gopeed 的差別：`open()`、`execute()` 等一律回傳 Promise（Gopeed 有些是同步的），用 `await` 寫的擴充不受影響。
- **相容性修正**：
  - 網址規則改成和 Gopeed 一樣：只比對路徑（不含 query），結尾的 `/` 可有可無，所以 `*://www.youtube.com/watch/*` 會比對到 `/watch?v=…`。也支援 `magnet:` 規則。
  - `fetch` 的 `response.body` 是 `ReadableStream`（內容仍是整份下載完才交出）。
  - 合併影音時，修正 AVFoundation 把部分 fragmented MP4（YouTube、DASH）讀成兩倍長度的問題。
- **引擎交接**：`onStart` 才產生 blob 網址的任務，會從 URLSession 自動轉到插件串流引擎繼續下載。
- **解析結果是磁力連結或 .torrent 時**交給 libtorrent，一個種子一個任務。

## v0.2 新增

- **Gopeed 工作事件**：`onStart`、`onError`、`onDone` 都會執行。
  - 插件可以在開始前換成真正的下載連結，失敗後修正請求再重試（`ctx.task.continue()`）。
  - 背景 URLSession 的下載也會觸發。
- **Gopeed `runtime.blob` / `runtime.ffmpeg`**：
  - 插件可以自己產生檔案，例如把分開的影片和音訊合併成 MP4。
  - iOS 上沒有 FFmpeg，合併改用 AVFoundation，只支援 MP4（H.264 / HEVC / AAC 這類），不支援 WebM / MKV。
  - 這種檔案由新的「插件串流」引擎下載，只能在前景進行。
- **範例影音插件**：在開發用插件目錄，用來示範上面兩項（見「在模擬器上手動測試」）。
- **BitTorrent**（libtorrent 2.0）：
  - 支援磁力連結、.torrent 檔、.torrent 網址；在內建瀏覽器點磁力連結也會直接加入。
  - 一個種子是一個任務，下載完會自動做種，可以停止或繼續做種。
  - 參數在「插件」分頁的內建插件「BitTorrent」：速度上限、做種、分享率、同時下載數、連接埠、DHT 等，改了馬上生效。
    每個任務另外可以設速度上限、依序下載（邊下邊看）、下載完要不要做種、追加 tracker。
  - 只能在前景下載：進背景時暫停，回到前景再繼續。
  - 詳細頁顯示速度、peer 數、分享率，可以分享磁力連結。
  - 支援 HTTPS tracker 和 HTTPS web seed：內附 OpenSSL 和 Mozilla 根憑證清單，會驗證憑證。
- **設定 → 開放原始碼授權**：列出 libtorrent、Boost、OpenSSL、Mozilla CA 憑證、QuickJS-ng 的授權。
- **介面**：拿掉「市場」分頁，改成在「插件」分頁按 + 打開插件目錄（當時叫市場）；完整版的「從資料夾安裝」也移到這裡。

## v0.1 有什麼

- **下載列表**：
  - 每個任務顯示進度，可以暫停、繼續、刪除、分享。
  - 有引擎標籤，圖示表示能不能在背景下載。
  - 任務頁列出檔案：點資料夾進去，點檔案分享，長按可以在「檔案」App 裡顯示、重新命名、刪除；順序可以拖動。
- **任務類型**：
  - 一個任務是一個檔案，或一個資料夾（裡面多個檔案）。
  - 下載完的檔案存在 Documents，在「檔案」App 裡看得到。
- **新增下載**：
  - 貼上連結就能下載。
  - 有認得這個連結的插件時，先問它。
  - 也可以用 `indium://add?url=...` 從別的 App 叫進來（0.4 起會打開新建任務視窗，見上面）。
- **插件**：
  - 介面是網頁（WKWebView），每個插件的網頁資料互相隔離。
  - 插件的網頁經過操作邏輯連網和建立任務，都要先在 manifest 宣告權限（0.4 以前是 `window.host`）。
  - 設定表單由 App 依 manifest 自動產生。
- **預裝插件**：裝好 App 就有，之後和從官方插件目錄安裝的一樣，可以停用、移除、更新。
  - 「網頁下載」：有分頁的瀏覽器（瀏覽器由 App 畫）。網頁的哪些回應算下載由插件判斷，規則在插件的設定頁：標成附件、瀏覽器顯示不了、大於多少 MB、副檔名。
    下載前都會先打開新增下載視窗，取消就交回網頁。設定頁也可以清除網站資料與登入。
  - 「網頁媒體」：同樣的瀏覽器，另外找出網頁裡的影片和音訊。
- **Gopeed 相容**：四種事件都支援。JS 執行環境是 QuickJS-ng。
- **插件目錄**：
  - 索引用 Ed25519 簽章，插件包用 sha256 驗證。
  - 索引的序號只能往上加，可以防止被換回舊版。
  - 支援下架和撤銷（`minimumVersion`，附原因）。
  - 另附插件目錄範本 repo 和打包工具 `market-tool`。
- **兩種版本**：
  - Indium SE：只能用官方插件目錄的 `se.json`，不能從檔案安裝插件。
  - 完整版：「設定 → 更新源」一行一個，預裝 Indium 插件列表(SE)、Indium 插件商店(Extra)、未簽名插件（從資料夾或 `.user.js` 安裝）。
    三個地位相同，都可以刪除、停用、加回；別人的更新源貼上網址就能新增。刪除更新源，從它安裝的插件會變成「已下架」。

設計細節見 [docs/architecture.md](docs/architecture.md)，插件目錄的格式見 [docs/market.md](docs/market.md)。
程式註解和文件裡寫的「plan section」「規劃文件」，指的是沒有公開的設計筆記。

## 建置

這裡是 iPhone、iPad 和 Mac 版；其他平台見最上面的表。需要 Xcode 26 以上、[XcodeGen](https://github.com/yonaskolb/XcodeGen)，以及 cmake 和 ninja（`brew install cmake ninja`，編 libtorrent 和 libcurl 用）。完整版另外要 Rust（編 ed2k 引擎，要有 `aarch64-apple-ios` 和 `aarch64-apple-darwin` 這兩個 target）。

先編第三方的函式庫。來源的版本和 sha256 都寫死在腳本裡，沒有變更就直接跳過。

libcurl（兩個版本都要）：

```bash
scripts/build-curl.sh
```

FFmpeg 和它的編碼器（兩個版本都要，第一次大約 6 分鐘；另外要 `brew install pkgconf`）：

```bash
scripts/build-ffmpeg.sh
```

libtorrent 和 OpenSSL（只有完整版要，第一次大約 5 分鐘）：

```bash
scripts/build-libtorrent.sh
```

ed2k 引擎（只有完整版要）：

```bash
scripts/build-ed2k.sh
```

WASM 的執行核心（兩個版本都要；要 Rust，加上 `aarch64-apple-darwin`、`aarch64-apple-ios`、`aarch64-apple-ios-sim` 三個 target，第一次大約 4 分鐘）：

```bash
Wasm/build.sh
```

再產生 Xcode 專案：

```bash
xcodegen generate
```

```bash
open Indium.xcodeproj
```

| Scheme（target） | 版本類型 | 編譯條件 |
|---|---|---|
| `Indium-Full` | 完整版，含 BitTorrent 和 ed2k | `FULL_BUILD`、`HAS_BITTORRENT`、`HAS_ED2K` |
| `Indium-Store` | Indium SE（App Store），兩個都不含 | `STORE_BUILD` |
| `Indium-Mac-Full` | Mac 的完整版；插件的程式編成機器碼執行 | 同 `Indium-Full` |
| `Indium-Mac-Store` | Mac 的 Indium SE（沙盒） | 同 `Indium-Store` |

在命令列建置：

```bash
xcodebuild -project Indium.xcodeproj -scheme Indium-Full -destination 'generic/platform=iOS Simulator' build
```

Mac 版要用自己的開發者憑證簽名（Xcode 的 Signing 選自己的 Team），不要用「Sign to Run Locally」：那樣每次編譯都算另一個 App，macOS 會每次重問權限。

iPhone、iPad 完整版的未簽名 IPA（給 AltStore 或自己簽名的人）：`scripts/build-ipa.sh [輸出資料夾]`。

Mac 完整版的 DMG：`scripts/build-dmg.sh [輸出資料夾]`。給別人用要鑰匙圈裡有「Developer ID Application」憑證，並用 `NOTARY=設定檔名稱`（或 `NOTARY_KEY` 加兩個編號，見腳本開頭）送公證；
只在自己的 Mac 上試就加 `TEST=1`，用開發憑證簽，檔名會多一個 `-test`。

## 測試

`DMKit` 是跨平台的 core，在 Mac 或 Linux 上都能測試：

```bash
cd Packages/DMKit && swift test
```

- 在 Mac 上用 Docker 跑 Linux 版的測試（不掛載目錄，把套件用 tar 傳進容器）：

```bash
cd Packages/DMKit && COPYFILE_DISABLE=1 tar --no-xattrs --exclude .build -cf - . | docker run --rm -i swift:6.4-noble bash -c 'mkdir /src && tar -C /src -xf - && cd /src && swift test --scratch-path /build'
```

- 經過網路的測試連到測試自己開的本機伺服器（`DMTestSupport`），Linux 上也會跑。只有一個略過：Linux 的 URLSession 沒有閒置逾時，那個案例改由 libcurl 測。

`DMCurl` 是 HTTP 用戶端接口的 libcurl 實作：iOS 上給帶代理、指紋的請求用，其他平台是主要的 HTTP 用戶端。它和 DMKit 跑同一套接口和下載引擎的測試（Mac 上要先跑 `scripts/build-curl.sh`）：

```bash
cd Packages/DMCurl && swift test
```

- Linux 上要一起把 DMKit 傳進容器（swift 的映像檔已經有 libcurl 的標頭）：

```bash
cd Packages && COPYFILE_DISABLE=1 tar --no-xattrs --exclude .build -cf - DMKit DMCurl | docker run --rm -i swift:6.4-noble bash -c 'mkdir /src && tar -C /src -xf - && cd /src/DMCurl && swift test --scratch-path /build'
```

`DMMedia` 是媒體核心，測試用真的 FFmpeg（先跑 `scripts/build-ffmpeg.sh`）；`Ed2kKit` 也一樣（`scripts/build-ed2k.sh`）：

```bash
cd Packages/DMMedia && swift test
```

`DMApple` 是 Apple 轉接層（URLSession 引擎、WKWebView），只能在 Mac 上測試：

```bash
cd Packages/DMApple && swift test
```

- webview 的測試會在 Mac 上開真的 WKWebView，連到 python3 架的本機測試網站。
- 用 Gopeed 官方 YouTube 擴充實際下載一支影片（需要網路，預設跳過）：

```bash
git clone --depth 1 https://github.com/monkeyWie/gopeed-extension-youtube /tmp/yt
```

```bash
cd Packages/DMApple && DMKIT_YOUTUBE_EXTENSION=/tmp/yt swift test --filter YouTubeExtensionTests
```

- 用插件目錄組織 fork 的五個 Gopeed 擴充實際解析和下載（需要網路，預設跳過）。範例網址可以用 `DMKIT_TWITTER_URL`、`DMKIT_PIXIV_URL` 這類變數換掉：

```bash
for r in youtube twitter pixiv telegram baiduwp; do git clone --depth 1 https://github.com/indium-app/gopeed-extension-$r /tmp/forks/$r; done
```

```bash
cd Packages/DMApple && DMKIT_GOPEED_FORKS=/tmp/forks swift test --filter GopeedForkTests
```

BitTorrent 引擎的測試在本機開兩個 libtorrent session 互傳，不需要網路。HTTPS tracker 和 web seed 的測試需要 python3：

```bash
cd Packages/TorrentKit && swift test
```

Indium SE 的購買用 Apple 的本機測試商店測，在模擬器上跑：

```bash
xcodebuild test -project Indium.xcodeproj -scheme Indium-Store -destination 'platform=iOS Simulator,name=iPhone Air' CODE_SIGN_IDENTITY=-
```

- App 剛裝進那台模擬器後的第一次一定失敗（紀錄有 `missingCertificate`）：測試商店還沒準備好憑證。再跑一次就好。

### 在模擬器上手動測試

先在 Mac 上啟動本機測試伺服器，模擬器連得到 Mac 的 localhost：

```bash
Samples/dev-server/serve.sh
```

這個伺服器提供：

- **開發用插件目錄**：用本機開發金鑰簽章，裡面有三個插件（範例解析器、範例影音、測試插件）。到「設定 → 更新源 → +」，貼上 serve.sh 印出的網址。
- **範例解析器的測試網址**：`http://localhost:8765/album/<名稱>`。先到「插件 → 管理」從開發用插件目錄安裝「範例解析器」，再新增這個網址的下載。
- **範例影音插件的測試網址**：`http://localhost:8765/show/<名稱>`。先到「插件 → 管理」從開發用插件目錄安裝「範例影音」，再新增這個網址的下載。會得到一個資料夾，裡面有：
  - `影片.mp4`：插件把伺服器上分開的影片和音訊（用 ffmpeg 產生的測試畫面和音調）合併成一個檔案。
  - `附件.bin`：`onStart` 先取得一個過期的簽章連結，伺服器回 403；`onError` 換新 token 後重試成功。
- **像 YouTube 擴充的情況**：`http://localhost:8765/clip/<名稱>`，同樣由「範例影音」處理。解析時只回傳網頁網址，`onStart` 才產生合併影片的 blob 網址，所以這個任務一開始就交給「範例影音」自己的引擎。
- **瀏覽器下載測試頁**：`http://localhost:8765/downloads.html`，包含三種下載：
  - 需要登入 cookie 的檔案
  - 瀏覽器無法顯示的二進位檔
  - 網頁用 JS 產生的 blob 檔案

  伺服器會把每次下載帶的 Cookie、UA、Referer 印在終端機上。

### 測試 BitTorrent

用 `bt-seed` 在 Mac 上做種，它會印出含 `x.pe=127.0.0.1:<port>` 的磁力連結，模擬器打開這個連結就會連到它：

```bash
cd Packages/TorrentKit && swift run bt-seed ~/Movies/test.mp4 --port 6881
```

- 要測 .torrent 檔：加上 `--tracker http://localhost:8765/announce --torrent ../../Samples/dev-server/www/files/test.torrent`（路徑相對於 `Packages/TorrentKit`）。開發用伺服器有一個極簡的 tracker，App 從 `http://localhost:8765/files/test.torrent` 加入後，會經由它找到 bt-seed。
- 要測 HTTPS web seed：加上 `--web-seed <https 網址>`，網址的內容要和做種的檔案相同。詳見 [TorrentKit/README.md](Packages/TorrentKit/README.md)。
- 已知狀況：曾經遇過 App 重新啟動後，同一個 bt-seed 不再接受 App 的連線，原因還沒查到。重開 bt-seed 就好。

### 測試 Mac 版

先開測試用的網站，再跑：

```bash
python3 -I AppTests/Site/serve.py 8791
```

```bash
TEST_RUNNER_CFFIXED_USER_HOME=/tmp/indium-home TEST_RUNNER_INDIUM_SITE=http://127.0.0.1.nip.io:8791/ xcodebuild test -project Indium.xcodeproj -scheme Indium-Mac-Full -destination 'platform=macOS,arch=arm64' -testLanguage en
```

- App 會開真的視窗，測試在它自己裡面按。它認的是英文的字，所以要 `-testLanguage en`。資料放在 `CFFIXED_USER_HOME`；沒設就略過，不會動到你的資料。
- Indium SE 是 `Indium-Mac-Store`，在沙盒裡跑，不用設 `CFFIXED_USER_HOME`。
- 加上 `TEST_RUNNER_INDIUM_SHOTS=<資料夾>` 會存下畫面。`testLinux` 要裝 Go。
- `QuitTests` 要分兩次跑（`testStops`，再用同一份資料跑 `testGoesOn`），加上 `TEST_RUNNER_INDIUM_QUIT=1`。

### 檢查翻譯

iOS 和 Mac 的兩個版本都編譯過之後跑，漏翻的、多餘的、代換的值對不上的都會列出來：

```bash
python3 -I scripts/check-localization.py --derived Vendor/scratch/dd-Indium-Full-sim --derived Vendor/scratch/dd-Indium-Store-sim \
  --derived Vendor/scratch/dd-Indium-Mac-Full --derived Vendor/scratch/dd-Indium-Mac-Store
```

- `--derived` 是 `xcodebuild -derivedDataPath` 的資料夾。`--missing` 把漏翻的和它在哪裡印成 JSON，`--write` 把新的句子加進翻譯表，翻譯留給你填。
- 要多一種語言：`Translations/App/Localizable.xcstrings`、`Translations/App/InfoPlist.xcstrings`、`Translations/Widgets/Localizable.xcstrings` 各加一種，
  `project.yml` 的 `CFBundleLocalizations` 加上代碼，內建和預裝的插件各加一個 `locales/<語言>.json`。
- 程式裡怎麼寫，見 [docs/architecture.md](docs/architecture.md)「多語言」。

翻譯資料夾以外的程式碼只能有 ASCII 字元，這個腳本檢查：

```bash
python3 -I scripts/check-ascii.py
```

### 檢查畫面

畫面不能認得任何一個引擎（見 [docs/architecture.md](docs/architecture.md)「任務和引擎的接口」），這個腳本檢查：

```bash
python3 -I scripts/check-interface.py
```

### 從其他 App 叫進來

| 連結 | 作用 |
|---|---|
| `indium://add?url=<網址>` | 打開新建任務視窗，填好這個網址；可以帶多個 `url=`，一個一行 |
| `indium://browse?url=<網址>` | 在「網頁下載」的瀏覽器開一個新分頁；沒有它就用別的插件的瀏覽器 |
| `indium://install?list=<清單網址>&id=<插件 id>` | 打開「插件管理」，停在這個插件（網頁上的「在 Indium 安裝」） |
| `indium://source?url=<更新源網址>` | 打開「新增更新源」，填好網址（完整版；網頁上的「加入更新源」） |
| `magnet:?xt=…` | 打開新建任務視窗，填好這個磁力連結（完整版） |

## 尚未完成

- **Gopeed 相容層**：
  - `fetch` 會先把整個回應下載完（上限 64 MB），`response.body` 不是邊下載邊讀。
  - 插件產生的檔案（blob 網址）在 App 重開後失效，要靠插件在 `onStart` 重新建立。
  - 從插件目錄安裝的插件包要自帶 `plugin.json`，裡面的 id 要等於插件目錄上的 id。從資料夾安裝（完整版）可以只有 `manifest.json`。
- **執行環境**：JS（QuickJS）、WASM（WASI 0.3 和 0.2 的 component，沒有執行緒；iOS 上是直譯）、Linux（只有守護進程型）。沒有 Python。
  第一版插件格式的 `backend`、`engine` 只定義了格式，要執行程式請用第二版。
- **Linux 環境**：
  - 映像檔只有 Alpine 3.22.8；白名單寫在 App 裡，還沒放進插件目錄索引。
  - 實機上沒有多播的 entitlement，iOS 本身會擋多播，防火牆放行 5353 也送不出去。
  - 容器沒有記憶體、CPU 上限。容器看不到別的容器的程式，也不能掛載資料夾；但所有容器在同一個行程裡，模擬器本身的漏洞仍可能突破隔離。
  - 用的 ish-arm64 分支（GPLv3）公開在 [iemu-app/ish-arm64](https://github.com/iemu-app/ish-arm64/tree/2afb4fbf95cd08524911ba98eb062f7bdab28757) 的 `master`，改了分支要一起更新這個連結。
- **ed2k**：只能在前景下載；只收檔案連結，不收伺服器連結和搜尋。
- **BitTorrent**：
  - 只能在前景下載和做種。
  - HTTPS 只信任內附的 Mozilla 根憑證清單，使用者自己安裝的根憑證不算。SSL 種子還沒有介面。
  - BitTorrent 已定只放完整版（2026-12-20）。
  - App 內含 OpenSSL：送審時的加密出口問題要照實回答。OpenSSL 和 CA 清單都要定期更新（`scripts/build-libtorrent.sh`、`scripts/update-ca-bundle.sh`）。
- **上傳**：還沒做。
- **插件目錄**：
  - 官方插件目錄 2026-12-22 上線，目前有預裝的兩個插件「網頁下載」和「網頁媒體」（原始碼在 `App/PreinstalledPlugins`），以及 Extra 裡的「測試插件」（`Samples/indium-plugin-hello`）。
  - 安裝連結用的是 `indium://`；規劃中的通用連結（`https://indium-app.github.io/install/…`）要等插件目錄的網站上線。
  - 被撤銷或下架的插件只是不能再裝，已安裝的照常執行並提醒。撤銷清單在打開「插件管理」或「插件」分頁時更新，App 啟動時不主動拉。
  - 詳見 [docs/market.md](docs/market.md) 的「用戶端檢查」。
- **瀏覽器**：
  - 沒有經過本機代理的網頁（例如 localhost），下載會請求兩次：WebView 一次，App 再一次。經過代理的只有一次。
  - WebKit 引擎的下載（`blob:`、`data:`）不能暫停或續傳，中斷後要回到網頁重新下載。

## 平台

一份程式碼，五個平台。共用的部分在 `Packages/`；每個平台只有畫面和接上系統的部分是自己的。

| 平台 | 在哪裡 | 畫面 | 怎麼編 |
|---|---|---|---|
| iOS、iPadOS、macOS | `App/` | SwiftUI | 下面的「建置」 |
| Windows | `Desktop/`、`Windows/` | Compose Multiplatform | [Windows/README.md](Windows/README.md) |
| Linux | `Desktop/`、`LinuxApp/` | 同上 | [LinuxApp/README.md](LinuxApp/README.md) |
| Android | `Android/` | Jetpack Compose | [Android/README.md](Android/README.md) |

Windows、Linux、Android 版還在開發，沒有發佈。

## 目錄

```
App/                 App 的畫面，和接上 Apple 系統的部分（SwiftUI）
  UI/                iPhone、iPad、Mac 共用的畫面
  iOS/、Mac/         各自的畫面和視窗
  Apple/             三個都用的系統功能（ApplePlatform、購買、播放檔案）
  BuiltinPlugins/    內建引擎的設定（BitTorrent、ed2k）
  PreinstalledPlugins/  預裝插件（網頁下載、網頁媒體）
  Licenses/          第三方授權文字
AppTests/            在 App 裡面跑的測試（Mac 的視窗、沙盒、購買）
Packages/DMApp/      App 裡和平台無關的邏輯
  Core/              任務、插件、插件目錄、代理、帳號、MSE 錄製
  Window/            一個視窗的零件：瀏覽器、新建任務的表單、詢問
  Mobile/、Desktop/  單視窗的殼（iPhone、iPad）、多視窗的殼（Mac）
Desktop/             Windows 和 Linux 共用的 App：App/（畫面，Kotlin）、Core/（Swift）
Windows/、LinuxApp/  各自的建置腳本和測試。LinuxApp 是 Linux 版的 App，Linux/ 是插件用的 Linux 環境
Android/             Android 版：app/（畫面，Kotlin）、Core/（Swift）、建置腳本
Packages/TorrentKit/ BitTorrent 引擎（libtorrent + C bridge）、bt-seed 測試工具
Packages/Ed2kKit/    ed2k 引擎（njMule 的 Rust 引擎 + C bridge）
Packages/DMCurl/     libcurl 實作的 HTTP 用戶端
Packages/DMMedia/    媒體核心：FFmpeg 的 ffmpeg 和 ffprobe
Packages/NativeGate/ 自己開檔、自己連線的函式庫要過的關卡
scripts/             編第三方函式庫的腳本、check-localization.py、trace-crash.py（閃退紀錄查函式）、update-ca-bundle.sh
Linux/               Linux 環境裡只有 Indium 用的部分（C：橋接層、容器的檔案系統、影片裝置）和 build.sh（編 ish-arm64 分支，產生 xcframework）
Wasm/                程式和 App 之間的函式（wit/indium.wit）、WASM 的執行核心（host，Rust）和 build.sh（產生 xcframework）
Vendor/              編好的 xcframework 和下載快取（不進 git）
Packages/DMKit/      跨平台的 core（五個平台都能測試）
  Sources/DMCore     任務、插件 manifest、權限、傳輸引擎的接口
  Sources/CQuickJS   quickjs-ng（MIT）
  Sources/DMRuntime  JS 執行環境、Gopeed 相容層、網頁和媒體的接口、守護進程
  Sources/DMWasm     WASM 環境（Wasmtime）、腳本的底層連線
  Sources/DMSniff    本機代理的接口，和各平台一樣的部分
  Sources/DMLinux    Linux 環境（容器、映像檔、和程式的通訊）
  Binaries/          Linux/build.sh、Wasm/build.sh 產生的 xcframework
  Sources/DMMarket   插件目錄索引、簽章、插件包
  Sources/market-tool  插件目錄工具（作者的 publish；商店的檢查、建索引、簽章）
Packages/DMApple/    Apple 轉接層：URLSession 背景引擎、WKWebView 頁面
Packages/DMWebView2/、DMWebKitGTK/  Windows 和 Linux 的網頁引擎
Packages/DMSockets/  本機代理的連線和 TLS，給沒有 Network.framework 的平台
Packages/DMCurl/     HTTP 引擎（libcurl）
Packages/DMMedia/    FFmpeg、播放用的串流、Linux 環境的影片裝置
Packages/NativeGate/ 原生函式庫碰檔案和連線都經過這裡
market-template/     插件目錄 repo 範本（含 CI、上架說明、架設說明）
Translations/        App 和小工具的翻譯（插件的在各自的 locales/）
Samples/             範例插件、開發用伺服器（dev-server）
docs/                設計文件：architecture（現況）、market（插件目錄的格式）、gopeed-extension-api
Experiments/         規劃用的小實驗，不屬於 App
  WebProxyProbe/         本機代理看不看得到 <video> 和 HLS 的請求；能不能把進行中的請求直接存成下載
  WebViewIsolationProbe/ 插件介面、注入腳本、第三方網頁之間的隔離
  WebDownloadProbe/      網頁裡的表單、blob:、data: 下載，app 拿得到什麼
```

## 插件格式（plugin.json）

```json
{
  "id": "hello",
  "name": "Sample Plug-in",
  "language": "en",
  "version": "0.2.0",
  "type": "task",
  "operation": {
    "env": "js",
    "entry": "operation.js",
    "pages": [{ "id": "main", "entry": "index.html" }],
    "permissions": { "network": ["*.example.com"], "tasks": true }
  },
  "settings": [{ "name": "folder", "title": "Folder name", "type": "string", "value": "Downloads" }]
}
```

- 其他語言的文字放 `locales/<語言>.json`，例如 `locales/zh-Hant.json`。
- 主畫面有三種：自己的網頁（`pages` 寫 `entry`）、一個網站（`pages` 寫 `url`）、有分頁的瀏覽器（`browser`）。
- 完整的格式（操作區、引擎區、守護進程、附加腳本）見 [docs/architecture.md](docs/architecture.md)「插件」。
- 完整版可以直接安裝一個只有 `manifest.json` 的 Gopeed 擴充資料夾。這種情況下 App 每次載入時照 `manifest.json` 推出插件資訊（不寫檔）：id 是 `作者.名稱`，網路權限全開，可以建立任務，並標示為「本機・未審核」。

## 授權

- 本專案以 [GNU GPL 第 3 版](LICENSE) 授權，另外附加允許經由 App Store 這類商店發佈的許可（[LICENSE.APPSTORE.md](LICENSE.APPSTORE.md)），以及插件可以用任何授權、包括閉源的許可（[LICENSE.PLUGINS.md](LICENSE.PLUGINS.md)）。附加許可只涵蓋本專案自己的程式碼；第三方元件照各自的授權。
- `Packages/DMKit/Sources/CQuickJS` 是 quickjs-ng，採用 MIT 授權，授權條款見該資料夾。
- BitTorrent 引擎使用 libtorrent（BSD 3-Clause）、Boost 標頭（Boost Software License 1.0）和 OpenSSL（Apache License 2.0），並附上 Mozilla 的根憑證清單（MPL 2.0）。發佈 App 時必須附上它們的授權文字，App 的「設定 → 開放原始碼授權」裡已經有（`App/Licenses/`）。
- FFmpeg 9.1 用 LGPL 2.1 的組合，做成獨立的動態 framework，和 libvpx（BSD）、Opus（BSD）、LAME（LGPL 2）一起；改了哪些地方、怎麼編，都在 `Packages/DMMedia/Bridge` 和 `scripts/build-ffmpeg.sh`。
- libcurl 是 curl-impersonate（MIT）改過的 curl，加上 BoringSSL（Apache License 2.0）、nghttp2（MIT）、Brotli（MIT）、Zstandard（BSD）。
- ed2k 引擎是 njMule（GPL 第 3 版或更新的版本），只有完整版有；改動在 `Packages/Ed2kKit/patch`。
- Linux 環境用 iSH 的 ish-arm64 分支（GPLv3，另附 `LICENSE.IOS` 允許經由 App Store 發佈）；分支的原始碼在 [iemu-app/ish-arm64](https://github.com/iemu-app/ish-arm64/tree/2afb4fbf95cd08524911ba98eb062f7bdab28757)，repo 裡的 `Packages/DMKit/Binaries` 就是從那個 commit 編出來的（`Linux/build.sh`，用 `ISH_SRC` 指定位置）。
- WASM 環境用 Wasmtime（Apache License 2.0 加 LLVM 例外）、rustls、Tokio 和它們用到的 Rust 函式庫（MIT、Apache License 2.0、BSD、ISC 等），
  版本固定在 `Wasm/host/Cargo.lock`，授權文字由 `Wasm/licenses.py` 收集。
- Gopeed 擴充的程式碼不在本 repo 裡。相容層是依照 Gopeed 公開的 API 自己實作的，沒有使用 Gopeed 的程式碼（Gopeed 採 GPLv3）。
