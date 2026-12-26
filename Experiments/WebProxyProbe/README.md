# WebProxyProbe

一個實驗，不是 app 的一部分。要回答的問題：把 iDroid 的本機代理（`WebProxyServer`）掛到
`WKWebsiteDataStore.proxyConfigurations` 之後，網頁裡 `<video>` 的請求（HLS 的播放清單和分段、
MP4 檔）會不會經過代理、影片還能不能播。

## 結論（2026-12-19）

會經過，也能播，前提是 app 的 App Transport Security 設定放行網頁內容。

| 案例 | Mac（macOS 27.2） | iOS 27.2 模擬器，ATS 放行 | iOS 27.2 模擬器，ATS 預設 |
| --- | --- | --- | --- |
| `fetch`（對照組） | 看得到，成功 | 看得到，成功 | 看得到，成功 |
| HLS，MPEG-TS 分段 | 清單和分段都看得到，能播 | 清單和分段都看得到，能播 | 清單和分段都看得到，能播 |
| HLS，fMP4 分段 | 清單和分段都看得到，能播 | 清單和分段都看得到，能播（5 次都成功） | 2 次裡 1 次卡在開頭 |
| MP4 檔（兩個網站） | 看得到，能播 | 看得到，能播 | 失敗，代理收不到請求（3 次都失敗） |

- 「ATS 放行」指 `NSAllowsArbitraryLoads`（下載器 app 現在的設定）或
  `NSAllowsArbitraryLoadsInWebContent`（iDroid 的設定），兩種都測過。
- 所有媒體請求都帶 WebKit 的 User-Agent 和 `Sec-Fetch-Dest: video`，也就是由 WebKit 的網路程序
  發出，不是系統的媒體程序另外去抓。
- ATS 預設時 MP4 失敗的原因在系統記錄裡：WebKit 的憑證詢問接受了代理的憑證之後，ATS 又驗了一次
  （`ATS certificate trust requirement not satisfied`），連線在 TLS 交握就被用戶端中斷。
  fMP4 那一次卡住沒有查到原因，只知道只在 ATS 預設時出現過。

原始報告在 `results/`。

## 第二個問題：代理能不能把進行中的請求直接存成下載（2026-12-19）

網頁觸發下載時，app 現在的做法是取消網頁的請求、自己再請求一次。表單（POST）不能這樣做，因為會送出兩次。
代理本來就用 URLSession 替網頁發請求，所以想確認：收到回應標頭、發現是下載時，能不能讓同一個回應直接寫進檔案，
不再轉回給網頁。

可以。macOS 27.2 和 iOS 27.2 模擬器結果相同：

| 檢查 | 結果 |
| --- | --- |
| GET 在收到回應標頭時轉成下載（`.becomeDownload`） | 檔案正確，伺服器只收到一次請求 |
| 帶內容的 POST 在收到回應標頭時轉成下載 | 檔案正確，伺服器只收到一次請求，內容完整 |
| 經過代理：點連結、JS 的 `fetch` | 代理這一側存到完整的檔案，伺服器只收到一次請求 |
| 接手後網頁的反應（連結、表單、`fetch` 各配三種回法） | 九種組合網頁都停在原本那一頁 |
| 代理分得出導覽和 JS 抓的嗎 | 分得出：`Sec-Fetch-Dest` 分別是 `document` 和 `empty` |
| 接手的 GET 中斷後，用系統的續傳資料在前景續傳 | 從中斷處接上（伺服器收到 `Range` 和 `If-Range`） |
| 同上，改交給背景 URLSession | 檔案正確，但從頭重抓（第二次請求沒有 `Range`） |
| app 自己留著前半段，背景 URLSession 帶 `Range` 抓後半段 | 接起來正確，伺服器第二次只送後半段 |
| 接手的 POST 中斷 | 沒有續傳資料，接不回來 |
| 背景 URLSession 直接送帶內容的 POST | 送得出去，檔案正確 |

回給網頁的三種回法：

| 回法 | 導覽（連結、表單） | JS 的 `fetch` |
| --- | --- | --- |
| 204 | 網頁停在原頁，app 收到 `WebKitErrorDomain 102` | 網頁以為成功，拿到 0 位元組 |
| 原本的標頭，然後中斷 | app 被問要不要顯示，看得到真的類型和附件標記；回答取消後網頁停在原頁 | 讀內容時收到 `TypeError: Load failed` |
| 原本的標頭，然後不再送 | 和上一列相同 | 讀內容一直等不到結果 |

測試的限制：

- 決定點架在代理的外面：處理者（`WebProxyHandler`）自己用 URLSession 發請求。這個介面拿不到請求內容，
  所以「經過代理」那一列只有 GET；POST 的傳輸是不經代理直接測的，POST 之後網頁的反應是經代理、
  但沒有往伺服器送。真的做要把決定點放進 `WebProxyServer` 自己發請求的地方。
- 轉成下載時，委派要實作 `urlSession(_:dataTask:didBecome:)`。第一次跑時少了它，檔案一直沒有存下來。
- 沒有測：實機、iOS 17 到 26、真實網站、app 被暫停之後背景連線的行為、很大的檔案、多次轉址、
  使用者真的點擊時的請求標頭（測試裡是腳本觸發，沒有 `Sec-Fetch-User`）。

原始報告：`results/divert-macos.json`、`results/divert-ios-simulator.json`。

## 沒有驗證的

- 實機。模擬器的媒體程式不一定和實機相同。
- iOS 27.2 以外的版本。下載器的最低版本是 iOS 17。
- 真實網站、用 MSE 播放的播放器（hls.js、dash.js）、DRM 串流。
- 回應標頭。代理現在只把請求交給 app，報告裡沒有回應的 Content-Type 和大小。
- 效能。

## 搬進 app 之前要處理的

- `WebProxyServer` 用了 `sec_protocol_metadata_copy_server_name`，要 iOS 18.5。iOS 17 要換別的方式取得
  用戶端要連的主機名稱。
- 要加一個只旁觀的通知點，把回應的狀態和標頭也交出來。
- 這四個檔案是 GPL-2.0-or-later。這個實驗沒有複製它們，也不收在 repo 裡：`link.sh` 在
  `Sources/WebProxyKit` 建立指向 iDroid 工作目錄的符號連結。

## 怎麼跑

第一次先連好 iDroid 的原始檔：

```sh
./link.sh <iDroid>/Andarium/AndariumCore/Sources/AndariumCore
```

Mac：

```sh
swift build
.build/debug/proxy-probe results/macos.json 15
```

模擬器（需要 XcodeGen）：

```sh
./run-simulator.sh <模擬器 UDID>
./run-simulator.sh <模擬器 UDID> "fmp4,mp4 file" 報告名稱   # 只跑名稱含這些字的案例
```

要換 ATS 設定就改 `SimApp/project.yml` 裡的 `NSAppTransportSecurity`。

第二個問題（轉成下載）：

```sh
.build/debug/proxy-probe divert results/divert-macos.json
PROBE_MODE=divert ./run-simulator.sh <模擬器 UDID> "" divert-ios-simulator
```

## 組成

- `Sources/ProbeCore/Probe.swift`：在網頁檢視裡載入測試頁，分別直連和走代理，記錄代理看到的請求、
  網頁檢視被問到的憑證、影片的播放狀態。
- `Sources/ProbeCore/Relay.swift`：擋在代理前面的 TCP 轉接，只數每條連線的位元組，用來分辨
  「沒連上」「交握失敗」「有送請求」。代理本身的程式沒有改。
- `Sources/proxy-probe`：Mac 的命令列工具。
- `SimApp`：模擬器用的最小 app，啟動就跑一次，報告寫到 Documents。
