# 下載後解壓縮（indium-plugin-unpack）

Indium 的 WASM 環境示範插件：下載 `.zip`、`.tar.gz`、`.tgz`、`.tar`、`.gz`，下載完在 app 裡解開，
檔案照壓縮檔裡的資料夾放進「檔案」app 的 Indium 資料夾。壓縮檔沒有單一的最上層資料夾時，
檔案放進以壓縮檔命名的資料夾。

- 只有引擎區（`engine.env: "wasm"`），用 Go 寫，編成 WASI preview 1（`GOOS=wasip1 GOARCH=wasm`）。
- 壓縮檔由子任務下載（App 在背景也會繼續），下載完才啟動解壓縮。
- 只寫得到任務資料夾（`/task`）；壓縮檔裡的絕對路徑和 `..` 會被略過。解開後超過 8 GB 就停止。
- 網路權限是 `*`：子任務照插件的防火牆走，壓縮檔可能在任何網站。App Store 版和完整版都能用。

## 用法

在「新增下載」貼上壓縮檔的連結，「引擎」選「下載後解壓縮」，按「下載」。

## 建置

```sh
GOOS=wasip1 GOARCH=wasm go build -trimpath -o unpack.wasm .
```

需要 Go 1.24 以上。`indium.go` 是 Indium 的 `indium` 匯入（`next`、`poll`、`call`、`result`），
格式寫在 Indium 的 `docs/architecture.md`「WASM 環境」。

## 授權

GPLv3，和 Indium 相同。
