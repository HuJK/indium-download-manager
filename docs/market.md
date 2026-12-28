# 插件市場：格式、信任模型與用戶端檢查

本文件說明 DMMarket 模組（`Packages/DMKit/Sources/DMMarket`）與 `market-tool` 實作的市場格式。
規劃中的變動（市場改用公鑰當身分、網址可以留空、安裝檔改成 zip 加簽章區塊、匯入安裝）還沒有實作。
市場範本在 `market-template/`：[CONTRIBUTING.md](../market-template/CONTRIBUTING.md) 是給插件作者的上架說明，
[README.md](../market-template/README.md) 是給開市場的人的架設和審查說明。

介面、市場網頁和 README 上不叫市場，叫「插件目錄」（使用者 2026-12-22 定）。這份文件和程式裡照舊叫市場（market）。

## 概觀

- 一個市場就是一個 GitHub「登錄 repo」。每個插件一個檔案 `lists/<清單>/plugins/<id>.json`，寫著作者的 repo、**發佈用 commit 的完整 40 碼 SHA**、作者公鑰。
- **每一版都有作者簽章。** 發佈用的 commit 由作者用 SSH Ed25519 金鑰簽，訊息裡寫著插件包的 sha256。所以作者簽到的就是裝到手機上的檔案。
- 插件包有兩種來源（`origin`）：
  - `build`：市場從那個 commit 的原始碼做出來（沒有編譯步驟的就直接打包），和作者簽的雜湊一樣才收。
  - `prebuilt`：作者自己編譯的檔案，市場只下載、比對雜湊，不執行。閉源插件只能走這條。收不收由每份清單決定（`accepts`）。
- 每個新版本是一個改 `commit` 的 PR，由維護者審查；清單可以開 `autoApprove`，讓沒有要更多權限的更新自動合併。
- 合併後，CI 把插件包放進登錄 repo 的 release，產生清單，用 Ed25519 簽章，部署到 GitHub Pages。發佈過的版本不再重做，也不能換內容。
- 名稱、版本、摘要、權限從插件包裡的 `plugin.json` 讀，登錄檔不重複寫。
- 一個站台可以有好幾份清單，每份用自己的金鑰簽章，例如官方市場的 `se.json` 和 `extra.json`（見「官方市場與自訂市場」）。
- 插件包以 sha256 驗證，可以放在不受信任的鏡像（GitHub 在中國大陸不穩定）。
- 所有市場使用同一格式。Indium SE 內建官方市場；完整版有一份更新源清單，貼上網址就能新增別人的市場，任何人都能複製範本自架市場。

## 發佈站台結構

```
<site>/index.json              已簽署的索引（精確位元組被簽署）；有好幾份清單時是 <名稱>.json
<site>/index.json.sig          base64 Ed25519 簽章
<site>/icons/<sha256>.png      插件的圖示
<site>/lists.json              給網頁用：這個站台有哪幾份清單（名稱、檔名、標題、公鑰）
<site>/index.html …            給人看的市場網頁（範本的 pages/），只顯示，不驗章
```

插件包放在登錄 repo 的 release，tag 是 `<清單>-<id>-<版本>`，檔名 `<sha256>.tar`；網址寫在清單裡，可以有好幾個（`market.json` 的 `bundleURLs`）。

簽章網址 = index 網址的路徑加上 `.sig`（保留查詢字串），例如 `https://x.github.io/m/index.json` → `https://x.github.io/m/index.json.sig`。

**網頁的安裝連結**：網頁上每個插件是一張卡片，有兩個圖示：下載和原始碼。下載連到
`indium://install?list=<清單的完整網址>&id=<插件 id>`。App 只在這份清單屬於已經加入的市場時才找這個插件，
打開「插件管理」、列出它的權限，由使用者按安裝；連結不會加入市場，也不會自己安裝。
網頁只把清單網址和插件 id 編碼進固定格式的連結，不用索引裡的其他文字。

## index.json（schema 1）

```json
{
  "schema": 1,
  "market": { "id": "example-market", "name": "Example Market", "homepage": "https://github.com/OWNER/REPO" },
  "serial": 128,
  "generatedAt": "2026-12-04T03:17:00Z",
  "expiresAt": "2027-01-03T03:17:00Z",
  "plugins": [
    {
      "id": "example",
      "name": "Example Resolver",
      "version": "1.0.0",
      "summary": "把 example.com 的分享頁面解析成可下載的檔案",
      "author": "OWNER",
      "envs": ["js"],
      "minAppVersion": "0.3",
      "apiVersion": "1.0.0",
      "permissions": { "network": ["example.com", "*.example.com"], "tasks": true },
      "source": { "repo": "https://github.com/OWNER/example-plugin", "commit": "3f9c…（40 碼）" },
      "release": {
        "origin": "build",
        "authorKey": "ssh-ed25519 AAAA…",
        "commit": "dHJlZSA…（base64：簽過章的發佈用 commit 原文）"
      },
      "bundle": {
        "sha256": "bc63…（64 碼小寫十六進位）",
        "size": 3584,
        "urls": [
          "https://github.com/OWNER/REPO/releases/download/index-example-1.0.0/bc63….tar",
          "https://cdn.example.com/market/bc63….tar"
        ]
      }
    }
    },
    {
      "id": "bad-plugin",
      "name": "Bad Plugin",
      "version": "2.0.0",
      "minimumVersion": "inf",
      "revocationReason": "發現惡意腳本",
      "summary": "已下架的插件：留著這一筆，沒有 bundle",
      "author": "OWNER",
      "envs": ["js"],
      "permissions": {},
      "source": { "repo": "https://github.com/OWNER/bad-plugin", "commit": "9a1e…（40 碼）" }
    }
  ]
}
```

| 欄位 | 說明 |
|---|---|
| `schema` | 目前為 `1`。用戶端拒絕其他值。 |
| `market.id` | 市場 id，必須等於使用者設定的 `MarketSource.id`。格式同插件 id。 |
| `serial` | 只增不減的整數（CI 用 workflow run number）。用戶端拒絕比曾看過的更小的 serial，相等可接受。 |
| `generatedAt` / `expiresAt` | ISO-8601 UTC（如 `2026-12-04T03:17:00Z`，也接受小數秒）。過期的索引一律拒絕。 |
| `plugins` | `MarketEntry` 陣列，依 id 排序，id 不可重複。上架過的插件永遠留著，下架的也在（見下）。 |
| `plugins[].minimumVersion` | 選填。市場還允許的最低版本：比它舊的版本算撤銷，不能再安裝；已經裝好的照常能用，App 只提醒。`"inf"` 表示下架，所有版本都撤銷，這一筆沒有 `bundle`。版本照點分隔的數字比較（`1.10` > `1.9`）。 |
| `plugins[].revocationReason` | 選填，只能和 `minimumVersion` 一起出現。撤銷或下架的原因，例如「發現惡意腳本」，最多 300 字。App 在提醒裡顯示。 |

**下架和撤銷**（使用者 2026-12-20 定）：上架過的插件不會從 index 移除。下架就是把 `minimumVersion` 設成 `"inf"`；
問題修好以後，管理員把它改回修好的版本號，之前的版本都算撤銷。index 有簽章，所以撤銷在安裝檔的簽章仍然有效時也擋得住。
App 每次拉到 index 都存下來（下一次拉到就覆蓋）；打開「插件管理」、匯入安裝檔都會先重新拉，打開「插件」分頁時離上次超過 6 小時也會拉（匯入時拉不到不擋安裝，用存下的那份判斷）。
所以只有兩種情況裝得回被撤銷的版本：裝好 App 後還沒連過網，或下架後還沒連過網就離線匯入。

**只擋安裝，不擋執行**（使用者 2026-12-21 定，像 App Store）：已經裝好的被撤銷版本照常能開、能解析、引擎照常註冊。
App 在插件列表、插件設定頁和打開插件時提醒「已下架」或「版本已撤銷」，有 `revocationReason` 就附上原因；
要不要繼續用、停用或刪除，由使用者決定。

（2026-12-20 以前用 index 的 `revoked` 清單，已拿掉；`market-tool` 看到 `revoked.json` 會拒絕建置，提示改用 `minimumVersion`。）

規則：

- `market-tool build-index` 輸出排序鍵、縮排、不跳脫斜線的 JSON，結尾換行。用戶端**驗證的是下載到的原始位元組**，絕不重新序列化後再驗。
- 未知欄位一律忽略（向前相容）。新增欄位不需要提高 schema；只有不相容的改變才提高。

### MarketEntry

| 欄位 | 必填 | 說明 |
|---|---|---|
| `id` | 是 | 在市場內唯一。完整 id 為 `<market.id>/<id>`。格式：1–64 個 `[a-z0-9._-]`，首字為英數字。 |
| `name`, `version`, `summary`, `author` | 是 | 顯示用。`version` 不可含空白。 |
| `description`, `homepage` | 否 | `homepage` 為 https 網址。 |
| `icon` | 否 | 插件的圖示：`icons/<sha256>.png`（或 `jpg`、`gif`、`webp`、`ico`），放在 index 旁邊。檔名就是內容的雜湊，所以 index 的簽章也管到圖。`market-tool build-index` 從插件包裡取出來（`plugin.json` 的 `icon`、Gopeed 的 `icon`、使用者腳本的 `@icon`）；超過 256 KB 或不是這幾種格式的就不寫。App 和網頁讀不到圖就用預設的圖案。 |
| `envs` | 是 | 需要的執行環境，例如 `"js"`、`"python@3.13"`、`"linux"`。App 用它判斷能否執行（`MarketEntry.canRun(availableEnvs:appVersion:)`）。不能執行的插件，App 顯示「此版本不支援」，不能安裝。 |
| `compat` | 否 | 相容層，例如 `"gopeed@2"`、`"userscript@1"`（使用者腳本）。 |
| `minAppVersion` | 否 | 最低 App 版本（以點分隔的數字比較）。App 現在是 0.3.0，寫 `1.0` 的插件會顯示「此版本不支援」。 |
| `apiVersion` | 否 | 能用的插件 API 版本，照 `plugin.json` 的：`"1.0.0"` 或 `{ "min": "1.0.0", "max": "2.0.0" }`，沒有是 `"1.0.0"`。App 的版本（`PluginAPI.version`）不在範圍裡時顯示「此版本不支援」。`max` 大於 `market-tool` 知道的版本時不收。 |
| `permissions` | 是 | 審查過的權限，格式和插件的 `permissions` 一樣（DMCore 的 `AreaPermissions`；也認第一版寫在最外層的 `navigate`），用 `entry.reviewedPermissions()` 讀。由 CI 從審過的 `plugin.json` 取出（移植的擴充從登錄檔的 `port.permissions`）。這是插件的上限：App 把插件每一區的權限壓到這個範圍（見「用戶端檢查」最後的表）。 |
| `source` | 是 | `{ repo, commit, path? }`：https repo、40 碼的發佈用 commit、monorepo 內的子目錄。 |
| `release` | 有 `bundle` 就必填 | 插件包從哪裡來，見下一節。 |
| `bundle` | 是 | `{ sha256, size, urls }`：64 碼小寫 sha256、位元組數、依序嘗試的下載網址（至少一個）。 |

### `release` 和作者簽章

| 欄位 | 說明 |
|---|---|
| `origin` | `build`（市場從原始碼做的）或 `prebuilt`（作者自己編譯的）。沒寫或看不懂的值當成 `prebuilt`。 |
| `closedSource` | `true`：沒有公開原始碼。只會和 `prebuilt` 一起出現。 |
| `verified` | `{ by }`：有人照原始碼編出同一個檔案，核對的人是誰。 |
| `authorKey` | 作者的 SSH 公鑰，`ssh-ed25519 AAAA…`。 |
| `commit` | 發佈用 commit 的原文（`git cat-file commit <sha>` 印出來的）的 base64，簽章在裡面。 |

發佈用的 commit 訊息裡有一行：

```
Bundle-Digest: sha256:<插件包的 sha256>
```

檢查（`ReleaseCommit.verify`，`market-tool` 和 App 用同一段程式）：

1. 原文的 git 雜湊等於 `source.commit`。
2. 簽章是 `authorKey` 簽的：SSH 格式（`gpg.format=ssh`）、namespace `git`、Ed25519。GPG、X.509 和其他 SSH 金鑰不收。
3. 訊息裡剛好有一行 `Bundle-Digest`，值等於 `bundle.sha256`。

這個 commit 是作者最新 commit 的子 commit，檔案完全相同，只掛在 tag 上（`v<版本>`，插件在子資料夾時是 `<id>-v<版本>`），
所以不會動到作者的分支，雜湊也不用寫進它自己的內容。

## index.json.sig 與金鑰

- 內容是對 `index.json` 精確位元組的 Ed25519 簽章（64 位元組）的 base64。前後空白會被忽略。
- 公鑰與私鑰都是原始 32 位元組的 base64（CryptoKit `rawRepresentation`）。
- 金鑰指紋：公鑰原始位元組的 SHA-256 取前 16 個十六進位字元，每 4 個一組，例如 `3f2a 9c41 07be d5e8`（`MarketSource.keyFingerprint`）。新增市場時讓使用者與市場公布的指紋比對。
- CryptoKit 的 Ed25519 簽章帶有隨機性，同一份 index 重簽會得到不同但同樣有效的簽章。

## Bundle 格式

未壓縮的 POSIX ustar tar，插件檔案直接放在根目錄。

`market-tool pack`（`TarArchive.pack(directory:)` / `TarArchive.write`）是可重現的：

- 項目依路徑的 UTF-8 位元組排序，包含所有子目錄。
- mtime 0、uid/gid 0、不寫使用者與群組名稱。
- 檔案 mode 0644，有執行權限的檔案 0755，目錄 0755。
- 超過 100 位元組的路徑使用 ustar 的 prefix 欄位；超過 ustar 上限則報錯。
- 以兩個全零的 512 位元組區塊結尾，不補到 10240 位元組的 record。
- 略過 `.git` 與 `.DS_Store`；遇到 symlink 或特殊檔案直接報錯。

讀取端（`TarArchive.read` / `extract`）拒絕：

- 絕對路徑、空的、`.` 或 `..` 路徑元件；
- 硬連結、符號連結、裝置檔、FIFO，以及 pax / GNU 擴充標頭（只允許一般檔案與目錄）；
- 標頭 checksum 錯誤、非 ustar、重複路徑、缺少結尾區塊、資料被截斷；
- 超過 256 MiB（`TarArchive.Limits.app`，App 的上限；清單自己的上限預設 64 MiB，見 `maxBundleMiB`）或超過 10,000 個項目。未壓縮的 tar 展開後不會比本身大，所以封存大小同時限制了解開後的大小。

解開時只寫入全新的目錄，檔案以「不覆寫」方式建立，權限一律正規化為 0644 / 0755。

## 登錄檔格式（`lists/<清單>/plugins/<id>.json`）

插件的 id 就是檔名。作者用 `market-tool publish` 或 `release` 產生，平常只有三個欄位：

```json
{
  "authorKey": "ssh-ed25519 AAAA…",
  "commit": "0123456789abcdef0123456789abcdef01234567",
  "repo": "https://github.com/OWNER/example-plugin"
}
```

| 欄位 | 誰寫 | 說明 |
|---|---|---|
| `repo` | 作者 | https 的 git repo。閉源插件填放 release 和 README 的公開 repo。 |
| `commit` | 作者 | 發佈用的 commit，完整 40 碼。 |
| `path` | 作者 | 插件在 repo 裡的子資料夾。 |
| `authorKey` | 作者 | SSH Ed25519 公鑰。上架後不能換。 |
| `prebuilt` | 作者 | 作者自己編譯的插件包的 https 網址。有這個欄位就是 `prebuilt`。 |
| `closedSource` | 作者 | `true`：沒有公開原始碼。要和 `prebuilt` 一起用，repo 裡要有 `README.md`。 |
| `verified` | 市場 | `{ sha256, by }`：有人編出同樣的檔案。只對那個雜湊有效，作者發新版時會自動拿掉；閉源的不能有。 |
| `minimumVersion`、`revocationReason` | 市場或作者 | 撤銷和下架，同 index 的同名欄位。 |
| `port` | 市場 | 別人的 Gopeed 擴充或使用者腳本，見下面。 |

不認得的欄位一律報錯（多半是拼錯，`closedSource` 拼錯不能靜靜地過）。登錄檔不能刪：
`build-index --previous <目前發佈的 index>` 會比對，目前的 index 裡有、登錄檔卻沒有的就拒絕；同一個版本的雜湊變了、作者公鑰換了也拒絕；serial 必須比它大。
CI 從 `market.json` 的 `siteURL` 抓目前的 index，用清單的公鑰（換金鑰時用 `previousPublicKey`）驗章後傳給它。

`market.json` 的欄位見範本的 README。

### 編譯（`indium-build.json`）

放在插件自己的資料夾，作者和 CI 都照它做（`BuildRecipe`）。欄位見 [CONTRIBUTING.md](../market-template/CONTRIBUTING.md) 的「要編譯的插件」。

為了讓兩邊結果一樣，`Builder` 這樣跑：

- 只拿 commit 裡的檔案，放在容器的 `/src`，沒有 `.git`。有些工具會把 commit 編號寫進產物，而雜湊就寫在那個 commit 裡，這樣永遠對不上。
- 映像用雜湊寫死；`SOURCE_DATE_EPOCH`、時區、語系、`HOME` 固定；看不到主機的環境變數。
- 容器沒有任何 capability，不能提升權限；網路是開的（要抓相依套件）。
- 先刪 `clean` 的路徑，不用提交在 repo 裡的產物。

### `port`：移植別人的擴充

原作者的檔案不動，也不需要原作者簽章；由移植的人在 fork 裡簽發佈用的 commit。

| 欄位 | 說明 |
|---|---|
| `compat` | `gopeed@2` 或 `userscript@1` |
| `permissions` | 審查者從程式碼整理出來的權限 |
| `name`、`summary`、`author`、`homepage`、`minAppVersion` | 選填，蓋過原作者寫的 |
| `build` | 選填，和 `indium-build.json` 同格式 |
| `pins` | 只有使用者腳本：`@require`／`@resource` 的網址 → sha256 |

打包時會在擴充的檔案旁邊加一份 `plugin.json`（`PortRecord`）：市場的 id、版本、`compat`、審過的權限。
App 照它認 id；沒有的話 App 會從作者和名稱推出 id（例如 `monkeyWie.youtube`），那不一定是市場能用的 id。

### 使用者腳本

使用者腳本（`.user.js`）在 App 裡轉成附加腳本型插件（`type: "script"`，見 architecture.md「使用者腳本和附加腳本」）。

- `port.build` 只能用 `include` 挑檔案，**不能有 `command`**，CI 不跑作者的程式。
- 版本用腳本的 `@version`，沒寫就不收。
- `permissions.network` 是審查者確認過的 `@connect`。`@connect example.com` 在 App 裡包含子網域，寫成 `*.example.com`。
  目前網頁的網站（`self`）不用寫。
- `pins`：腳本的 `@require`／`@resource` 網址（照腳本寫的，含 `#` 後面）→ 審查時看到的檔案的 sha256。
  網址本身帶 `#sha256=`（或 sha384、sha512；十六進位或 base64，Tampermonkey 的寫法）的不用再寫。

`market-tool build --entry <登錄檔>` 挑好檔案以後（`UserscriptPacker`）：

1. 刪掉來源裡的 `require/`、`resource/`（不信任 repo 裡放好的檔案）。
2. 抓每個 `@require`、`@resource`（http 或 https），比對網址裡的雜湊和 `pins`，放到 `require/<網址的 FNV-1a 64 位元十六進位>.js`、
   `resource/<同樣的雜湊>`。內容和雜湊不符就失敗。上限：每個 `@require` 8 MB、全部 16 MB；`@resource` 全部 4 MB。
   `@icon`（或 `@iconURL`、`@defaulticon`、`@icon64`）也抓，放在 `resource/<同樣的雜湊>`：只拿來顯示，不用固定雜湊，
   抓不到或太大不算失敗，審查報告提一句，App 用預設圖示。完整版側載時 App 用同一段程式在安裝那一次抓（`UserscriptPacker.fetchFiles`）。
3. 寫 `plugin.json`（上面的 `PortRecord`）。
4. 用 App 的轉換程式讀一次，讀不了、或有 `@require`／`@resource` 沒放進去就失敗。

**沒有固定雜湊的檔案**，審查和發佈時不一樣：

- 審查（`build-plugin.sh` 多給一個報告檔，等於 `market-tool build --report`）：照樣做，報告列出檔案的 sha256 和要貼進登錄檔的 `pins`。
- 發佈：失敗。所以審查到發佈之間 CDN 上的檔案換了，不會發佈沒審過的內容。

**審查報告**接在 PR 留言的權限差異後面，第一行是 `<!-- userscript-warnings: N -->`，N 大於 0 就列成完整審查。內容有：

- 腳本的資訊、`@license`（沒寫的要作者同意才能上架：市場會重新散布）、執行時機、跑在哪個 world；
- 套用的網址（`@match`／`@include`／`@exclude`），所有網站都跑、`@include` 用正規表示式的會標出來；
- `@grant` 分類，不支援的列出來；跑在網頁的 world 又用經過 app 的 `GM_*` 會標出來；
- 連線：腳本的 `@connect`、登錄檔的 `permissions.network`、轉換後實際能連的，兩邊對不上的標出來；
- 每個 `@require`／`@resource` 的大小、sha256、固定的方式；壓縮或混淆過的 `@require` 要比對函式庫的正式版本；
- 腳本本身有沒有壓縮或混淆的跡象（很長的行、`eval`、`new Function`、`atob`、`_0x…` 變數名、packer）。

### Gopeed 擴充

Gopeed 沒有權限模型，`port.permissions` 由審查者從程式碼整理。`build.include` 至少要有 `manifest.json` 和它用到的腳本。
作者自己維護的 Gopeed 擴充也可以不用 `port`：在 repo 裡放一份 `plugin.json`（`id`、`version`、`compat: "gopeed@2"`、`permissions`），就照一般插件上架。
開發用的範例（`Samples/gopeed-sample-*`）是這樣做的。

## 信任模型

**唯一的信任根是市場公鑰。** Indium SE 把官方市場的公鑰編進 App；完整版的使用者自行輸入市場 ID、名稱、index 網址與公鑰，並與市場公布的指紋比對。

| 角色 | 信任程度 |
|---|---|
| 市場公鑰 | 完全信任；決定哪些 index 有效。 |
| 簽署金鑰持有者（publish job） | 完全信任；金鑰只存在 GitHub environment secret，只有 main 分支的 publish job 能取得。 |
| 維護者 | 信任其審查。但換不掉已經裝好的插件：那要作者的金鑰。 |
| 插件作者 | `build`：不信任，只能透過被審查的 commit 影響插件包。`prebuilt`：市場選擇相信，App 會告訴使用者。 |
| 插件建置指令 | 不信任；只在沒有 secret、唯讀權限的獨立 job 中執行。 |
| 鏡像、CDN、GitHub Pages、Releases | 不信任；只負責傳送位元組，內容由已簽署 index 中的 sha256 與 size 驗證。 |
| GitHub 本身 | 信任其託管 registry 與執行 CI。GitHub 帳號或 Actions 被攻破可能導致金鑰外洩。 |

| 威脅 | 對策 |
|---|---|
| 鏡像竄改 bundle | 已簽署 index 記載 sha256 與 size，不符就換下一個鏡像。 |
| 竄改 index | Ed25519 簽章；驗證通過前不解析 JSON。 |
| 重放舊 index（帶回已撤銷或有漏洞的版本） | `serial` 只增不減，用戶端記住每個市場看過的最大 serial。 |
| 凍結攻擊（一直提供同一份舊但有效的 index） | `expiresAt`（預設 30 天）；publish 每週排程重簽。 |
| 作者推送惡意更新 | 每個版本都是 PR；commit 固定。開了 `autoApprove` 的清單，沒有要更多權限的更新不經過人，擋不住這一種，所以預設關。 |
| 市場（或入侵市場的人）把插件換成惡意版本 | 每一版都要有作者簽章，App 記住第一次安裝時的作者公鑰，換了就拒絕更新。只保護已經裝了的人。 |
| 作者簽過的舊版被拿來回頭裝 | App 拒絕比已安裝版本舊的更新。 |
| 插件悄悄從原始碼編譯改成作者自己編譯或閉源 | 來源寫在簽過章的清單裡，App 在更新前再問一次；登錄檔的差異也會標成完整審查。 |
| 發佈過的版本被換內容 | `build-index` 比對目前的 index，同一版雜湊變了就拒絕；重簽時沿用發佈過的檔案。 |
| tag 被移動 | 只接受 40 碼 commit SHA。 |
| 提交的 `dist/` 與原始碼不符 | 編譯前先刪除 `clean` 路徑。 |
| 審查後 CDN 上的使用者腳本的 `@require`／`@resource` 被換掉 | 發佈時重新抓，比對網址裡的雜湊和登錄檔的 `pins`，不符或沒固定就失敗；repo 裡放的 `require/` 不採用。App 不在裝置上抓程式碼。 |
| 惡意建置腳本竊取簽署金鑰 | 建置在無 secret 的獨立 job；簽署 job 不執行插件程式碼，market-tool 在該 job 內從固定 commit 編譯。 |
| 惡意 tar（路徑穿越、symlink、裝置檔） | 讀取端拒絕，解開到全新目錄且不覆寫。 |
| 超大回應耗盡記憶體 | 先下載到暫存檔再檢查大小：index ≤ 16 MiB、簽章 ≤ 4 KiB、bundle 必須等於記載的 size 且 ≤ 256 MiB。 |
| 已上架的插件被發現有惡意 | `minimumVersion`（下架是 `"inf"`）加 `revocationReason`；不能再裝，已安裝的照常能用但會提醒原因（使用者定：只擋安裝）。上架過的插件不能從 index 刪掉，免得撤銷傳不到。 |
| 拿有效簽章的舊安裝檔裝回被撤銷的版本 | 匯入前先重新拉 index；拉不到就用存下的 index。只有從沒拿到過含這筆撤銷的 index 時擋不住。 |
| 簽署金鑰外洩 | 產生新金鑰、重新發布，並請使用者更新公鑰（官方市場需發新版 App）。目前沒有自動金鑰輪替。 |

## 用戶端檢查（`MarketClient`）

`fetchIndex(_ source:)`，依序：

1. 同時下載 `index.json` 與 `index.json.sig`（不使用本機快取）。HTTP 非 2xx、index 超過 16 MiB、簽章超過 4 KiB 都視為失敗。
2. 用 `source.publicKey` 對原始位元組驗證 Ed25519 簽章（`MarketVerifier.verify`）。
3. 解析並驗證：`schema` 必須為 1；`market.id`、插件 id、commit、sha256 格式正確；插件 id 不重複；每個插件至少一個下載網址，有 `bundle` 的一定要有 `release.authorKey` 和 `release.commit`。
4. `expiresAt` 必須晚於現在。
5. `market.id` 必須等於 `source.id`（防止拿別的市場的有效 index 冒充）。
6. `serial` 必須 ≥ 該市場上次看到的 serial（相等可接受），否則 `MarketError.rollback`。
7. 把 serial 存入 `KeyValueStore`（鍵為 `market.<id>.serial`）。比較與寫入在鎖內完成。

`previewIndex(indexURL:publicKey:)` 只做 1–4，不讀寫 serial。用於「新增更新源」畫面（`MarketClient.sources(at:)`）：從使用者貼的網址找到清單和公鑰，
用它驗章，ID 和名稱取自 index，列出公鑰指紋讓使用者比對。

`downloadBundle(_ entry:into:)`：

1. 作者簽章要對（見「`release` 和作者簽章」）；`bundle.size` 不可超過 256 MiB，且至少有一個網址。
2. 依序嘗試 `bundle.urls`：下載到暫存檔 → HTTP 2xx → 檔案大小等於 `size` → SHA-256 等於 `sha256`。任何一步失敗就換下一個網址。
3. 全部失敗時拋出 `MarketError.allMirrorsFailed`，依序列出每個網址的錯誤。
4. 驗證通過後解開到 `<directory>/<id>-<uuid>/` 這個全新目錄並回傳。解開失敗會刪除該目錄並直接拋錯，不再嘗試其他鏡像（位元組與簽署內容相同，換鏡像也一樣）。

App 端的責任（不在 DMMarket 內），以及 v0.3 做到哪裡：

| 責任 | 現況 |
|---|---|
| 安裝前顯示權限 | 做了（2026-12-22）。按「安裝」先下載、驗證，再打開 `MarketInstallView` 列出實際生效的權限，使用者按「安裝」才裝。更新時，權限沒變多就直接裝；變多才列出多要的權限再問（使用者腳本看 `@grant`、網站、`@connect`）。 |
| 記住作者 | 做了（2026-12-22）。`PluginState/<id>/release.json` 記下版本、sha256、來源、作者公鑰（`InstalledRelease`）。更新時作者公鑰不同、或版本比較舊，就拒絕並說明原因。移除再重裝會重新記。 |
| 顯示來源 | 做了（2026-12-22）。列表、安裝畫面、插件設定頁標「從原始碼編譯」「未核對原始碼」「未公開原始碼」。來源比已安裝的弱時，更新前一定再問一次。 |
| 權限以審查過的為準 | 做了（2026-12-22）。`PluginManifest.limit(to:)` 把每一區壓到 index 的 `permissions` 以內，存進 `reviewed.json`，每次載入都套用。索引對已安裝的版本改了權限時，變少會立刻套用，變多要等使用者更新。Gopeed 擴充和使用者腳本自己沒寫權限，只壓連線和瀏覽的主機。 |
| 提醒已安裝的被撤銷版本 | 做了（2026-12-20 先做成停用，2026-12-21 改成只提醒）。`PluginRegistry.minimumVersions` 和 `revocationReasons` 存每個插件的最低版本和原因；被撤銷的插件照常執行。插件列表標「已下架」或「版本已撤銷」並列出原因，設定頁頂端和打開插件時也提醒。 |
| 及時知道撤銷 | 每份驗過的 index 存在 `MarketIndexes/<市場 id>.json`，啟動時就套用，過期的也套用。打開「插件管理」每次都重新拉，「插件」分頁離上次超過 6 小時才拉。移除的市場的 index 留著，它的插件照樣受撤銷管。 |
| 不能再安裝被撤銷的版本 | 做了。「插件管理」不列出下架的插件；`MarketClient.downloadBundle` 對不能安裝的項目丟 `MarketError.revoked`。安裝檔的檢查跟安裝檔一起做。 |
| 依 `canRun` 處理無法執行的插件 | 顯示「此版本不支援」，不能安裝；沒有隱藏。 |
| 更換市場公鑰（市場重建）時用 `forgetMarket(id:)` 重置 serial | 移除市場時一律重置，所以移除再加回同一個市場不會保留 serial。 |
| 移除更新源 | 從它安裝的插件算「已下架」（`PluginRegistry.setSources`，2026-12-22 使用者定）：照常能用，不能再安裝或更新；把更新源加回來就恢復。 |
| 停用更新源 | 不列出它的插件、不檢查更新；已安裝的不受影響，也不算下架。 |

「更新」按鈕和撤銷比對用的都是已安裝插件 `plugin.json` 的 id 和版本，不是 index 的值。
所以 bundle 裡 `plugin.json` 的版本要和登錄檔一致，否則 App 會一直顯示「更新」，依版本的撤銷也對不上。

## 官方市場與自訂市場

- 官方市場在 `https://indium-app.github.io/`，分兩份清單，金鑰不同：
  - `se.json`（市場 ID `official`，更新源裡叫「Indium 插件列表(SE)」，網頁在 `/se/`）：Indium SE 和完整版都有。
  - `extra.json`（市場 ID `official-extra`，更新源裡叫「Indium 插件商店(Extra)」，網頁在 `/extra/`）：比較難上架 App Store 的插件，只有完整版有。
  - 網頁上只寫名稱，不解釋兩份差在哪裡；「上架說明」的連結只放在 Extra 那一頁（使用者 2026-12-28 定）。
  - 兩把正式公鑰在 `Packages/DMApp/Sources/DMApp/Core/Services/MarketService.swift` 的 `OfficialSource`（2026-12-22 產生）；私鑰是 `indium-app/indium-app-website` 的 `signing` 環境裡的 secret。
- **更新源**（`SourceList`、`UpdateSource`，DMMarket；使用者 2026-12-22 定）：一行一個，像 SideStore。
  - Indium SE 固定只有 `se.json`，沒有設定頁，畫面上也不顯示更新源的名稱。
  - 完整版預裝三條：`se.json`、`extra.json`、「未簽名插件」（`local`，沒有網址和公鑰：從資料夾或 `.user.js` 安裝的）。
    地位相同，都可以刪除、停用、啟用、加回。清單存在 `markets.json`；預設三條的網址和公鑰永遠用 App 裡的，換版本就會跟著換。
  - 新增別人的：貼一行網址（`SourceAddress`）。可以是清單（`…/index.json`），也可以是網站首頁。公鑰寫在網址後面（`#key=<base64>`），
    沒寫就從網站的 `lists.json` 拿，都沒有才要使用者填。App 先抓清單、驗簽章，列出名稱、插件數和公鑰指紋，使用者比對後才新增。
    第一次是相信網站給的公鑰，之後清單換了公鑰就不採用。
  - **順序有意義**：各更新源的插件合成一張清單，名稱或 id 相同時用排在前面的更新源的（`PluginOffer.merged`）；
    已經裝了的（不管從哪裡裝）不再列出，除非它已下架。更新只看它原本的更新源。
  - ID 是插件的命名空間，所以不能用 `official`、`official-extra`、`local`、`builtin`；刪掉的更新源如果還有插件裝著，
    同一個 ID 要同一把公鑰才能加回，別人不能接手那些插件。
  - 目錄網頁上的「加入更新源」是 `indium://source?url=<編碼過的網址，含 #key=>`，只會打開填好的新增畫面。
- 所有市場同一格式，任何人都可以 fork `market-template/` 自架。

## 在 Linux 上執行 market-tool

macOS 和 Linux 都能編譯（Swift 6；Apple 上用 CryptoKit，其他平台用 swift-crypto）。CI 用 `ubuntu-24.04`，因為要跑容器。
同樣的檔案在兩邊打包出來的位元組相同。

## 已知限制

- 作者金鑰不能輪替：掉了或外流，就要換一個 id 重新上架。
- 市場每份清單一把簽章金鑰，沒有自動輪替或多重簽章。
- 同一次 publish 的各個工作共用 artifact 空間，理論上惡意的編譯指令可以蓋掉別的插件的 artifact。
  插件包一定要是作者簽的那一個，所以只會讓發佈失敗，換不掉內容。
- `prebuilt` 的內容和原始碼一不一致沒有人保證，除非標了 `verified`。
- `MarketSource` 只有一個 index 網址，index 本身沒有鏡像清單（插件包有）。index 已簽署並受 serial 保護，日後加入 index 鏡像是安全的。
- CI 流程只有 GitHub Actions 的。
