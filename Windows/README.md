# Windows 版

這份文件記移植的做法和進度。藍本是 Mac 版（使用者 2026-12-26 定），設計在 `docs/`。每一節標明哪些是使用者定的，哪些是這份文件補的、還沒確認。

## 在哪裡編、在哪裡跑

使用者 2026-12-26 同意下載的還有：WebView2 SDK 1.0.4402.50（nuget.org，9.8 MB，放在 Mac 的 scratch）、ed2k 要的 Rust 套件（crates.io，15 個，13.8 MB）。

使用者 2026-12-28 同意下載和安裝的（arm64 和安裝檔）：Mac 上的 llvm-mingw（125 MB）和 Rust 的 Windows arm64 目標；開發機上 Visual Studio 的 ARM64 工具（403 MB）和 Inno Setup（14 MB）；
arm64 版要用的 Swift、JDK 25（216 MB）和 Compose 函式庫。

使用者 2026-12-26 同意裝在 Windows 開發機（x64）上的：Swift 6.4.4、Visual Studio 2022 Build Tools（只有 C++ x64 工具和 Windows 11 SDK 26100）、
MinGit、swift-crypto 的原始碼；JDK 25（Temurin）、Gradle 9.9.4、Compose 等函式庫（從 Maven 抓）、CMake、Ninja、NASM。別的還沒問過。

| 腳本（`Windows/scripts/`） | 在哪跑 | 做什麼 |
|---|---|---|
| `check.sh [套件…]` | Mac | 傳原始碼、在開發機上同時編，只列出錯誤。`Desktop` 是程式本身（`Desktop/Core`） |
| `test.sh [套件] [測試]` | Mac | 跑編好的測試，每個類別一個程序，十個同時跑 |
| `screens.sh [pictures\|stage]` | Mac | 編畫面（`Desktop/App`）；畫出每個畫面的圖抓回來 |
| `stage.sh 腳本 [-Fresh] [-Plugins] [-Share]` | Mac | 真的程式配真的畫面，但沒有視窗，照腳本操作，把圖抓回來。`-Share` 會在開發機上分享一個種子（兩個檔案、兩部影片）給它抓 |
| `build-libraries.sh [名稱…]` | Mac | 從什麼都沒有的 checkout 編出下面所有的函式庫，照順序；缺什麼先列出來 |
| `build-curl.sh` | Mac | 用和 iOS 同一份原始碼在開發機上編 libcurl |
| `build-torrent.sh` | Mac | 用 mingw-w64 編 libtorrent 和 OpenSSL：`indiumtorrent.dll`，9.8 MB。原始碼、設定和 Mac 的一樣 |
| `build-ffmpeg.sh` | Mac | 用 mingw-w64 編 FFmpeg：`indiumffmpeg.dll`，19 MB |
| `build-wasm.sh` | Mac | 編 Wasmtime：`indium_wasm.dll`，27 MB |
| `build-ed2k.sh` | Mac | 編 njMule 的引擎（Rust）：`indiumed2k.dll`，9.8 MB |
| `build-tls.sh` | Mac | 本機代理的加密（OpenSSL、zlib、Brotli）：`indiumtls.dll`，6 MB。要先跑過 `build-torrent.sh` 和 `build-ffmpeg.sh` |
| `build-linux.sh` | Mac | 編 Linux 環境（`Linux/build.sh`，連同 dynarmic）：`indium_linux.dll`，6.9 MB。要先跑過 `build-curl.sh` 和 `build-torrent.sh` |
| `build-devices.sh` | Mac | 編容器裡的 `/dev/video*`（`Packages/DMMedia/build-platform.sh`）：`indium_media.dll`，15 MB，和檢查顯示卡的 `videotest.exe`。要在 `build-ffmpeg.sh` 之前跑 |
| `get-webview2.sh` | Mac | 從 WebView2 的 SDK 取出標頭檔和 `WebView2Loader.dll`（195 KB）；引擎本身是 Windows 內建的 |
| `cpu.sh` | Mac | 上面那些都先讀它：`INDIUM_CPU` 是 `x64`（預設）或 `arm64`，工具、資料夾和名稱都由它推出來 |
| `licenses.py` | Mac | 只有 Windows 版才有的 Rust 套件的授權聲明 |
| `test-mac.sh` | Mac | DMKit 的 macOS 測試，四組同時跑 |
| `guests.sh` | Mac | 編容器裡的測試程式（要 Go），帶到跑測試的機器 |
| `to-arm64.sh [套件…]` | Mac | 把開發機編好的 arm64 成品和原始碼帶到 arm64 機器，那台除了 SSH 什麼都不用裝 |
| `crash.sh` | Mac | 閃退紀錄的測試（`test/crash.c`）：13 種當掉或不該算當掉的情形，不用 Swift |
| `sync.sh`、`on-windows.sh` | Mac | 傳原始碼；在開發機上跑一個 `.ps1`（`INDIUM_CPU` 會一起帶過去） |
| `package.ps1` | 開發機 | 做出可以直接執行的 `C:\indium\app`，再做成安裝程式和可攜版，放在 `C:\indium\packages`。`-ProgramOnly` 只做前半 |
| `run.ps1` | 開發機 | 開真的視窗並截圖。要有人登入才有桌面，SSH 裡開不了 |
| `setup.ps1 [-Arm64]` | 開發機 | 裝工具，每個下載都先核對雜湊或簽章。`-Arm64` 才裝編 arm64 要的 |
| 其他 `.ps1` | 開發機 | 上面那些用到的 |

## 從頭編一次

編好的 DLL 在 `Packages/*/Binaries/windows-<cpu>`，不進 git（`.gitignore`）。新的 checkout 照這個順序：

1. 開發機上跑一次 `setup.ps1`（裝工具），把位址寫進 `machines`（見下面）。
2. Mac 上要有：mingw-w64、CMake、Ninja、pkgconf、LLVM（都在 Homebrew）、Meson、Python 3，和 rustup 的 Rust 加上目標 `x86_64-pc-windows-gnu`。
   arm64 另外要：llvm-mingw（解在 scratch 的 `tools/`，或用 `LLVM_MINGW` 指定）和 Rust 目標 `aarch64-pc-windows-gnullvm`。
3. 原始碼封存檔放在 `Vendor/.cache`。`build-curl.sh`、`build-devices.sh`、`build-ed2k.sh`、`get-webview2.sh` 缺的會自己下載，
   libtorrent、Boost、OpenSSL、FFmpeg、libvpx、Opus、LAME 要先放好（Mac 的 `scripts/build-libtorrent.sh`、`scripts/build-ffmpeg.sh` 會抓）。
   ed2k 和 WASM 的 Rust 套件由 cargo 自己下載。
   另外要給：`ZLIB_GIT`（zlib 的 clone）、`SQLITE_SRC`（SQLite 的 amalgamation，版本在 `build-linux.sh`）、旁邊的 `ish-arm64`（或 `ISH_SRC`）。
4. `build-libraries.sh`。
5. `check.sh Desktop`、`screens.sh`、`on-windows.sh package.ps1`。
6. 要跑測試的話：`guests.sh`（要 Go），再來是 `check.sh 套件`、`test.sh 套件`。

換了原始碼但檔案的時間比較舊時（例如複製來的 dynarmic），ninja 會以為沒有變，編出來還是舊的。先把 scratch 裡那個函式庫的資料夾移走。

開發機上的東西都在 `C:\indium`。位址放在 `/Volumes/DATA/scratch/indium-windows/machines`（`WINDOWS=使用者@位址`），不進 git。

## arm64

全部在 x64 開發機和 Mac 上交叉編譯。每個腳本前面加 `INDIUM_CPU=arm64`，其他用法一樣；做出來的東西名稱帶 `-arm64`。

1. 開發機：`on-windows.sh setup.ps1 -Arm64 -AcceptVisualStudioLicense`。Swift 的 arm64 函式庫是 x64 安裝檔附的，由 `unmerge.ps1` 取出。
2. `machines` 多寫兩行：`WINDOWS_ARM64=使用者@位址`、`WINDOWS_ARM64_PORT=連接埠`。那台只負責跑，不用裝工具。
3. `build-libraries.sh`、`check.sh 套件`、`screens.sh`、`on-windows.sh package.ps1`。
4. 要跑測試：`guests.sh`、`to-arm64.sh 套件`，再來是 `test.sh 套件`、`stage.sh`。`DMWebView2` 的要在那台的桌面上跑（`test.ps1`）：
   有人登入桌面時，經由 SSH 跑的引擎會把瀏覽器開在桌面那邊，找不到測試的視窗（0x80070578）。沒有人登入的開發機不會這樣。

2026-12-30 跑過的測試，兩種處理器都一樣多：DMKit（含容器和 WebAssembly）663 個、DMCurl 43 個、TorrentKit 53 個、DMSockets 23 個、DMMedia 19 個、DMWebView2 13 個、Ed2kKit 8 個。
整組一起跑時，和時間有關的測試有幾個因為機器太慢而失敗；單獨重複六次以上都過。
`test.ps1` 寫「0 failed」時還要看上面有沒有 `NO RESULT`：半路當掉的那一組不算在數字裡。

和 x64 不同的地方：

- 用 llvm-mingw 編（Homebrew 的 mingw-w64 只有 x64）。它的 `objcopy` 不能改節區的名字，連結器也不能把目的檔合成一個，所以 FFmpeg 那三份工具是逐個目的檔處理（`coffdata.py`）；
  Rust 的函式庫夾著精簡的匯入檔，改名之前要先拿掉（`splitlib.py`）。
- OpenSSL 沒有 MinGW arm64 的目標，自己補一個（`openssl-mingw-arm64.conf`），組語照樣用。Opus 不能在執行時問處理器，直接當作有 NEON（Windows arm64 都有）。
- Linux 環境用它自己的 JIT，不需要 dynarmic。x18 是 Windows 的，JIT 本來就不碰。
- Swift 要用 `--arch`：`--triple` 從 6.4 起不報錯也不理會，照樣編成 x64。
- Java 用 Microsoft 的 JDK，和 x64 的 Temurin 是同一個版本（25.0.5.1+2）：由 x64 的 `jlink` 拿它的模組來組。
- **Java 在 arm64 上會把整個程式的記憶體錯誤都當成當機**，而且比別人先聽到（x64 不會）。可是有些錯誤是故意的、有人會處理：`FindClose` 收到空的 handle
  （Swift 的 Foundation 會這樣呼叫）、Linux 環境第一次碰到的記憶體、WebAssembly。結果是程式開著開著就沒了，容器插件一啟動必定如此；套件的測試裡沒有 Java，看不到。
  `Desktop/Core/Sources/CIndiumDesktop/java.c` 把 `jvm.dll` 登記的那個函式換成自己的：排到最後，而且只有 Java 自己的程式碼出錯才問它。
  換 JDK 的時候，如果 `jvm.dll` 不再那樣登記，程式會說「this Java is another」就不開，要重新看一次。

## 安裝檔

使用者定的（2026-12-28）：x64 和 arm64，各有安裝程式和可攜版。以下是這份文件補的，還沒確認：

- **Microsoft 的 DLL**：見下一節。
- **安裝程式**（`installer/Indium.iss`，Inno Setup 7.1.1）裝在使用者自己的資料夾，不用管理員。只登記「Indium 可以開 `magnet:`、`ed2k:`、`.torrent`、`.emulecollection`」，
  要不要當預設由 Windows 問使用者；`indium:` 是自己的，直接登記。移除時全部拿掉，app 的資料（`%LOCALAPPDATA%\Indium`）和下載的檔案留著。
- **可攜版**就是程式加上一個空檔案 `app\portable`：看到它，所有東西（設定、插件、登入、下載）都放在程式旁邊的 `Data`，什麼都不登記。放在不能寫的地方會說明並結束。
- 登入資料用 Windows 的帳號加密（DPAPI）。可攜版換電腦後解不開，等於沒有登入過，要重新登入。
- 畫面的函式庫（skiko、Nucleus）自帶的 DLL 放在 `app\native`。原本它們會各自解壓到使用者的資料夾（`.skiko`、`nucleus`）。
- 設定自己存成 `settings.plist`（`SavedSettings`）：Foundation 要人叫才存，而且用「帳號名稱」拼資料夾路徑，帳號名稱和資料夾名稱不同時就寫錯地方。

## Microsoft Visual C++ Runtime

使用者定的（2026-12-29）：安裝檔裡不放 Microsoft 的 DLL，第一次啟動時從 Microsoft 的 CDN 下載；下載失敗就請使用者手動下載，放在 exe 旁邊。以下是這份文件補的，還沒確認：

- **`Indium.exe` 只是啟動程式**（`starter/Indium.c`，不用任何 C 函式庫，只靠 Windows 自己的 DLL）。程式本體是 `indium_app.dll`，在同一個行程裡載入，所以工作列、通知、防火牆看到的都是 `Indium.exe`。
- 依序找：exe 旁邊的（雜湊要對，或是 14.44 以上而且有 Microsoft 的簽章）、Windows 裡裝好的（14.44 以上）、下載。
  找到就用完整路徑先載入，之後 Swift、Java 和其他 DLL 要的都是這一份。
- 下載的是 Visual Studio 用的 `.vsix`（5 MB），網址裡就有它的 SHA-256。先核對雜湊，解開後再核對 DLL 的 Microsoft 簽章，才放到 exe 旁邊。
  走系統的代理。沒抓完的不留；同時開兩個也只抓一次。x64 要 `vcruntime140.dll`、`vcruntime140_1.dll`、`msvcp140.dll`；arm64 不要第二個（套件裡那個是給 x64 用的）。
- 手動放的：exe 旁邊任何 `.vsix`，雜湊對就用，檔名不管（瀏覽器會加「(1)」）。
- `Indium.exe --try-video …`（檢查顯示卡，`DMMedia`）沒有 runtime 時直接結束，不開視窗、不下載。
- 移除程式時，抓來的 DLL 和手動放的 `.vsix` 一起刪。
- **換版本**：編譯工具升級後，`starter/Indium.c` 最前面的版本、網址、套件和 DLL 的雜湊要一起換；它們都在 Visual Studio 的 `catalog.json`
  （`Microsoft.VC.<版本>.CRT.Redist.<CPU>.base`）。版本不能比編譯工具舊。`package.ps1` 會檢查安裝檔裡沒有 Microsoft 的 DLL，也會在用到別的 DLL 時停下來。

## 在真的桌面上測過的（2026-12-29）

機器是這台 Mac 上的 Windows 11 arm64 虛擬機（800×600、沒有顯示卡），滑鼠和鍵盤事件由虛擬機送進去。**x64 版**（Windows 模擬）全部測過；**arm64 版**測過安裝、啟動、下載、右鍵選單、拖檔案、通知、播放影片、可攜版的啟動和移除。

- 安裝、從開始功能表啟動、移除（登錄檔不留東西，app 的資料留著）；`magnet:`、`.torrent` 從 Windows 打開；從檔案總管拖檔案進來；下載、右鍵選單；通知和點通知（Windows 不准搶鍵盤焦點，所以只讓視窗浮到最上面）；工作列上的進度。
- 播放器：網頁引擎的「合成」模式、滑鼠、跳轉、全螢幕、Esc、空白鍵。
- 可攜版：啟動，和放在不能寫的地方。
- 沒有 Microsoft 的 runtime 時：安裝版和可攜版第一次啟動自己抓；連不上、404、不能寫的資料夾會說原因；手動放對的和放錯的 `.vsix`、直接放 DLL、其中一個 DLL 是別的檔案；
  同時開三個；中文加空白的資料夾；再裝一次；移除（抓來的和手動放的都不留）。電腦裡已經有的直接用，不下載（x64 開發機）。沒試過：要走代理的網路、真的斷線（用連不上的網址代替）。
- 容器插件在完整的 app 裡下載、用 `/dev/video` 編碼和解碼 VP8、VP9；WebAssembly 插件故意出錯時只有那個任務失敗（arm64；容器的部分 x64 也試過）。
- 啟動：arm64 不到 2 秒，模擬的 x64 約 3 秒。裝好後第一次慢很多（7 到 20 秒）：那是 Defender 在檢查沒見過的檔案。量過一次：7.4 秒裡 Defender 用了 4.4 秒的 CPU，
  程式自己載入 DLL 的那三秒幾乎沒有在算；同一份再開只要 1.4 秒。
- 從「執行」視窗開 PowerShell、再由它開 Indium，Defender 會把 Indium 結束掉（`Behavior:Win32/SuspClickFix.F`，結束代碼 0，沒有閃退紀錄）：那是騙人貼指令的手法，它認的是這個順序。
  從檔案總管、開始功能表開都沒事。測試時不要那樣開。

當時修掉的：切走焦點就卡死、縮小視窗時下載完成不通知、視窗比螢幕大、拖放沒反應、從來不通知、`magnet:` 沒人接、`Ctrl+N` 疊出好幾個對話框、表格太窄時沒有名稱。

第一次啟動時 Windows 防火牆會問一次，因為 BitTorrent 一開程式就開始聽。按 Cancel 也能下載。

還沒測過的：真的顯示卡、高解析度螢幕、中文輸入法、插件自己的網頁視窗。放在中文名稱的資料夾裡可以啟動。

## 進度（2026-12-27）

Windows 是合併之後，從乾淨的 clone 編出來跑的；另外兩欄是合併之前的。

| | Windows x64 | macOS | Linux x86_64 |
|---|---|---|---|
| DMKit（含 WASM 插件） | 618 個，略過 27 | 590 個，略過 17 | 536 個，略過 29（沒有 WASM） |
| DMCurl | 43 個，略過 1 | 38 個，略過 1 | 這次沒跑 |
| TorrentKit | 32 個，略過 1 | 33 個，略過 1 | 這次沒跑 |
| DMMedia | 18 個 | 22 個 | 這次沒跑 |
| Ed2kKit | 8 個 | 8 個，略過 1 | 這次沒跑 |
| DMSockets（本機代理） | 23 個，略過 1 | 不適用 | 16 個，略過 1 |
| DMWebView2（網頁） | 9 個 | 不適用 | 不適用 |

失敗都是 0。TorrentKit 在 macOS 上有一個測試在機器很忙時超過了時間上的界線，單獨跑兩次都過。

- **能用的 app 有了**（`Desktop/README.md`）。用真的程式、沒有視窗的方式在 Windows 上測過：貼網址下載、暫停、從中斷的地方繼續、
  下載到一半離開再開會接著抓、雜湊相同、改成中文檔名、HTTP 404、HTTPS 用 Windows 的憑證庫（自簽的會被擋）、多選、鍵盤、刪除、設定、中文和英文、深色。
- **libcurl** 和 iOS 同一份（curl-impersonate 加 BoringSSL），用 Swift 附的 clang 編，`indiumcurl.dll` 2.9 MB。瀏覽器指紋的測試也過。
  zlib 1.4 是另外加的，Windows 沒有。
- **Linux 環境接好了**：插件的容器在 Windows 上透過 app 的核心啟動、下載、照防火牆規則擋連線（按名稱、按位址、按任務，進和出都測過）。
  函式庫是 `Packages/DMKit/Binaries/windows-x64/indium_linux.dll`。
  沒有它，其他部分照樣編得過。
  模擬器分支自己的測試程式在 Windows 上的結果和 Linux x64 一樣（3981e4dc）：`regress_misaligned` 19 個、`regress_simd` 3029 個全過。
  `LinuxDaemonEngineTests` 整組跑 144 次（一次十二個），每個程式都正常結束。
- **BitTorrent**：在 Windows 上用磁力連結抓真的種子、選檔案、做種都測過，中文檔名也對。檔案和連線都要先過 app 的門
  （`Packages/NativeGate/gate_windows.cpp`）：核心會拒絕路徑上的 junction 和符號連結，每個連線先問防火牆。
  憑證只用 app 帶的那份，和 Mac 一樣；libtorrent 在 Windows 上原本會換成系統的，編的時候拿掉了。
  磁碟用 libtorrent 的 mmap 方式（iOS 和 Mac 是 posix）：posix 每 16 KB 就開關一次檔案，防毒每次都掃，同一台電腦內只有每秒 1.5 MB；
  換了之後 24 MB 不到兩秒。
  mmap 是先核對、後寫檔，核對過的塊在檔案裡可能還是零，所以 libtorrent 改了兩處（`build-torrent.sh`）：只回報寫好的塊，全部寫好才丟掉清單；
  `TorrentEngine` 也等整個檔案寫好才算完成。每塊故意晚 40 毫秒寫時，改之前 3 次都讀到零，改之後 9 次都對。
  Windows 給 UDP 的接收緩衝區只有 64 KB（約 44 個 uTP 封包），電腦忙一下就掉封包，同一個掉三次連線就斷；改成 1 MB（`indium_hurry.sh`，只有 UDP，所有平台都一樣）。
  arm64 虛擬機上，逾時重送的次數從 10 支影片 69 次變成 16 支 3 次。
- **ed2k**：在 Windows 上兩個 ed2k 程式互傳檔案測過（只在同一台電腦內，沒有連上公開的網路）。它的檔案和連線也都過 app 的門。
- **本機代理**（`Packages/DMSockets`，Linux 線寫的）搬過來了。憑證可不可信是問 Windows 的，實際問過公開網站：
  可信、過期、名稱不符、自簽都答對（`INDIUM_NETWORK_TESTS=1` 才跑）。
- **網頁**：和其他平台同一套測試（`WebPortCases`，12 項）全過。用真的程式測過：開插件的瀏覽器、Google、開新分頁、
  點檔案跳出「新增下載」、連不上和憑證有問題的說明。
- **播放器**：和 Linux 線同一個，H.264 加 AAC 的影片從頭播到完，同一個任務的下一部接著播。
- **WASM 環境**：同一個插件用 Rust、Go、JavaScript 寫的，答案都和 Mac 一樣。電腦上直接編成機器碼跑，不是解譯。
- **FFmpeg**：合併、換容器、轉檔都能用。沒有系統的編碼器可用，H.264 用 OpenH264、HEVC 用 Kvazaar、AV1 解碼用 dav1d，和 Linux 版一樣。
  容器裡的 `/dev/video0`、`/dev/video1` 也通了：有顯示卡時用 Direct3D 11 解碼、Media Foundation 編碼，沒有就用軟體。
  開發機沒有顯示卡，**硬體解碼和編碼還沒跑過**（有顯示卡的電腦跑 `videotest.exe` 就知道）；Media Foundation 只用 Windows 的軟體編碼器試過 H.264。FFmpeg 自己的 DASH 讀取沒有編進去（要 libxml2）；app 自己下載 DASH 不靠它。
- **閃退紀錄**：`CCrash/crash_windows.c`。記憶體錯誤、程式庫自己放棄、堆疊爆掉都會記下是哪個插件，下次開啟讀得到。
  執行時產生的程式碼（Linux 環境、WebAssembly）和它呼叫的函式當掉，Windows 往上找不到路，本來會一聲不響地結束；現在先照同樣的走法走一遍，找不到路的才記（`crash.sh`）。
  畫面的執行緒當掉由 Java 先處理，它寫完自己的報告（`Log/java-<編號>.txt`）再交給系統，兩份都有。
  兩條執行緒同時當掉時，Swift 自己的回溯會把正在寫紀錄的那條暫停，程式有時就停住不結束（31 次裡遇到 4 次）；現在另一條會叫醒它。
- 容器問的名稱由系統的 `DnsQuery` 查（`CNameLookup`），所以 VPN 和名稱規則都算數。沒見過的紀錄類型（例如 HTTPS）回答「沒有」。

Windows 上略過的：大部分是沒有 `website/`（另一個 repo）；其餘是要 `python3` 這個名稱、不在 repo 裡的擴充、POSIX 的 shell 指令，
FoundationNetworking 在 Windows 上看不出連線被拒絕（app 用的是 libcurl），和檔案模式跟真的 Linux 比對（Windows 不記模式）。

## 和其他平台不同的地方

- **連結**：junction 和符號連結都算（`FileKind`）。Foundation 列目錄時會漏掉指向不存在目標的連結，所以清連結和打包改用自己的 `URL.walk`。
- **檔名**：任何磁碟都不收 `"*:<>?\|`、裝置名稱、結尾的點和空白。插件給的路徑裡有 `\` 或 `:` 就拒絕：前者是分隔符號，後者是另一條資料流。
- **別的程式可能暫時鎖住檔案**（例如防毒在掃描剛寫好的檔案）。移動、讀回、刪除都會等一下再試（`URL.patiently`、`move`、`discard`），
  測試用自己鎖住檔案的方式驗證過。
- **資料夾改名**：裡面有檔案開著時 Windows 不給改。任務跑到一半取名時會失敗，照原本的程式等結束再改。
- **截短映射中的檔案**：任務資料夾裡會被拒絕（設計文件寫過，不算錯）。
- **`market-tool`**：Windows 不知道哪個檔案可以執行，在 Windows 上打包的結果和 CI 的不同。要上架的由 CI 編，不受影響。

## 編 Windows 的函式庫時要知道的

- **AVX 和堆疊**：Windows 只保證堆疊對齊 16 位元組，GCC 卻當成 32。用 AVX 的 C 程式（Kvazaar、libvpx、Opus）會隨機當掉，
  所以三個都加 `-Wa,-muse-unaligned-vector-move`。`indium-runtime-kit/windows-x64/indium_media.dll` 是還沒加這個選項時編的，HEVC 編碼會當掉；
  這裡用的是重編過的。
- **每個工具要有自己的變數**：FFmpeg 的 `ffmpeg` 有兩份、`ffprobe` 一份，各有自己的區段（`.tool1` 到 `.tool3`），每次執行前還原。
  要用 `-mcmodel=small` 編，否則連結器會把三份的指標併成一個。
- **只是問一個路徑也可能連網**：Windows 上問 `\\伺服器\分享` 在不在，就會連過去並試著登入。所以函式庫只准問磁碟機上的路徑（`is_on_drive`）。
- **`Package.resolved` 要跟著 `Package.swift` 更新**：`Ed2kKit` 的曾經釘著七個不用的套件，開發機第一次編就把它們的原始碼從 GitHub 抓下來了（在 `C:\indium\cache\swiftpm`，沒有編進程式）。已經拿掉。
- **換掉系統呼叫**：`gate_replaces_windows.cpp` 裡每一行 `REPLACES` 都由 `objcopy` 換掉，連結後再檢查一次，有漏的就停。
- 做好的 DLL 會檢查有沒有這台電腦的路徑。

- **BitTorrent 的埠號**：別的程式獨佔的、系統替虛擬機保留的，Windows 說的是「拒絕」（10013），不是「使用中」（10048）。libtorrent 本來遇到前者就整個不聽了，現在換下一個（`indium_hurry.sh`、`PortTests`）。
- **磁碟滿了**：Windows 在寫入的當下就說（112），不必像別的平台再問一次（`FileHandle.settle`）。用 88 MB 和 100 MB 的小磁碟試過：NTFS 和 exFAT、
  直接寫和經過網路資料夾（同一台電腦自己的）、別的程式同時把它寫滿；拿走的都在，也都對。沒試過 NAS。exFAT 沒有硬連結，NTFS 有（`placeSeeded`）。

## 網頁（`Packages/DMWebView2`）

用 WebView2 是使用者定的（2026-12-26）。以下是這份文件補的，還沒確認：

- **大部分的事用 DevTools 協定說**（JSON），C++ 的部分（`CWebView2`）只有協定沒有的：建立、視窗、下載、對話框、登入、憑證。
- **不開 `Runtime.enable`**：網頁查得出它開著，有些網站拿這個來擋機器人。所以每份文件載入後，app 自己接一條通道進去。
- **每個插件一個資料夾、一組程序**，彼此看不到 cookie。引擎的代理一開始就定了，不能換，所以都先接到 app 裡的 `Crossing`，
  由它照插件當時該走的路轉出去。Edge 自己要連的東西（SmartScreen、設定更新）不會說自己是誰，`Crossing` 就不給過。
- **本機代理的憑證**用公鑰認（`--ignore-certificate-errors-spki-list`），別的憑證照樣檢查。
- 相機、麥克風、位置這些權限一律不給。當機報告不傳給微軟，也不記使用者填過的表單。
- 不准自動播放的頁面改成靜音：引擎只能整組設定，不能一頁一頁設。
- **畫面**：視窗庫在網頁上面有一層自己的視窗，滑鼠先到它那裡再轉給我們，所以用 WebView2 的「合成」模式，由我們的視窗顯示並轉送滑鼠。
  沒有人登入的電腦不能用這個模式，那裡用一般視窗。
- **滑鼠放開**：網頁在另一個程序裡，剛點它、它正在接手鍵盤時，系統有時不說按鍵放開了（冷啟動後第一次點播放器的進度條，14 次裡 4 次；只抓住滑鼠時 13 次裡還有 2 次）。網頁就以為還在拖曳。
  所以按著的時候每 50 毫秒問一次系統，放開了就由我們告訴網頁；按下時也抓住滑鼠，在網頁外面放開也聽得到（`webview.cpp` 的 `shows`）。
- 網頁自己開的同網站視窗，第一份文件的起始腳本會晚一點點才跑（引擎沿用原本的 `window`，不會重跑）。

## 還沒做

- 畫面和 app 的部分見 `Desktop/README.md`。
- 程式沒有簽章，SmartScreen 會警告。
- 編好的 DLL（約 100 MB）以後放在哪裡給別人拿，還沒決定。

查過原因的：

- `DMWebView2` 的測試在開發機同時編譯時會失敗（等不到第一頁）。量過：那時建立檔案慢 10 到 60 倍（60 個小檔從 0.085 秒變成 1 到 5 秒），開程式和連線沒有變慢；
  瀏覽器引擎每次啟動要寫幾百個檔案。只吃滿 CPU、或只是不斷寫新的執行檔都不會這樣。測試現在等 60 秒。
  當時還露出一個真的錯：刪插件的網頁資料只試 2 秒就放棄。現在試 30 秒，還不行就下次啟動時刪。

原因還沒查出來的：

- 下載到一半離開再開，有一次從頭抓，沒有接著抓。後來同樣的情形又在測試裡遇到一次，找到一個說得通的原因：進度紀錄寫不進去時沒有人知道
  （別的程式剛好開著那個檔案）。現在會等一下再寫（`Data.write(whole:)`，任務清單、設定、cookie 也一樣）。沒有當場抓到，所以不敢說一定是它。
- Foundation 的 `URLSession` 在 Windows 上偶爾讓程式在 `dispatch.dll` 裡當掉。`StreamEngineTests` 遇過一次；2026-12-27 用一個迴圈重現：
  每次開一個新的伺服器、用新的 `URLSession` 抓一次、把伺服器關掉，跑十秒，18 個程式裡當掉 2 個，另外 2 個 50 秒後還沒結束（當時電腦很忙，沒看到它們在等什麼）。伺服器不關的話 8 個都沒事，
  不用 `URLSession`、只用 socket 做同樣的事也沒事。2026-12-31 在 arm64 上又遇到一次，位址對得出來：`TpSetWaitEx` 丟出 0xC000000D，
  看來是 dispatch 的 socket 來源對一個已經放掉的等候物件再設一次。我們的程式和 Foundation 都不直接用那些函式，只有 `dispatch.dll` 用。
  另外，連到沒有人聽的埠時，它要 60 秒才回報（libcurl 馬上就回報）。
  所以 Windows 上的 app 不用它：下載、插件、市場、油猴腳本、容器的映像檔都用 libcurl，網頁的代理也不經過它。只有 `DMKit` 自己的測試還會用到。
