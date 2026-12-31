# Android 版（和其他平台的核心）

這份文件記移植的做法和進度。設計在 `docs/`；每一節標明哪些是使用者定的，哪些是這份文件補的、還沒確認。

## 在哪裡編、在哪裡跑

使用者定的（2026-12-25）：

- SDK、NDK、Swift 工具鏈、gradle 都在 Linux 的開發機上。Mac 上只有模擬器和系統映像，跑 arm64。
- Mac 上的資料一律放 DATA 磁碟，不放系統碟。

這份文件補的：

- 三個 arm64 模擬器：Android 10（最低版本）、16、17。平常用 16，另外兩個測新舊差異。
- 只出 arm64。Linux 環境和影片函式庫只有 arm64 版，手機也沒有別的。
- 最低版本先用 API 29 編（`ANDROID_MIN`），還沒定案。
- 版本號直接讀 `project.yml`：核心和 iPhone 版同一個，插件目錄用它決定插件能不能裝。

| 腳本（`Android/scripts/`） | 在哪跑 | 做什麼 |
|---|---|---|
| `env.sh` | Mac | 開工前載入。工具寫的檔案全部進 `.scratch/`，包括 Foundation 的暫存資料夾 |
| `test-mac.sh` | Mac | DMKit、DMCurl 的 macOS 測試，各組同時跑 |
| `test-android.sh` | Mac | 從開發機抓測試程式，放進模擬器跑 |
| `test-tools.sh` | Mac | 把 Go、tar、zip 和一個小的 openssl 放進模擬器：測試會當場編小程式、開 TLS 伺服器。每個模擬器一次 |
| `test-web.sh` | Mac | 在 app 裡跑共用的網頁引擎測試 |
| `test-files.sh` | Mac | 在 app 裡測使用者選的資料夾；加 `card` 測記憶卡上的 |
| `setup-linux.sh` | 開發機 | 裝工具鏈，每個下載都核對簽章或雜湊 |
| `fetch-sources.sh` | 開發機 | 下載其他腳本不會自己抓的原始碼，每個都核對雜湊 |
| `build-core.sh` | 開發機 | 編一個套件的 Android 版和測試 |
| `build-libraries.sh` | 開發機 | 依序編下面全部的函式庫，沒變的不重編 |
| `build-curl.sh` | 開發機 | `libindiumcurl.so`：libcurl，加上本機代理用的 TLS 和解壓縮（`Packages/DMSockets/Sources/CTLS`，用裡面的 BoringSSL） |
| `build-ffmpeg.sh` | 開發機 | `libindiumffmpeg.so`：ffmpeg、ffprobe |
| `build-libtorrent.sh` | 開發機 | `libindiumtorrent.so`：libtorrent、OpenSSL、C 橋接 |
| `build-wasm.sh` | 開發機 | `libindium_wasm.so`：Wasmtime（`Wasm/host`） |
| `build-ed2k.sh` | 開發機 | `libindiumed2k.so`：njMule，和 Apple 版同一個 commit、同一份修改 |
| `rust.sh` | 開發機 | 上面兩個共用的編譯設定 |
| `build-runtime.sh` | 開發機 | `libindium_linux.so`（Linux 環境）、`libindium_media.so`（它的影片裝置） |
| `rust-licenses.py` | 開發機 | 收集只有 Android 才用到的 Rust 套件的授權 |
| `test-linux.sh` | 開發機 | 同一份測試在 Linux 上跑 |
| `build-library.sh` | 開發機 | 編 `libIndium.so`（`Core/`），連同上面的函式庫放好 |
| `build-app.sh` | 開發機 | 編 `libIndium.so` 和 APK |
| `build-release.sh` | 開發機 | 在新資料夾裡從頭編發佈版，函式庫也全部重編 |
| `compare.sh` | 都可以 | 列出兩個 APK 裡不同的檔案，不看簽章 |
| `symbols.py` | Mac | 從 Lucide 產生圖示（`ui/Symbols.kt`） |

### 從頭編

開發機上所有東西都在一個資料夾裡（`INDIUM_HOME`），原始碼在它的 `src/`。

1. 把 repo 傳過去（在 Mac 上）。開發機的位址放在 `.scratch/machines`（`LINUX=…`），不進 git。

   ```bash
   rsync -a --delete --exclude .git --exclude .scratch --exclude Vendor --exclude '.build*' --exclude Android/app/build ./ "$LINUX:<INDIUM_HOME>/src/"
   ```
2. 用 apt 裝系統套件（清單在 `setup-linux.sh` 開頭），再跑 `setup-linux.sh`。
3. `fetch-sources.sh`，下載：

   | 放在 | 內容 | 版本在 |
   |---|---|---|
   | `downloads/media` | FFmpeg、LAME、libvpx、Opus、dav1d、OpenH264、Kvazaar | `scripts/build-ffmpeg.sh`、`Packages/DMMedia/build-platform.sh` |
   | `downloads/torrent` | libtorrent、Boost、OpenSSL | `scripts/libtorrent-source.sh` |
   | `downloads/sqlite` | `sqlite3.c`、`sqlite3.h` | SQLite 的 amalgamation，和 Windows 版同一份（`Windows/scripts/build-linux.sh`）。sqlite.org 沒有這一版，從 Android 的原始碼拿 |
   | `ish-arm64` | Linux 環境的核心（自己的 fork） | `App/Licenses/ish.txt`，和 Apple 版的函式庫同一個 commit，現在是 `2afb4fbf` |

4. `build-libraries.sh`，再 `build-app.sh arm64 debug` 或 `release`。要發佈的用 `build-release.sh <新資料夾>`。

- libcurl 和 njMule 的原始碼、Rust 的 crate、Swift 和 Gradle 的套件會自己下載，版本都釘住了。
- 發佈版不管在哪個資料夾、什麼時候編，出來的 APK 每個位元組都一樣。
- 發佈版用 `apksigner` 簽名時要加 `--alignment-preserved true`。不加的話它會重排 APK 的內容，簽章就套不到別人重編的 APK 上。`build-app.sh` 出來的已經對齊好了，不用再跑 `zipalign`。
- 合併進來的修改動到 `Linux/`、`Packages/DMMedia/Bridge` 時要重跑 `build-runtime.sh`，不然影片裝置的測試會失敗。
- 發佈版的 APK 沒有簽名；要裝到模擬器上試，用 `apksigner` 加除錯金鑰。

## 測試（Android 那欄是 2026-12-30，0.4.0；其他是 2026-12-27）

Swift 6.4.4，NDK r30。Android 的數字是 Android 16，Android 10 也一樣；失敗都是 0。

| | macOS | Linux x86_64 | Android arm64 |
|---|---|---|---|
| DMKit（含 WASM 插件） | 595 個，略過 17 | 541 個，略過 29（沒有 WASM） | 658 個，略過 23 |
| DMCurl | 39 個，略過 1 | 38 個，略過 1 | 43 個，略過 1 |
| DMMedia（FFmpeg、影片裝置） | 22 個（12-26） | 沒有函式庫 | 19 個 |
| TorrentKit | 52 個，略過 1（12-29） | 沒有函式庫 | 50 個 |
| Ed2kKit | 8 個，略過 1（12-26） | 沒有函式庫 | 8 個，略過 1 |
| DMSockets（本機代理） | 在 DMApple 裡 | 23 個，略過 1 | 23 個，略過 3 |
| DMApple | 123 個，略過 8（12-26） | | |

iPhone 完整版、iPhone 精簡版、Mac 完整版都編得過。Linux arm64 這次沒有重跑。

- 開發機的硬碟忙的時候，DMCurl 有幾個測試會逾時（時限 8 到 15 秒）。閒下來重跑就會過。
- `INDIUM_ONLINE=1` 多測一個真的網站，`INDIUM_TRANSLATE=1` 讓插件編成機器碼跑（app 就是這樣）。
- 網頁引擎的共用測試在 WebView 149（Android 17）12 個全過；WebView 133（Android 16）過 11 個，沒過的是「腳本各有自己的環境」，見下面。
- 五組測試同時跑時模擬器很擠，和時間有關的測試偶爾會失敗，單獨重跑會過。Linux 上也有：`testDeletingATaskTakesItsRecordAndParts` 大約六次一次。
- macOS 的 `testAQuestionThatIsTakenBackLeavesNothing`（TorrentKit）在 2026-12-26 卡住過一次，原因沒查出來：之後同樣的情境跑了約一千次都沒再發生。現在它 30 秒沒有答案就會失敗，並印出在等什麼。

## App

照 iOS 版（`Packages/DMApp` 的 Core、Window、Mobile，和 `App/iOS`、`App/UI` 的畫面）移植。

使用者定的（2026-12-26）：

- iOS 版是 Android 的藍本；接口以 iOS 為主。兩邊要長得一樣或很像。
- 畫面用 Compose 加 Compose-HIG。
- 網頁先用系統 WebView，不行才內嵌 Cefrium。
- 套件名稱是 `org.hujk.indium`（2026-12-29）。第一次公開之後就不能再改。iOS 完整版用的是 `org.hujk.indium.full`。

```
app/（Kotlin）      畫面（Compose）、WebView、背景工作、檔案 app、密鑰
   │  JSON：畫面的內容往上，使用者做的事往下
Core/（Swift）      Bridge、Screens、Pages、Web、Commands；AndroidPlatform（Platform）、Surroundings（MobileSurroundings）
   │
Packages/DMApp      共用的 app（連結進 Core/，和 Apple 的 target 一樣直接編）
```

這份文件補的，還沒確認：

- **橋接只有兩個函式**：`Core.receive`（Kotlin 到 Swift）和 `Core.call`（Swift 到 Kotlin），名稱加 JSON。不用 swift-java。
- **Android 的主執行緒就是 Swift 的主執行緒**：libdispatch 的主佇列接在 `Looper` 上（`Core/Sources/CIndiumAndroid/bridge.c`）。
- **每個畫面是一個值**（`Screens.swift`）。讀到的東西變了就重算，內容不同才送出去。
- **設定、插件、提問這類一列一列的頁面由 Swift 描述**（群組、列、動作），Kotlin 只有一份畫法（`ui/Form.kt`）。加一頁不用動 Kotlin。
  頁面和桌面版共用，在 `Packages/DMApp/Sources/DMApp/Rows`；手機自己的只有設定的第一頁、選資料夾和頁面開在哪裡（`Core/…/Pages`）。
- **背景下載**：Android 14 起用使用者發起的資料傳輸工作，更舊的用 dataSync 前景服務。app 在畫面上而且有東西在下載時才申請。
- **檔案存在 app 自己的空間**，系統的「檔案」app 裡有一個 Indium（`DownloadsProvider`），和 iOS 一樣。目前唯讀。
- **選 app 外面的資料夾不用任何權限**：系統只授權選到的那一個。引擎照舊用路徑，`Core/Sources/CIndiumAndroid/files.c` 把它接到 `content://`（`docs/architecture.md`「Android 上使用者選的資料夾」）。
  記憶卡只在 Android 16 的模擬器試過：Android 10 的模擬器掛不上虛擬卡，真的記憶卡和 USB 碟也還沒試。
- **換語言會重開 app**，和 iPhone 一樣；下載接著跑。
- **平板照 iPad**：側欄、清單旁邊開任務頁、設定左右兩欄。寬 600 dp、高 480 dp 以上才用。
- **播放器用 Media3 ExoPlayer**，排版照 iPhone 的播放器。它有自己的視窗和工作，所以子母畫面可以和 app 並排用。

Foundation 在 Android 上的問題：

- `UserDefaults` 寫到 `/Apple/Library/Preferences`，寫不進去（CFKnownLocations.c）。`SavedSettings`（`Packages/DMApp`，桌面版也用）自己存成 `settings.plist`。
- 不知道系統的語言。文字由 app 先挑好語言，放到 Foundation 找得到的地方。

## 網頁

WebView 夠用，不需要 Cefrium。接口是 `DMWeb` 的 `WebEngine`、`WebPage`，在 `Core/…/Web` 和 `app/…/web`。

- **本機代理是五個平台共用的**：`WebProxyServer` 在 `DMSniff`，平台只要給連線和 TLS（`WebProxyNetwork`）。Apple 用 Network.framework；Windows、Linux、Android 用 `Packages/DMSockets`，前兩個配 OpenSSL，Android 配 libcurl 裡的 BoringSSL。網站的憑證能不能信任，Android 要問 Java，所以 `SocketProxyNetwork` 可以帶一個 `trust` 去問。
- **每個插件一份 Profile**。兩個插件同時開同一個網域，cookie（含 HttpOnly）、localStorage、IndexedDB、Cache Storage、HTTP 快取和 BroadcastChannel 都互相看不到；清掉一個不影響另一個。共用測試的 `profiles apart`，WebView 133、149 和 WebKit 都過。
- **WebView 的代理是整個 app 一個**。`Crossing`（在 `DMSockets`，和 Windows 版共用）用代理的帳號密碼分辨是哪個插件的頁面。
- 憑證：WebView 只多信任代理自己的金鑰（`OwnCertificates.kt`）；網站自己的憑證由代理檢查，警告頁和 iPhone 一樣。
- 被接手下載的頁面請求，代理回 204，Chromium 就會留在原本的頁面。
- **腳本隔離**：新版 WebView（`JS_INJECTION_IN_FRAME_AND_WORLD`）才有，149 版測過。舊版上，腳本會和頁面在同一個環境裡跑。
- **WebView 太舊就不能開網頁**，會請使用者更新。每個插件的資料要分開存（`MULTI_PROFILE`），91 版沒有這個功能。測過的最舊一版是 133。
- `127.0.0.1` 不走代理（Chromium 內建的規則）。

## 播放器

共用的 `FilePlayer`（`Packages/DMApp/Sources/DMApp/Rows`）決定播什麼、下一個是什麼、出錯怎麼辦，`Core/…/FilmWindow.swift` 轉給 Kotlin；`app/…/FilmPlayer.kt` 播，`PlayerActivity.kt` 是視窗，`ui/Player.kt` 是控制列。

- 檔案從本機的一個位址給播放器（`DMMedia` 的 `FileStream`、`MediaStream`、`GrowingMovie`），還沒下載到的部分會等，也會請引擎先抓。
- **播放器讀不了才用 FFmpeg 轉**。Media3 自己能讀 MKV、WebM、TS、AVI 等；裝置沒有解碼器的音軌（例如 AC-3）會轉成 AAC。

## 函式庫

使用者定的：libcurl 和 iOS 用同一份（curl-impersonate 加 BoringSSL）；BitTorrent、ed2k 只在完整版；QuickJS 不用 JIT。

這份文件補的：

- **每個函式庫各自一個 `.so`，只露出橋接的函式**，彼此不會撞名（裡面有三份 TLS）。版本、雜湊、修改清單、編譯選項都直接讀 Apple 版的腳本：`scripts/build-curl.sh`、`scripts/build-ffmpeg.sh`、`scripts/libtorrent-source.sh`。
- libcurl 的函式改了名（`curl_easy_init` 在函式庫裡是 `indium_curl_easy_init`）：Swift 的 `libFoundationNetworking.so` 自己帶一份，會撞。標頭檔 `names.h` 告訴編譯器新名字。
- **檔案和連線都經過 app**（`Packages/NativeGate`），和 iOS 一樣。Linux 核心沒有 `O_NOFOLLOW_ANY`，所以路徑一段一段開。編譯時會檢查還有沒有漏掉的系統呼叫。
- **用編號直接叫核心的呼叫也要過門**（`syscall`）。Rust 在 Android 上這樣接受連線，會繞過防火牆；現在導回來，其他只放行鎖、亂數等五種。
- **Rust 的憑證檢查**：Android 的在 Java 裡。WASM 環境改讀系統的憑證資料夾；njMule 用它自己帶的 Mozilla 清單。
- WASM 插件編成機器碼跑，和 Mac 一樣。
- **編碼器用 `h264`、`hevc` 這兩個名稱**，每個平台會對到自己的（VideoToolbox、MediaCodec）。FFmpeg 為 MediaCodec 多改了四處，見 `Packages/DMMedia/Bridge/change.py`。
- AV1 由系統解；其他格式用 FFmpeg 自己的。
- Linux 環境的網域名稱問系統（`android_res_nquery`），VPN 和私人 DNS 都有效。

核心為了 Android 改的（其他平台也用得到）：

- Android 的 Foundation 不會順便帶出 C 函式庫，用到 POSIX 的檔案要自己 `import Android`。
- 測試讀 repo 裡的檔案走 `sourceFile`（DMTestSupport），在手機上由 `INDIUM_SOURCES` 指到複製過去的那一份。
- **`URLSessionTransport`：還沒連上就取消的請求，FoundationNetworking 有時永遠不回報**，之後的續傳就一直等（Linux 也會）。現在取消就立刻結束。
- **網頁用 `HEAD` 問檔案大小，本機代理一律回 0**。現在照伺服器說的回。iPhone 和 Mac 也有這個問題。
- **檔名太長會截短並保留副檔名**。Linux 和 Android 以位元組計，中文 85 個字就滿。
- `FolderAbilities` 知道 Android 的共用儲存空間不分大小寫、不收 `"*:<>?\|`。
- **WASM 插件取消掛載資料夾後，還讀得到一下子**：命令送出就回覆，沒等收掉。現在等它做完才回覆。所有平台都有這個問題。
- 插件列資料夾裡的檔案時，路徑中間有符號連結會多出一截（`ScriptProgram`）。
- `Bundle.app`、`Locale.appLanguages`（DMCore）：app 的檔案、文字和語言從哪裡來。Apple 上不用設定。

## 在模擬器上實測過的（arm64；沒有特別寫的是 Android 16）

- 下載：HTTP、多連結、暫停續傳、切到背景、強制停止後接著抓；加密的 HLS（合成後每一格和原片相同）；BitTorrent 磁力連結、挑檔案、做種（內容雜湊相同）。
- 網頁：分頁、返回、彈出視窗、對話框、長按選單、選檔上傳、全螢幕、憑證警告、接手下載、表單下載、blob、油猴腳本、媒體偵測、MSE 錄製。
- 插件：從資料夾匯入、從插件目錄安裝和移除、設定、自己的介面、網站登入（登入後任務自己接著跑）、提問；Linux 容器裡的下載程式（抓映像、四條連線）。
- 播放：下載完的、下載中的、錄製中的；MKV 多音軌和字幕、AVI、AC-3、MP3；拖曳、子母畫面、背景播放和通知裡的控制。
- WASM 插件：下載 zip 後自動解開（內容雜湊相同）。
- ed2k（Android 17）：連上真的伺服器和 Kad。
- 存到 app 外面的資料夾，再從那裡播。
- Android 10：啟動、前景服務的背景下載、播放、子母畫面、三鍵導覽列。
- 防火牆擋網站、更新來源、儲存位置、授權頁；中文、英文、深色、平板大小、橫放。

## 還沒做

- 發佈版的 APK 約 139 MB，壓縮後約 60 MB。`build-app.sh` 出來的沒有簽名；正式的金鑰在使用者那裡，不進 git，也不放到開發機。用除錯金鑰簽的要先移除，才裝得上正式版。
- 沒有在真手機上跑過。用 `10.0.2.2` 連 Mac 上的做種端時，uTP 會斷斷續續：模擬器把來源位址改寫成
  `10.0.2.2`，但同一個埠剛送過封包給別人（DHT 每 5 秒一次）就會漏改，Android 丟掉來源是 `127.0.0.1` 的封包。測 BitTorrent 前先關掉 DHT。
  真手機沒有這一層；ed2k 在 NAT 後面，別人連不進來。
- ed2k 沒有實際下載過檔案（測試裡兩個引擎之間有）。
- `.emulecollection`：系統不認得這個類型，app 看的是檔名。別的 app 給的位址裡沒有檔名時（例如系統「檔案」的「下載」分類），要從 Indium 的「打開檔案」開。
- `Packages/Ed2kKit/patch` 和 `Packages/NativeGate` 改過，Apple 的 ed2k 還沒有用新的重編。
- 上架用的精簡版（沒有 BitTorrent、ed2k，有內購）。
