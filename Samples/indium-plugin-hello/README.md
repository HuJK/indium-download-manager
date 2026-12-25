# 測試插件（indium-plugin-hello）

有自己網頁的插件怎麼寫：

- `index.html` 是介面，用 `fetch('/api/…')` 呼叫自己的操作邏輯。
- `operation.js` 是操作邏輯（`indium.operation.onRequest`）：只有它能連網、建立任務，和請使用者選資料夾（`indium.prompt.folder`）。
- `plugin.json` 宣告一個設定欄位和網路權限；`locales/` 是其他語言的文字。

官方插件目錄裡有。改過的可以在完整版用「插件 → 管理」右上角的資料夾按鈕安裝；`Samples/dev-server/serve.sh` 也會把它放進開發用插件目錄。

## 授權

GPLv3，和 Indium 相同。
