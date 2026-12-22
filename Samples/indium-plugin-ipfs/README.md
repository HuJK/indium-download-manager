# IPFS（示範）（indium-plugin-ipfs）

Indium 的守護進程型插件示範（`type: "daemon"`，`runtime.env: "js"`）：一個 runtime 服務這個插件的所有任務、
新建任務視窗的輸入和自己的介面。

- 吃 `ipfs://CID[/路徑]` 和 `https://閘道/ipfs/CID[/路徑]`，`?filename=` 指定檔名。資料夾展開成一組任務，子資料夾照原樣放。
- 下載用委託傳輸，從 trustless gateway 抓整個 DAG 的 CAR（`?format=car&dag-scope=all`）。App 在背景也會繼續抓，
  runtime 不用一直開著。
- 下載完逐一用 CID 驗證每個區塊的 sha2-256，存進插件自己的區塊庫（`indium.fs`，所有任務共用；同一個區塊只存一份）。
  閘道不用信任：內容和 CID 對不上就停下來報錯。
- 區塊都在的時候不再連網，直接從區塊庫組回檔案。
- 介面（「插件」分頁按「執行」）：區塊庫的狀態、這個插件的任務、貼連結新增下載、清空區塊庫。

支援 CIDv0／CIDv1、sha2-256、dag-pb（UnixFS 檔案、資料夾）和 raw。不支援分片的大型資料夾（HAMT）、
其他雜湊、IPNS，也不會把區塊提供給別人（沒有 P2P 連線）。

## 設定

「閘道」預設 `https://trustless-gateway.link`，要支援 `?format=car`。2026-12-20 測試時這個公開閘道
（`ipfs.io` 的 CAR 請求也轉到它）回 Cloudflare 521／526，所以這個示範是用本機閘道驗證的。

## 測試資料

```sh
python3 -I test/make-fixtures.py /tmp/ipfs-fixtures
```

產生一個資料夾（兩個檔案，其中一個切成三個 raw 區塊）和閘道會回的 CAR 檔，
DMKit 的 `DaemonEngineTests` 用它測整個流程。

## 授權

GPLv3，和 Indium 相同。
