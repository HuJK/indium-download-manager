# 媒體嗅探瀏覽器（`web-media`）

Indium 的插件：一個瀏覽器，播放影片時找出 HLS（`.m3u8`）、DASH（`.mpd`）、影片和音訊檔，點一下就加入下載。
這是設計文件第 10 節的 BrowserMediaDownloader，預計放到 `indium-plugin-web-media` repo。

- 只有宣告和一小段操作邏輯；瀏覽器、本機代理、HLS／DASH 引擎都是 app 的（`docs/architecture.md`「本機代理」、「HLS／DASH」）。
- 嗅探：`web.sniff` 宣告 `hls`、`dash`、`video`、`audio`。app 每找到一個就送 `sniff` 事件，`operation.js` 更新工具列按鈕上的數字
  （目前分頁找到幾個）。
- 面板（`ui/media.html`）：列出目前分頁的媒體，播放清單排前面；「下載」用代號呼叫 `indium.tasks.create`，打開新建任務視窗；app 換成當時的請求
  （cookie、User-Agent、Referer 都留在 app），照網址選引擎：`.m3u8`／`.mpd` 給 `builtin/hls`，其他給 `builtin/http`。
- 網頁上的下載（附件連結、表單）由 app 的本機代理接手，先打開新建任務視窗，和「網頁下載」一樣。
- 不支援：直播、DRM（SAMPLE-AES 等）；這些在任務上會顯示原因。

## 試用

在完整版的「插件 → ＋」（插件目錄）最下面「開發者模式」的「從資料夾安裝插件」選這個資料夾（本機、未審核）。測試網站要用會解析到 127.0.0.1 的名稱
（例如 `http://127.0.0.1.nip.io:8000/`），因為 WebKit 不會把 127.0.0.1 送進代理。

## 授權

和 Indium 相同（GPLv3）。
