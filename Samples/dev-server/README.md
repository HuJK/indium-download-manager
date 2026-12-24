# 開發用伺服器

在 Mac 上跑一個本機 HTTP 伺服器（模擬器連得到 Mac 的 localhost），用來測試：

- 範例解析器：在 App 裡貼上 `http://localhost:8765/album/test-album`
- 範例影音插件：`http://localhost:8765/show/test-video`（合併影音、過期簽章連結的重試）。影音檔由 ffmpeg 產生。
  - `http://localhost:8765/clip/test-clip`：像 YouTube 擴充，`onStart` 才產生 blob 網址，用來測試任務從 URLSession 轉到插件串流引擎。
- 8765 被占用時可以換埠號：`PORT=8771 Samples/dev-server/serve.sh`。範例影音插件會從網址取得伺服器位址，開發用插件目錄的索引網址也要跟著改。
- BitTorrent：`/announce` 是給 `bt-seed --tracker` 用的極簡 tracker（只回報做種中的 peer）。
- 開發用插件目錄：`serve.sh` 會產生一組開發用金鑰、打包 `Samples/` 裡的插件、建立並簽章索引，
  然後在 `http://localhost:8765/market/index.json` 提供。把它印出的那一行網址（含公鑰）貼到
  「設定 → 更新源 → +」（完整版）。

```bash
./serve.sh
```

金鑰存在 `.devkey`（已被 .gitignore 排除），只用於本機開發。
