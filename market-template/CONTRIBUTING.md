# 上架插件

一個指令就會編譯、簽章、發 PR。維護者看過、合併，就上架了：

```sh
market-tool publish ./my-plugin --store OWNER/REPO --list index --key ~/.ssh/indium-release.pub
```

<!-- list names -->
`OWNER/REPO` 是這個 repo，`index` 是清單的名稱（`lists/` 底下的資料夾名）。
<!-- /list names -->

<!-- own section -->

## 第一次準備

1. **公開的 git repo**，根目錄或某個子資料夾有 `plugin.json`。
2. **一把發佈專用的金鑰**，每一版都用它簽：

   ```sh
   ssh-keygen -t ed25519 -f ~/.ssh/indium-release
   ```

   **請備份私鑰。** App 只接受同一把金鑰簽的更新。不要拿平常簽 commit 的那把，也不要放進 CI。
3. **工具**：`git`、GitHub 的 [`gh`](https://cli.github.com)（先 `gh auth login`）、`jq`、Swift 6（macOS 或 Linux）；要編譯的插件還要 Docker。
   在這個 repo 裡編譯 `market-tool`，最後一行印出它的位置：

   ```sh
   scripts/install-market-tool.sh
   ```

## 發佈和更新

改 `plugin.json` 的 `version`，commit、push，再跑開頭的指令。它會：

1. 從 commit 裡的檔案做出插件包，算出 sha256。
2. 做一個寫著這個雜湊、用你的金鑰簽章的 commit，掛在 tag `v<版本>` 上（插件在子資料夾時是 `<id>-v<版本>`），不會進你的分支。
3. 列出接下來要做的事，問你要不要繼續。
4. 推 tag，對這個 repo 發 PR。

PR 只加一個檔案 `lists/<清單>/plugins/<id>.json`，更新時只改 `commit`：

```json
{
  "authorKey": "ssh-ed25519 AAAA…",
  "commit": "發佈用 commit 的 40 碼 SHA",
  "repo": "https://github.com/you/my-plugin"
}
```

CI 重做一次插件包、驗簽章，把報告留言在 PR。

- 發佈過的版本不能換內容，有錯就發下一版。
- 更新要更多權限、改成自己編譯、或改成閉源，使用者更新時會再被問一次。
- 清單開了 `autoApprove` 時，同一把金鑰簽的、沒有要更多權限的更新會自動合併。

## 三種插件

| | 你要準備 | 目錄做什麼 | 使用者看到 |
|---|---|---|---|
| 原始碼就是成品（JS） | 不用 | 照你的 commit 打包，比對雜湊 | 從原始碼編譯 |
| [要編譯的](#要編譯的插件) | `indium-build.json` | 在同樣的容器裡重新編譯，比對雜湊 | 從原始碼編譯 |
| [自己編譯的](#自己編譯的插件) | 編好的檔案，指令加 `--prebuilt` | 下載、比對雜湊，不編譯 | 「未核對原始碼」或「未公開原始碼」 |

清單收哪幾種，寫在 `market.json` 的 `accepts`：`build` 是前兩種，`prebuilt` 是第三種。沒寫就只收 `build`。

## 要編譯的插件

在插件的資料夾放 `indium-build.json`。你的電腦和目錄的 CI 都照它編譯，結果必須一模一樣：

```json
{
  "image": "docker.io/library/node@sha256:<64 碼>",
  "command": "npm ci --ignore-scripts && npm run build",
  "outputDir": "dist"
}
```

| 欄位 | |
|---|---|
| `image` | 容器映像，用 `@sha256:` 寫死，不收 tag。用 `docker buildx imagetools inspect node:22-slim` 查 `Digest` |
| `command` | 在插件資料夾裡執行（`sh`） |
| `outputDir` | 編好的插件包在哪個資料夾，預設 `.`。`plugin.json` 要在它的最上層 |
| `include` | 只放這些路徑。`outputDir` 是 `.` 時通常要寫，不然 `node_modules` 也會進去；有翻譯就記得列 `locales` |
| `clean` | 編譯前先刪的路徑，預設是 `outputDir`。`outputDir` 是 `.` 時一定要寫 |
| `platform` | `linux/amd64` 或 `linux/arm64`。CI 是 amd64，結果和平台有關時要寫 |

不用編譯、只想放一部分檔案時，只寫 `include` 就好。

跑兩次，印出的 `sha256` 要相同：

```sh
market-tool build ./my-plugin --out /tmp/test.tar
```

不同的話，看看是不是相依套件沒鎖版本（用 `npm ci`）、編譯時抓了會變的東西、產物裡有亂數或時間、Mac 上編成了 arm64。
`SOURCE_DATE_EPOCH`、時區、語系已經固定好。編譯時看不到 `.git`，版本從檔案讀。

## 自己編譯的插件

```sh
market-tool publish ./my-plugin --prebuilt ./out --store OWNER/REPO --list index --key ~/.ssh/indium-release.pub
```

- `./out` 是編好的資料夾，或 `market-tool pack` 打包好的檔案。`plugin.json` 要在最上層。
- 它會放進你 repo 的 GitHub release，目錄再留一份給 App 下載。
- 有人照你的原始碼編出一樣的檔案後，維護者可以標成「已核對原始碼」。

不公開原始碼就再加 `--closed-source`。repo 還是要公開，`README.md` 寫清楚連哪些伺服器、送出什麼資料、要不要帳號或付費、有問題找誰。
可以壓縮程式碼，不能刻意混淆。**發 PR 就是同意這個目錄重新散布你的檔案。**

插件可以用任何授權，不會因為用了 `indium.*` 就要公開原始碼（App 原始碼裡的 `LICENSE.PLUGINS.md`）。

## 維護者會看什麼

- 程式做的事和說明一樣。
- 權限只要剛好需要的。真的要連任意網站，`network` 才寫 `*`。
- 用到別人的東西，授權允許重新散布。
- 沒有刻意混淆的程式碼。
- **守護進程要遵守每個任務的防火牆。** 替任務開的每一條連線都要照 `firewall` 參數，包括 UDP、查網域、轉址和函式庫開的連線。中途變了要馬上套用，看不懂就拒絕連線。不屬於任何任務的連線（例如 DHT）寫在 README。

一個 PR 只放一個插件，不要改 `scripts/`、`.github/`、`pages/`、`market.json`。

## 下架

發 PR 在你的檔案加上 `"minimumVersion": "inf"`，可以加 `"revocationReason"` 說明原因。只撤掉舊版時，寫修好的版本號。
不要刪掉檔案，刪了 App 就收不到消息。已經裝好的照常能用，App 會提醒使用者。

## 金鑰掉了

不能換。用新的金鑰和新的 `id` 重新上架，舊的下架，`revocationReason` 寫上新插件的名字。私鑰外流也一樣，請馬上下架。

## 別人的 Gopeed 擴充和使用者腳本

不用改原作者的檔案，由移植的人簽章。先確認授權允許重新散布，fork 一份，再自己寫登錄檔，多一個 `port`：

```json
{
  "repo": "https://github.com/OWNER/gopeed-extension-xxx",
  "commit": "0000000000000000000000000000000000000000",
  "authorKey": "ssh-ed25519 AAAA…",
  "port": {
    "compat": "gopeed@2",
    "author": "原作者",
    "summary": "一行說明",
    "permissions": { "network": ["api.xxx.com"], "tasks": true },
    "build": { "include": ["manifest.json", "dist"] }
  }
}
```

在 fork 裡簽一版，它會把 `commit` 填好：

```sh
market-tool release ./gopeed-extension-xxx --entry lists/index/plugins/xxx.json --key ~/.ssh/indium-release.pub --out ./out
```

把 tag 推到 fork，把 `out/xxx.json` 放回 `lists/index/plugins/`，發 PR。

| `port` 的欄位 | |
|---|---|
| `compat` | `gopeed@2` 或 `userscript@1` |
| `permissions` | 自己從程式碼整理。使用者腳本看 `@connect`，`@connect example.com` 寫成 `*.example.com` |
| `name`、`summary`、`author`、`homepage`、`minAppVersion` | 沒寫就用原作者寫的 |
| `language`、`defaultLanguage`、`locales` | 原文的語言、預設的語言、翻譯。不確定原文是什麼語言就不要寫 |
| `build` | `indium-build.json` 的內容。使用者腳本只能寫 `include`，放那個 `.user.js` |
| `pins` | 使用者腳本的 `@require`、`@resource` 的雜湊。網址後面寫了 `#sha256=…` 的不用 |

要貼哪些 `pins`，先跑一次，報告會列出來：

```sh
market-tool build ./my-script --entry lists/index/plugins/xxx.json --out /tmp/test.tar --report report.md
```

## 不能用 `publish` 的時候

`market-tool release` 做同樣的事但不連網路，之後自己推 tag、發 PR。插件不在 GitHub 上，或編好的檔案要放在別的地方（`--prebuilt-url`）時用它。

## 常見的錯誤訊息

| 訊息 | 怎麼辦 |
|---|---|
| `commit your changes first` | 插件包從 commit 做，先 commit |
| `the tag v1.0.0 exists` | 這一版發過了，把 `version` 改大。上次沒發成功時，可以 `git tag -d v1.0.0` 再來 |
| `this plugin is published with the author key …` | 要用第一次上架的那把金鑰 |
| `this list only takes plugins it can build from source` | 這份清單不收自己編譯的 |
| `The author signed the bundle …, but this one is …` | 目錄編出來的和你簽的不一樣，見[要編譯的插件](#要編譯的插件) |
| `a build command needs an "image" pinned by digest` | `image` 要寫 `@sha256:…` |
