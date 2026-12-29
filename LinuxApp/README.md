# Linux 版的 app

這是 Linux 平台的 Indium，藍本是 Mac 版。畫面和 Swift 核心在 `Desktop/`，和 Windows 共用；這裡只有 Linux 的腳本和測試。
`Linux/` 是另一件事：插件用的 Linux 環境。

Linux 自己的程式碼：

| 位置 | 內容 |
|---|---|
| `Desktop/Core/Sources/CIndiumDesktop/linux.c` | 問桌面的事：開檔案、在檔案管理員裡顯示、選檔案、剪貼簿、系統代理、語言、不休眠、喚醒、密鑰；只開一個程式、通知、工作列進度（都走 D-Bus） |
| `Desktop/Core/Sources/Indium/Player` | 播放器：app 自己的網頁，在網頁引擎裡用 `<video>` 播 |
| `Packages/DMSockets` | 本機代理的連線（POSIX socket）、TLS（OpenSSL）、解壓縮 |
| `Packages/DMWebKitGTK` | 網頁引擎：WebKitGTK 4.1 接上 `DMWeb` 的介面 |
| `LinuxApp/desktop` | 桌面檔（連結、`.torrent`、`.emulecollection` 的關聯）、AppArmor 設定檔、`.tar.xz` 的啟動腳本（缺系統套件時說要裝哪個） |
| `LinuxApp/native/xml.c` | `libindiumxml.so`：核心讀 XML 用，裡面是我們自己編的 libxml2 |

## 從頭建一次

要一台 Mac（Rust 的部分在上面交叉編譯）和一台 Linux 開發機（Ubuntu 24.04）。x64 和 arm64 各要一台，做法一樣；arm64 的可以是 Mac 上的虛擬機
（6 個處理器、8 GB 記憶體加 8 GB 交換空間，全部測試一起跑也夠）。開發機上的建置腳本都不連網，要用的東西先準備好：

1. Mac 上：`$INDIUM_LINUX_SCRATCH/machines` 寫一行 `LINUX=使用者@主機`（兩台開發機就用兩個資料夾）。開發機上的資料夾是 `INDIUM_LINUX_HOME`（到了開發機叫 `INDIUM_HOME`，預設 `/root/indium/linux`），可以是空的。
2. 開發機上：Swift 6.4.4 的工具鏈放在 `INDIUM_HOME` 旁邊的 `swift/`，或用 `SWIFT_HOME` 指定。
3. iSH 的分支（連同 `deps/dynarmic`）傳到 `$INDIUM_HOME/build/ish`，指令在 `build-environment.sh` 開頭。
4. Mac 上的兩支 Rust 腳本第一次會自己抓套件和 njMule 的原始碼；抓過之後加 `CARGO_ARGS=--offline` 就不連網。arm64 在後面加 `aarch64`。
5. `on-linux.sh sources.sh` 列出還缺什麼：壓縮檔、Kotlin 編譯器、AppImage 的開頭、Swift 套件、畫面的函式庫（用 Gradle，路徑是 `GRADLE`）、系統套件。`on-linux.sh sources.sh fetch` 下載前五樣。

然後照這個順序。同一行的可以同時跑，但先用 `on-linux.sh` 傳一次原始碼，再直接在開發機上開，不然會同時傳好幾次：

| 順序 | 腳本 | 在哪裡 |
|---|---|---|
| 1 | `build-xml.sh` | 開發機 |
| 2 | `build-curl.sh`、`build-ffmpeg.sh`、`build-libtorrent.sh`、`build-devices.sh`、`build-environment.sh` | 開發機 |
| 2 | `build-wasm.sh`、`build-ed2k.sh`（一支跑完再跑另一支；要的 Rust 見「函式庫」） | Mac |
| 3 | `screens.sh`；`core.sh`（只為了測試，打包會自己編一份最佳化的） | 開發機 |
| 4 | `package.sh` | 開發機 |
| 5 | `rpm.sh`、`appimage.sh`、`flatpak.sh`（GNOME 執行環境要先裝，指令在腳本開頭） | 開發機 |

少了哪個函式庫還是編得過，只是沒有那個功能，所以第 3 步之前要確定第 2 步全部做完。

## 腳本（`LinuxApp/scripts/`）

在 Mac 上用 `on-linux.sh 名稱 [參數]` 把 worktree 傳到開發機再跑；`guests.sh`、`test-mac.sh`、`build-wasm.sh`、`build-ed2k.sh` 直接在 Mac 跑。

| 腳本 | 做什麼 |
|---|---|
| `sources.sh [fetch]` | 建置要用的東西在不在、對不對；`fetch` 會下載缺的 |
| `test.sh [套件] [程式/類別]` | DMKit、DMCurl、DMSockets、DMMedia、TorrentKit、Ed2kKit、DMApp 的編譯和測試；不下載東西 |
| `web.sh [項目]` | 網頁引擎的測試，每項一個虛擬螢幕 |
| `desktop.sh` | `linux.c` 的測試，用自己的 D-Bus、金鑰圈、螢幕和假的桌面服務 |
| `core.sh` | 編 `Desktop/Core`（程式本身）和放進網頁程序的函式庫 |
| `screens.sh [libraries、pictures]` | 編 `Desktop/App`（畫面） |
| `probe.sh` | 不開視窗跑整個程式：下載到一半結束，重開接著抓，比對檔案 |
| `app.sh [步驟…]` | 在虛擬螢幕上開真的程式，照步驟點擊、打字、拍照。`WAYLAND=1`：Wayland（sway），否則 X11；`PACKAGED=1`：跑打包好的，`PACKAGED=flatpak`：跑 Flatpak，`PACKAGED=/路徑`：跑那個程式；`SEED=影片`、`ED2K=影片`：本機有 BT 種子、ed2k 使用者端可以抓（這時整個跑在自己的網路裡，連不到外面）；`PLUGINS=1`：裝上測試插件和 Linux 環境的範例插件；`VIDEO=1`：Linux 環境的插件一啟動就用 `/dev/video1`、`/dev/video0` 編解碼幾張，結果寫在 app 的紀錄裡，`INDIUM_VAAPI_DEVICE=/dev/null` 假裝有顯示卡、`INDIUM_VIDEO_FAULT=trial-crash`（`trial-abort`、`trial-hang`）假裝它的驅動壞了；`DROP=檔案`：左上角有個小視窗，可以從那裡把檔案拖進來；`INPUT=fcitx5`、`INPUT=ibus`：開著新酷音輸入法（要裝 `fcitx5-chewing fcitx5-frontend-gtk3` 或 `ibus-chewing ibus-gtk3`）。步驟 `run:指令` 在同一個螢幕上跑別的程式。步驟 `drawn:顏色數` 等到畫面上有這麼多種顏色（主視窗 300、測試影片 5000），機器忙的時候比等幾秒可靠。X11 上有裝 openbox 就會用它，沒有的話鍵盤一直留在第一個視窗 |
| `alone.sh 程式` | 在只有本機的網路裡跑一個程式（`app.sh` 用它） |
| `children.sh` | app 啟動的程式（網頁的程序、開啟檔案的程式、試顯示卡的自己）有沒有拿到 app 的連線或檔案。`PACKAGED` 和 `app.sh` 一樣 |
| `films.sh` | 做測試用的影片 |
| `gate.sh` | 函式庫的檔案和連線要經過 app：Linux 專有的那幾個系統呼叫的測試 |
| `build-curl.sh`、`build-ffmpeg.sh`、`build-libtorrent.sh` | 編 `libindiumcurl.so`（瀏覽器指紋）、`libindiumffmpeg.so`、`libindiumtorrent.so`；原始碼、版本、修改都讀 `scripts/` 裡 Apple 版的 |
| `build-xml.sh` | 編 libxml2（只要用得到的部分），給 `libindiumxml.so` 和 FFmpeg；要在 `build-ffmpeg.sh` 之前跑 |
| `build-wasm.sh`、`build-ed2k.sh` | 編 `libindium_wasm.so`、`libindiumed2k.so`：Rust 在 Mac 上交叉編譯，開發機連結 |
| `build-environment.sh` | 編插件的 Linux 環境 `libindium_linux.so`（`Linux/` 加上 iSH 的分支） |
| `build-devices.sh` | 編 Linux 環境裡 `/dev/video*` 後面的 `libindium_media.so`（`Packages/DMMedia/build-platform.sh`） |
| `package.sh` | 做 `.deb` 和 `.tar.xz`（`$INDIUM_HOME/package`）；檔名都是 `Indium-版本-linux-x64` 或 `-arm64` |
| `flatpak.sh` | 用 `.deb` 的內容做 `.flatpak`，並裝進 `$INDIUM_HOME/flatpak`；壓縮要兩分鐘左右 |
| `rpm.sh` | 用 `.deb` 的內容做 `.rpm` |
| `appimage.sh` | 用 `.deb` 的內容做 `.AppImage`，把 WebKitGTK、GStreamer 和它們要的函式庫一起放進去 |
| `flatpak-source.sh` | 現在沒有用到：把兩種處理器的 `.flatpak` 放進一個簽章過的來源（一個能放上網站的資料夾） |
| `installs.sh` | `.deb` 裝不裝得起來：在丟得掉的檢視裡真的裝一次；Debian、Ubuntu 的其他版本拿它們的套件清單問 apt |
| `elsewhere.sh [fedora] [opensuse]` | 在容器（podman）裡用別的系統試：先開 AppImage，再裝 `.rpm`、開、移除；網頁和影片各拍一張 |
| `sanitize.sh 套件` | 執行緒檢查器，跑 8 輪 |
| `guests.sh` | 交叉編譯測試要在容器裡跑的 Go 程式 |
| `test-mac.sh` | 改了共用核心之後，macOS 的測試 |

開發機上的東西都在 `INDIUM_HOME`（`/root/indium/linux`）；Swift 工具鏈和 Android 那條線共用，只讀。
`screens.sh` 不用 `Desktop/App` 的 Gradle 檔編譯，因為它要另外下載一份 Kotlin；函式庫是同一組。

## 網頁引擎的做法

- GTK（和畫面）有自己的執行緒，Swift 的主執行緒是另一條。事情照順序送過去，主執行緒從不等 GTK；GTK 只在它非馬上要答案不可時等主執行緒（開新視窗、右鍵選單、選檔案）。
- WebKitGTK 沒有給 app 的東西，由放進網頁程序的函式庫補（`Sources/IndiumWebProcess/process.c`）：
  訊息來自哪個框架、在某個框架裡執行、這次導覽是主頁還是框架、是不是下載連結。
  導覽有時只能猜；猜成框架而回應說是主頁時，畫面換掉之前會再問 app 一次。
- 每個插件有自己的資料夾、cookie 和代理。本機代理第一次為某個網站出示憑證之前，先告訴引擎那張憑證是好的（`SocketProxyKey(introduce:)`）。
- libsoup 3.4 被代理要求密碼後，重問時把目標寫成代理自己；代理改看 `Host`（`WebProxyServer.greet`）。
- X11 下網頁是一個系統子視窗，永遠在 Compose 上面：小提示出現時在它上面挖洞，選單和對話框出現時換成靜止的畫面。
  介面庫的文件說它在 Linux 只支援 Wayland；X11 是我們自己補的（`CWebKitSupport/support.c`）。Wayland 下 Compose 在網頁上面，不用這些。
- 網頁程序關在沙盒裡（bubblewrap），看不到使用者的檔案和網路。系統不給用時照舊不關：Ubuntu 24.04 只准有名字的程式用，
  所以 `.deb` 附了 AppArmor 設定檔；用 `.tar.xz` 的人在 Ubuntu 上沒有沙盒。
- WebKit 啟動自己的程序時，會把 app 開著的東西全部交過去。引擎的連線在建立時就標成不給別的程式（`NativeGate`）；其他的（例如 Java 的檔案）由 `support.c` 補：
  它接手 WebKit 用的那個 GLib 函式，啟動前先標明哪些是 app 的（`testPagesHaveNothingOfTheApps`、`children.sh`）。
- 測過的版本：Ubuntu 24.04 的 2.52（`web.sh` 全過）和 GNOME 51 執行環境裡的 2.54（合併前的 17 項）。

## 安裝檔

| 檔案 | 給誰 | WebKitGTK 從哪來 |
|---|---|---|
| `.flatpak` | 所有發行版（主要的） | GNOME 51 執行環境，版本由我們指定 |
| `.deb` | Debian 13、Ubuntu 24.04 以後 | 系統套件，apt 會一起裝 |
| `.rpm` | Fedora 43 以後、openSUSE Tumbleweed | 系統套件，dnf、zypper 會一起裝 |
| `.AppImage` | 不想安裝的人；glibc 2.39 以後的都行 | 在檔案裡（開發機的那一版），所以有 260 MB |
| `.tar.xz` | 其他用 glibc 2.39 以後的 | 系統套件，要自己裝；從 `bin/indium` 啟動，缺了會說 |

每種都有 x64 和 arm64。

- 所有安裝檔都放在 repo 的 GitHub Releases，官網只放網頁（使用者 2026-12-29 決定）。Flatpak 就是 `flatpak.sh` 做的那一個檔案：
  沒有自己的來源，沒有簽章，不會自動更新；直接安裝新版的檔案就會蓋過舊版。GNOME 執行環境由 Flathub 來，安裝時會一起抓。
  - `flatpak-source.sh` 會做一個簽章過、能放上網站、帶來更新的來源。試過可以用，現在沒有用到。
  - 軟體中心顯示的文字在 `Translations/Linux/metainfo.json`，`metainfo.py` 填進說明檔，`appstream.py` 放進 Flatpak。
- 畫面的函式庫帶著所有系統的原生檔案，用的時候才解到使用者的資料夾。`natives.py` 把它們拿出來，只留這個系統和處理器的，放在 `app/native/`，直接從那裡載入。
- `.rpm` 用函式庫的名稱說它要什麼，不寫套件名稱，所以同一個檔案兩邊都能裝。H.264 的解碼器只是建議安裝：使用者不要建議套件的話，影片只有聲音。
- AppImage：
  - WebKitGTK 把輔助程式的路徑寫死在函式庫裡。`native/places.c` 站在它呼叫的幾個函式前面，把路徑換成 AppImage 裡的；函式庫之間靠 `RPATH` 互找，不設 `LD_LIBRARY_PATH`，免得傳給別的程式。
  - 輸入法的模組（ibus、fcitx5）也在裡面，兩個都在 X11 或 Wayland 打過中文。系統有 bubblewrap 就用系統的，沒有才用自己帶的。
  - Ubuntu 只准有名字的程式關住網頁，所以在 Ubuntu 上，AppImage 和 `.tar.xz` 一樣沒有沙盒。
  - 要有 FUSE 才能直接開；沒有的話加 `--appimage-extract-and-run`。
  - 裡面的 WebKitGTK 不會跟著系統更新，它有安全更新時要重做一份。
  - 裡面有兩百多個 Ubuntu 套件的檔案。`licenses.py` 把每個套件的授權聲明和原始碼網址收進去（`usr/share/doc`，app 的「開放原始碼授權」也看得到）；有檔案找不到聲明就不做。
    AppImage 開頭那段程式的授權在 `LinuxApp/licenses/appimage-runtime.txt`，換版本時要一起看。
- 安裝檔要用一般使用者開來試，不能只用 root：裝好的檔案是 root 的，有些錯只有別人會遇到。
- 不能依賴各發行版名稱不同的函式庫：`libxml2.so.2` 在新系統改名成 `.so.16`，`libjpeg` 有 `.so.8` 和 `.so.62` 兩種。前者自己編，後者只有 Java 的 JPEG 用到，拿掉。加了新的依賴之後要跑 `installs.sh`。
- Flatpak 裡網頁的沙盒由 Flatpak 自己做（`flatpak-spawn`），不用 bubblewrap，也不用 AppArmor 設定檔。它只看得到「下載」資料夾，其他的要由使用者在系統的視窗裡選，或拖進視窗（經過檔案傳遞入口，`support.c` 的 `indium_drops_by_portal`；檔案管理員要支援，GNOME 和 KDE 的都有）。
- GNOME 51 是最後一個有 WebKitGTK 4.1 的執行環境，支援到 2027 年 9 月。之後要有 GTK 4 的視窗（Nucleus 用的 Tao 還是 GTK 3）和 WebKitGTK 6.0。

上次從乾淨的 checkout 整套做過：2026-12-29，x64 和 arm64。`test.sh` 各 757 項（各略過 22 項：14 項要網站的資料夾，4 項要連外面的網站，其他是 root 或這個系統上沒有意義的）、`web.sh` 各 19 項、`desktop.sh`、`probe.sh`、`gate.sh` 都過；每種安裝檔都裝過、開過、移除過。

## 函式庫

- 自己編的都在一個資料夾（`INDIUM_LIBRARIES`），有哪個就編進哪個功能，沒有的就沒有那個功能；打包後在 `lib/`。
- libcurl 的函式全部改名（`indium_curl_…`）：Swift 的 FoundationNetworking 會帶進系統的 libcurl，同名會互相蓋掉。
- FFmpeg、libtorrent、njMule 的檔案和連線都經過 app（`Packages/NativeGate`），編的時候會檢查有沒有漏掉的。
  Rust 的 `rustix` 預設不經 C 函式庫直接呼叫系統，誰也擋不到，所以 ed2k 編的時候要加 `--cfg rustix_use_libc`；`build-ed2k.sh` 會確認成品裡一個都沒有。
- Rust 的標準函式庫跟著一起編（`build-std`），所以 Mac 上不用裝 Linux 的 Rust，只要有 `rust-src`。njMule 要 1.99 以上，`RUSTUP_TOOLCHAIN` 要指到帶 `rust-src` 的那一份。
- 程式結束用 `_exit`：Java、WebKit、Linux 環境的執行緒都還在，照一般方式結束會在清理時當掉。

## 播放器

影片經本機伺服器給網頁（`Packages/DMMedia` 的 `LoopbackServer`，只有拿到網址的頁面能讀）。WebKit 放得了的直接放；
其他的、還沒下載完的、音軌和字幕，由 FFmpeg 邊轉邊用 MSE 餵進去。正在直播的 HLS 不能邊下載邊看（引擎的規定）。

## 還沒做

- 影片的硬體解碼。網頁裡的 `alert` 分不出是哪個框架。
- 播放器沒有自動測試，用 `app.sh` 看過；桌面環境只在 sway 和 openbox（X11）試過，GNOME、KDE 沒試。
- Debian、較新的 Ubuntu 只問過 apt 裝不裝得起來，沒有真的在上面跑；Arch 沒試過。Fedora、openSUSE 只在容器裡試過，沒有真的桌面和顯示卡。
