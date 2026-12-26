# Android 版（和其他平台的核心）

這份文件記移植的做法和進度。設計在 `docs/`；每一節標明哪些是使用者定的，哪些是這份文件補的、還沒確認。

## 在哪裡編、在哪裡跑

使用者定的（2026-12-25）：

- SDK、NDK、Swift 工具鏈、gradle 都在 Linux 的開發機上。Mac 上只有模擬器和系統映像，跑 arm64。
- Mac 上的資料一律放 DATA 磁碟，不放系統碟。

這份文件補的：

- 只開一個 arm64 模擬器（Android 16，含 Google APIs）。x86_64 只編譯，不跑。
- 最低版本先用 API 29 編（`ANDROID_MIN`），還沒定案。

| 腳本（`Android/scripts/`） | 在哪跑 | 做什麼 |
|---|---|---|
| `env.sh` | Mac | 開工前載入。工具寫的檔案全部進 `.scratch/`，包括 Foundation 的暫存資料夾 |
| `test-mac.sh` | Mac | DMKit、DMCurl 的 macOS 測試，各組同時跑 |
| `test-android.sh` | Mac | 從開發機抓測試程式，放進模擬器跑 |
| `setup-linux.sh` | 開發機 | 裝工具鏈，每個下載都核對簽章或雜湊 |
| `build-core.sh` | 開發機 | 編一個套件的 Android 版和測試 |
| `build-curl.sh` | 開發機 | 編 Android 版 libcurl |
| `test-linux.sh` | 開發機 | 同一份測試在 Linux 上跑 |

原始碼用 `rsync` 傳到開發機的 `src/`。開發機的位址放在 `.scratch/machines`（`LINUX=…`），不進 git。

## 第 1 步的結果（2026-12-25）

Swift 6.4.4，NDK r30。

| | macOS | Linux x86_64 | Android arm64 | Android x86_64 |
|---|---|---|---|---|
| DMKit | 493 個，略過 11 | 481 個，略過 20 | 481 個，略過 23 | 編得過 |
| DMCurl | 38 個，略過 1 | 37 個，略過 1 | 37 個，略過 1 | 編得過 |

失敗都是 0。Windows 還沒開始。

Linux 開發機的硬碟忙的時候（例如同時在編 AOSP），DMCurl 有幾個測試會逾時：它們的時限是 8 到 15 秒，那時寫一個小檔案可能就要等幾十秒。
等硬碟閒下來重跑就會過。

Android 上略過的：

| 個數 | 原因 |
|---|---|
| 10 | 沒有 `website/`（另一個 repo） |
| 7 | 沒有 Linux 環境，這一輪不做 |
| 2 | 沒有 `git`、`ssh-keygen`（作者簽章的測試要用；檢查簽章的程式在 Linux 上測過） |
| 3 | 要 python3、Go、不在 repo 裡的擴充 |
| 1 | FoundationNetworking 的逾時不是閒置逾時（Linux 也略過） |
| 1 | DMCurl：要連外部網站，平常不跑 |

核心的程式改得很少：

- Android 的 Foundation 不會順便帶出 C 函式庫，用到 POSIX 的檔案要自己 `import Android`。
- `SOCK_STREAM` 在 glibc 是列舉，在 Android 是整數；`send` 在 Android 不收空指標。
- 測試讀 repo 裡的檔案改走 `sourceFile`（DMTestSupport），在手機上由 `INDIUM_SOURCES` 指到複製過去的那一份。
- Android 的 `localhost` 只有 `127.0.0.1`，沒有 `::1`。防火牆的行為一樣，是一個測試的假設要改。

## libcurl

使用者定的：Android 用和 iOS 同一份（curl-impersonate 加 BoringSSL）。版本、雜湊、修補都直接讀 `scripts/build-curl.sh`。

這份文件補的：

- **函式改了名**（`curl_easy_init` 在函式庫裡是 `indium_curl_easy_init`）。Swift 的 `libFoundationNetworking.so` 自己帶一份 libcurl，
  而且露出 89 個同名的函式；兩份放在一起，會不確定用到哪一份。標頭檔 `names.h` 告訴編譯器新名字，Swift 的程式不用改。
- 其他函式都不露出，BoringSSL 不會和 libtorrent 的 OpenSSL 撞名。arm64 版 2.7 MB，支援 16 KB 分頁。

## 還沒做

- **HTTPS 的憑證**：Android 版 libcurl 沒有內建的信任清單，要由 app 從系統匯出交給 `CurlTransport.Options.caBundle`。接上以前，連真的 HTTPS 網站會失敗。
- 第 2 步：網頁區的實驗。
- 第 3 步：骨架 app。
- Windows。
