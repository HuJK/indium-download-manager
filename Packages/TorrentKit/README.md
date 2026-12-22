# TorrentKit

BitTorrent 引擎，底層是 [libtorrent-rasterbar](https://github.com/arvidn/libtorrent) 2.0.16。

- `TorrentEngine`：實作 DMCore 的 `DownloadEngine`。
  - 一個種子就是一個任務：多檔種子是資料夾任務，單檔種子是檔案任務。
  - 檔案直接寫進下載資料夾（Documents），「檔案」App 裡看得到。
- `TorrentSession`：C bridge 的薄包裝。測試和 `bt-seed` 直接用它做種。
- `bt-seed`：macOS 小工具，在本機做種，方便手動測試。

## 建置

先產生 `Vendor/LibTorrent.xcframework`：

```bash
scripts/build-libtorrent.sh
```

- **需要的工具**：Xcode、cmake、ninja（`brew install cmake ninja`），以及 macOS 內建的 perl 和 make。不需要另外安裝 Boost 或 OpenSSL。
- **時間**：第一次大約 5 分鐘（OpenSSL 佔大半），之後只重編有變更的部分。
- **原始碼**：
  - 只從官方位置下載：libtorrent、Boost、OpenSSL 各自的 GitHub release。
  - 會比對腳本裡寫死的 sha256，下載檔放在 `Vendor/.cache/`。
- **產出**：三個靜態庫 slice：`ios-arm64`、`ios-arm64-simulator`、`macos-arm64`（給 `swift test` 用）。
- **公開的標頭**：只有 bridge 的標頭和 module map（模組名稱 `CLibTorrent`），用的人不需要 Boost 或 libtorrent 的標頭。
- **重跑**：沒有變更就直接結束。
- **x86_64 模擬器**：要用 `generic/platform=iOS Simulator` 建置、又沒有排除 x86_64 時，加上 `--with-x86_64-simulator`。

測試（不需要網路，全部在 127.0.0.1 上跑；HTTPS 的測試需要 python3）：

```bash
cd Packages/TorrentKit && swift test
```

- HTTPS 測試用 `Tests/TorrentKitTests/Fixtures/tls/` 裡的小伺服器（tracker 和支援 Range 的檔案），它的憑證由同資料夾的測試 CA 簽發。這些是測試專用的憑證和私鑰。
- 再加一個連 GitHub 的測試（用內附的 CA 清單，透過 HTTPS web seed 下載 libtorrent 的授權檔）：

```bash
cd Packages/TorrentKit && TORRENTKIT_NETWORK_TESTS=1 swift test
```

## 加密（OpenSSL）

- OpenSSL 3.5（LTS 版，支援到 2030 年）和 libtorrent 一起編進 xcframework。libtorrent 自己開 socket、自己做 TLS，不經過 iOS 的網路功能。
- **可以用**：HTTPS tracker、HTTPS web seed。SHA-1 和 SHA-256 也由 OpenSSL 計算。
- **協定加密（MSE/PE）**：照舊用 libtorrent 內建的 RC4 和 DH。
- **憑證驗證**：會檢查憑證鏈和主機名稱（libtorrent 的 `validate_https_trackers`，預設開啟）。
  - iOS 沒有給 OpenSSL 用的系統憑證檔，所以信任的 CA 是 TorrentKit 內附的 Mozilla 根憑證清單：`Sources/TorrentKit/Resources/cacert.pem`，是 curl 專案轉出的版本。
  - 因此使用者在 iOS 設定裡自己安裝的根憑證、MDM 安裝的根憑證都不算數。
  - 指定 CA 檔只能透過 `SSL_CERT_FILE` 環境變數，bridge 在建立 session 時設定它。這是整個 App 共用的設定，見 `TorrentSettings.caCertificates`。
- **SSL 種子**：libtorrent 已經支援，但使用者要有該種子要求的憑證，App 還沒有這個介面。
- **要定期維護的東西**：
  - OpenSSL 有安全更新時，改 `scripts/build-libtorrent.sh` 裡的版本和 sha256 後重編。
  - CA 清單用 `scripts/update-ca-bundle.sh` 更新，它會核對 curl 公布的 sha256。發佈前跑一次。
- **App Store 送審**：App 用了 Apple 以外的加密實作（OpenSSL，以及 BT 的協定加密），回答加密出口相關問題時要照實填寫，必要時準備文件。

## 參數

- `TorrentEngine.apply(_:)` 在執行中換參數（連接埠、DHT、NAT-PMP、速度上限、連線數、排隊數、做種、分享率），
  session 不重開；底下是 `TorrentSession.apply` 和 bridge 的 `ltb_session_apply_config`。
- `TorrentEngine.Options(settings:)` 和 `TorrentTaskOptions` 是 App 內建插件 `builtin/libtorrent` 的欄位
  （`App/BuiltinPlugins/libtorrent/plugin.json`）和引擎參數之間的對應。欄位名稱改了兩邊要一起改。
- 每個任務的參數存在任務描述檔的 `options`，引擎在加入 session 和 `update(.options)` 時套用：
  速度上限（`ltb_torrent_set_limits`）、依序下載（`ltb_torrent_set_sequential`）、追加 tracker（`ltb_torrent_add_trackers`）、做種。

## bt-seed：手動測試用

iOS 模擬器和 Mac 共用 localhost，可以在 Mac 上做種，再把磁力連結貼到 App 裡：

```bash
cd Packages/TorrentKit
swift run bt-seed ~/Movies/test.mp4 --port 6881 --torrent /tmp/test.torrent
```

它會印出含 `x.pe=127.0.0.1:6881` 的磁力連結。這個 session 關閉了 DHT、LSD、UPnP 和 NAT-PMP，所以不必連上 tracker 或 DHT。

| 選項 | 說明 |
|---|---|
| `--port N` | 監聽的連接埠，預設 6881；0 代表隨機 |
| `--host IP` | 預設 127.0.0.1。要從實機測試，改成 Mac 的區網 IP |
| `--torrent FILE` | 同時寫出 .torrent 檔 |
| `--upload-limit KIB` | 上傳限速（KiB/s），對本機連線也有效，方便測試暫停 |
| `--v1-only` | 產生 v1 種子；預設是 v1+v2 混合 |
| `--seed-mode` | 跳過開始時的檢查 |
| `--tracker URL` | 把這個 tracker 寫進種子，可以重複指定 |
| `--web-seed URL` | 把這個 web seed 寫進種子，可以重複指定。單檔是檔案本身的網址；資料夾是放這個資料夾的上層網址 |

要測 HTTPS web seed，可以拿一個公開的 HTTPS 檔案做種，再把產生的 .torrent 交給 App。關掉 bt-seed 之後，App 就只能從 web seed 下載：

```bash
curl -fLo /tmp/COPYING https://raw.githubusercontent.com/arvidn/libtorrent/v2.0.16/COPYING
swift run bt-seed /tmp/COPYING --torrent /tmp/COPYING.torrent \
    --web-seed https://raw.githubusercontent.com/arvidn/libtorrent/v2.0.16/COPYING
```

## 授權

- libtorrent-rasterbar：BSD-3-Clause，© Arvid Norberg 與貢獻者。
- Boost（只用到標頭）：Boost Software License 1.0。
- OpenSSL：Apache License 2.0。
- 這三個專案的程式碼不在 repo 裡，由建置腳本下載。
- `cacert.pem`（Mozilla 的根憑證資料）：Mozilla Public License 2.0。這個檔案在 repo 裡，原封不動地隨 App 發佈。
