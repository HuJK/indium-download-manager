# 多連線下載（Linux 示範）（indium-plugin-linux-fetch）

Indium 的 Linux 環境示範（`type: "daemon"`，`runtime.env: "linux"`）：插件帶一個 Go 寫的 Linux 程式，
app 用 ish-arm64 的分支在自己的容器裡跑它。容器的根目錄是 `runtime.image` 宣告的 Alpine 3.22.8，
再蓋上插件包裡的 `overlay.zip`。

- 吃 `mfetch://主機/路徑`（下載 `http://主機/路徑`）和 `mfetchs://`（`https://`）。
- 新增下載視窗問它連結時（`engine.add`），程式在容器裡自己連到伺服器看檔名和大小。
- 下載時把檔案切成幾段，用好幾條連線一起抓（設定「連線數」，預設 4）；伺服器不支援 Range 或檔案小於
  每條連線 256 KB 時只用一條。每段斷線從斷的地方重試三次。檔案寫在任務資料夾裡（app 掛到容器的
  `/indium/tasks/<任務 id>`）。
- 介面（「插件」分頁按「執行」）整頁都由程式自己回（`ui.serve: "runtime"`）：環境資訊（Alpine 版本、
  核心、Go 版本）、任務進度、防火牆測試（mDNS 5353、TCP 1.1.1.1:80）。

## 和 app 怎麼溝通

程式用 `AF_VSOCK` 聽 `$INDIUM_PORT`（`runtime.port`，這裡是 7310；`daemon/vsock.go`），只有 app 連得進來。app 先送
`{"type":"hello"}`，之後每行一個 JSON，兩邊都一樣：

- `call`：呼叫對方的函式，`method` 是名稱（app 叫 `engine.start`，程式叫 `report.progress`），`params` 是參數。
- `reply`：回答有 `id` 的 `call`。

全部的函式在 Indium 的 `Wasm/wit/indium.wit`。

## 建置

```sh
./build.sh            # 產生 overlay.zip（需要 Go）
```

`overlay.zip` 裡只有 `opt/linux-fetch/daemon`（靜態連結的 linux/arm64 程式，權限 0755）。
官方插件目錄從原始碼自己建置，所以 repo 裡不放 zip。DMKit 的 `DMLinuxTests` 會呼叫這個腳本，
用本機的測試伺服器跑完整個流程（4 段 Range、頁面、防火牆規則擋下和放行）。

## 授權

GPLv3，和 Indium 相同。
