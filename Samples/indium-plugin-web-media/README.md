# 媒體嗅探瀏覽器（`web-media`）

Indium 的插件：一個瀏覽器，播放影片時找出 HLS（`.m3u8`）、DASH（`.mpd`）、影片和音訊檔，點一下就加入下載。

- 只有宣告和一小段操作邏輯；瀏覽器、本機代理、HLS／DASH 引擎都是 app 的。插件怎麼寫，見[開發者文件](https://indium-app.github.io/docs/browser/)。
- 嗅探：`web.sniff` 宣告 `hls`、`dash`、`video`、`audio`。app 每找到一個就送 `sniff` 事件，`operation.js` 更新工具列按鈕上的數字
  （目前這一頁找到幾個，換頁重新算）。
- 面板（`ui/media.html`）：列出目前分頁的媒體，播放清單排前面；「下載」用代號呼叫 `indium.tasks.create`，打開新建任務視窗；app 換成當時的請求
  （cookie、User-Agent、Referer 都留在 app），照網址選引擎：`.m3u8`／`.mpd` 給 `builtin/hls`，其他給 `builtin/http`。
- MSE 錄製（面板最下面的開關，`web.sniff` 的 `mse`、`indium.browser.record`）：網頁自己拼分段播放、找不到清單時用。打開後網頁一要播，
  app 就先問要不要變成下載任務；取消照原本的方式播。只支援 MP4 分段，不能續傳。舊版 app 沒有這個功能，面板不顯示開關。
- 網頁上的下載（附件連結、表單）由 app 的本機代理接手，先打開新建任務視窗，和「網頁下載」一樣。
- 不支援：直播、DRM（SAMPLE-AES 等）；這些在任務上會顯示原因。

## 試用

在完整版的「插件 → 管理」按右上角的資料夾按鈕，選這個資料夾。測試網站要用會解析到 127.0.0.1 的名稱
（例如 `http://127.0.0.1.nip.io:8000/`），因為 WebKit 不會把 127.0.0.1 送進代理。

## 授權

GPLv3，見 `LICENSE`。
