# 插件目錄範本

複製這個 repo，就有一個完整的插件目錄：收 PR、審查報告、簽章、發佈、給人看的網頁。官方插件目錄和自己架的用同一份程式、同一種格式。

- **要上架插件**：看 [CONTRIBUTING.md](CONTRIBUTING.md)。
- **要架自己的插件目錄**：看下面。
- 格式、信任模型、App 做的檢查：看 Indium 的 `docs/market.md`。

## 怎麼運作

1. 作者用 `market-tool publish` 發 PR，只加一個檔案 `lists/<清單>/plugins/<id>.json`：repo、簽過章的 commit、作者公鑰。
2. `review` 照同樣的步驟做出插件包、驗作者簽章，把報告留言在 PR。
3. 你看過、合併。
4. `publish` 把新的插件包放進這個 repo 的 release，更新 `<清單>.json`、簽章，部署到 GitHub Pages。

發佈過的版本不會再重做：每週重簽時沿用原本的檔案，同一版的內容變了就拒絕發佈。

```
market.json                    設定：網址、market-tool 版本、每份清單
lists/<清單>/plugins/<id>.json  每個插件一個檔案
pages/                         給人看的網頁
scripts/                       CI 用的腳本
.github/workflows/review.yml          PR：做出插件包、寫審查報告（沒有任何權限）
.github/workflows/review-comment.yml  把報告貼到 PR；清單開了 autoApprove 時自動合併
.github/workflows/publish.yml         main：簽章、發佈
```

## 架設

需要一台有 Swift 6 的電腦（macOS 或 Linux）產生金鑰。

1. 用這個範本建立新的公開 repo。
2. 產生簽章金鑰：

   ```sh
   git clone https://github.com/OWNER/ios-download-manager
   cd ios-download-manager/Packages/DMKit
   swift run market-tool keygen
   ```

   會印出 `private`、`public`、`fingerprint`。私鑰不要放進任何 repo；GitHub 的 secret 之後讀不回來，請自己備份。
3. GitHub 設定：
   - Settings → Pages → Source 選 **GitHub Actions**。
   - Settings → Environments → `github-pages`：每份清單加一個 secret，內容是那份清單的私鑰，名稱照 `market.json` 的 `signingKeySecret`。
     Deployment branches 只留 `main`。
   - 保護 `main` 分支，只有維護者能合併。
4. 改 `market.json`（下一節）。
5. 刪掉 `lists/index/plugins/example.json`（它指向不存在的 repo）。
6. 推到 `main`。網頁在 `https://OWNER.github.io/REPO/`，清單在 `https://OWNER.github.io/REPO/index.json`。
7. 把**網站的網址**給使用者，在完整版 App 的「設定 → 更新源 → +」貼上就能新增；網頁上的「加入更新源」也可以。App 會顯示公鑰指紋，請另外用別的管道公布，讓使用者比對。

## market.json

| 欄位 | 說明 |
|---|---|
| `homepage` | 插件目錄的首頁，放在網頁底下 |
| `siteURL` | 清單發佈的網址。CI 從這裡抓現在的清單來比：不能少掉插件、不能換掉發佈過的版本 |
| `bundleURLs` | 插件包的下載網址，App 依序試。`{list}`、`{id}`、`{version}`、`{sha256}` 會換成實際的值。預設是這個 repo 的 release |
| `serialOffset` | 見「serial」 |
| `tool.repo`、`tool.commit` | market-tool 的 repo 和寫死的 commit，CI 每次從原始碼編譯 |
| `signingEnvironment` | 選填。放簽章私鑰的 environment，預設 `github-pages` |
| `pagesRepo` | 選填，`owner/repo`。網站要放在另一個 repo 時填，見「網站放在另一個 repo」 |
| `lists` | 每份清單一項 |

每份清單：

| 欄位 | 說明 |
|---|---|
| `name` | 小寫英文和數字。資料夾是 `lists/<name>/`，發佈成 `<name>.json` |
| `id`、`title`、`description` | 插件目錄的 ID、名稱、說明。ID 上線後不要改，每份清單要不同 |
| `publicKey` | 這份清單的公鑰 |
| `signingKeySecret` | 放私鑰的 secret 名稱。每份清單的工作只拿得到自己那把 |
| `accepts` | 收哪幾種：`"build"`（由目錄從原始碼做）、`"prebuilt"`（作者自己編譯）。沒寫就只收 `build` |
| `prebuiltNeedsSource` | `true`：自己編譯的也要公開原始碼，也就是不收閉源 |
| `autoApprove` | `true`：同一位作者簽的、沒有要更多權限的更新自動合併。預設要人看 |
| `maxBundleMiB` | 插件包最大多少 MiB，預設 64，最多 256（App 的上限） |
| `expiresDays` | 清單幾天後過期，預設 30。每週會重簽，至少要大於 7 |
| `previousPublicKey` | 只在換金鑰後的第一次發佈填舊公鑰 |

要第二份清單，就在 `lists` 多加一項，並建立 `lists/<name>/plugins/`。

**編譯太重、CI 跑不動時**，在 `accepts` 加上 `"prebuilt"`：CI 只下載和檢查，不編譯。代價是沒有人核對檔案和原始碼一不一致。

**`autoApprove` 要注意**：`main` 如果設了「一定要有人核准」，自動合併會失敗。

## 審查指南

第一次貢獻的人發的 PR，要你先按「Approve and run」，CI 才會跑。

報告會寫審查等級：

- **輕量審查**：沒有要更多權限，也只用 `js` 環境。看原始碼的差異就好，重點是有沒有偷偷連新的主機、有沒有混淆過的程式碼。
- **完整審查**：新插件、權限變多、換了 repo、用到 `js` 以外的環境、開 socket、守護進程型，還有所有作者自己編譯的檔案。

怎麼看：

1. 打開報告裡的比較連結，看原始碼的差異。相依套件和鎖定檔的變化也要看，那也是程式碼。
2. 對照權限：程式實際連的主機都要列出來，而且不能太寬（例如 `*`）。
3. 看 `indium-build.json`：編譯指令合不合理。
4. 看授權：允不允許重新散布。
5. 作者自己編譯的插件，**合併就是選擇相信作者**。報告有插件包的檔案清單，更新時有新舊內容的差異。
6. 閉源的還要看 README 有沒有寫清楚連哪些伺服器、送出什麼資料；刻意混淆的不收。
7. **守護進程型（`daemon`）要遵守每個任務的防火牆**，見下一段。

### 守護進程型：每個任務的防火牆

守護進程一支程式服務所有任務，App 只看得到「這個插件在連線」，分不出是哪個任務。所以 App 把任務的規則放在 `firewall` 參數交給它，
由它自己套用。App 擋得住的只有整個 App 和整個插件這兩層；**任務這一層靠插件自己遵守，只有審查能把關**，沒做到就不收。

- 參數宣告裡有 `firewall`，而且真的有用到，不是收下就丟掉。
- 替任務開的**每一條**連線都套那個任務的規則：TCP、UDP、查網域、轉址之後的位址，還有交給函式庫或外部程式開的連線。
- 任務進行中規則變了（`update`），新的規則要馬上套用。
- 規則看不懂或套不上時要拒絕連線，不能當成放行。
- 不屬於任何任務的共用連線（例如 DHT）要在 README 寫清楚是什麼、連到哪裡。

守護進程型一律走完整審查，更新也是，不能靠 `autoApprove`。上架後發現沒有遵守，就照下面的方式下架或撤銷那一版。

這一段從支援 `firewall` 參數的 Indium 版本開始要求。

PR 如果改了 `scripts/`、`.github/`、`pages/` 或 `market.json`，那份報告是 PR 自己的程式產生的，**不能相信**，請逐行看。

**標成「已核對原始碼」**：作者自己編譯、但有公開原始碼的插件，你（或你信任的人）照它的原始碼編出一樣的 `sha256` 之後，在它的檔案加上：

```json
"verified": { "sha256": "…64 碼…", "by": "誰核對的" }
```

它只對那一個檔案有效，下一版要重新核對。

## 下架與撤銷

上架過的插件**永遠留在清單裡**，不能刪掉登錄檔。要下架或撤銷舊版本，改登錄檔的 `minimumVersion`：

- **下架**：`"minimumVersion": "inf"`。所有版本都撤銷，清單裡留著這一筆，但不能再下載。
- **原因**：`"revocationReason": "發現惡意腳本"`（選填，最多 300 字），App 會在提醒裡顯示。
- **修好以後**：作者發新版的 PR（改 `commit`），`minimumVersion` 改成修好的版本號，例如 `"1.2.1"`。比它舊的版本都算撤銷。

```json
{
  "authorKey": "ssh-ed25519 AAAA…",
  "commit": "修好的那一版的 commit",
  "minimumVersion": "1.2.1",
  "repo": "https://github.com/OWNER/bad-plugin",
  "revocationReason": "1.2.0 會把登入資料寫進記錄檔"
}
```

App 每次拉到清單都會存下來（下一次拉到就覆蓋）。版本低於 `minimumVersion` 的插件不能再從插件目錄或安裝檔裝回來；
已經裝好的照常能用，App 會提醒使用者它被下架（或這個版本被撤銷）和原因，要不要刪由使用者決定。
App 在打開「插件管理」時會重新拉清單，打開「插件」分頁時幾小時拉一次。

為什麼不能刪：刪掉的話，index 裡就沒有這一筆，App 也就收不到撤銷。publish 會抓目前網站上的清單（`market.json` 的 `siteURL`），
少了任何一筆就拒絕發佈；審查報告也會把刪除標成失敗。

## 其他設定

### 網站放在另一個 repo

插件目錄只是大網站的一部分、或網址要用組織的根網域時用。在 `market.json` 填 `pagesRepo`，`publish` 就不部署到自己的 Pages，
改成把整個網站推到那個 repo 的 `main`（那個 repo 的 Pages 設成從 `main` 部署）。

- 需要一把那個 repo 的 deploy key（勾選寫入權限），私鑰放進簽章用的 environment，名稱 `SITE_DEPLOY_KEY`。
- 想要自己的網頁，就放一個 `site/build.py`，它會收到輸出資料夾；沒有的話就用 `pages/`。

### 鏡像（例如中國大陸）

插件包由簽過章的清單驗證，放在哪裡都可以。把同樣的檔案放到自己的空間，再把網址加進 `bundleURLs`。

### serial

`serial` 是 workflow run number 加上 `market.json` 的 `serialOffset`。App 會拒絕比看過的更小的 serial。如果你刪除重建了 publish workflow（run number 從 1 重新開始），或搬到新 repo，請把 `serialOffset` 設成大於最後發布的 serial。

### 金鑰外洩或輪替

每份清單一把金鑰，彼此獨立。某一把外洩時：立即刪除那個 secret、產生新金鑰、更新 `market.json` 裡那份清單的 `publicKey` 與 secret
（第一次 publish 時把舊公鑰填在 `previousPublicKey`）、重新發布，並通知使用者移除舊的插件目錄、以新公鑰重新加入。新 index 的 serial 仍必須大於舊的；同一個 repo 的 run number 會繼續增加，所以通常不用處理，搬到新 repo 時則要設定 `serialOffset`。

## 安全設計摘要

- 作者的簽章每一版都要有，而且要是同一把金鑰。App 也會檢查，所以目錄被入侵也換不掉已經裝好的插件。
- 插件的編譯指令是不受信任的程式碼：在容器裡跑，那個工作沒有 secret、只有讀取權限。`review.yml` 不要改成 `pull_request_target`。
- 作者自己編譯的檔案，CI 只下載、比對、列出內容，不執行。
- 有簽章金鑰的工作不執行任何插件的程式碼；market-tool 在每個工作裡都從寫死的 commit 重新編譯。
- 自動合併的工作只把 PR 當成資料讀，而且要報告裡的插件包剛好是作者簽的那一個才算數。
- `publish` 一次只跑一個，舊的 serial 不會蓋過新的。
- 清單會過期，每週自動重簽。
- 正式使用時，建議把 workflow 裡的 actions 也寫死到 commit SHA。
