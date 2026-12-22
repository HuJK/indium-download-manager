# 上架插件

寫好的插件怎麼放進這個插件目錄。平常只要一個指令，它會編譯、簽章、對插件目錄的 repo 發 PR；維護者看過、合併，就上架了。

```sh
market-tool publish ./my-plugin --store OWNER/REPO --list index --key ~/.ssh/indium-release.pub
```

`OWNER/REPO` 是這個 repo，`index` 是清單的名稱（`lists/` 底下的資料夾名）。

## 你的插件是哪一種

| | 原始碼就是成品 | 要編譯，目錄重新編譯 | 自己編譯，目錄選擇相信 |
|---|---|---|---|
| 適合 | 純 JS、只有宣告的插件 | TypeScript、Go、Rust… | 編譯太重、CI 跑不動的；閉源的 |
| 你要多準備 | 不用 | `indium-build.json` | 自己編好的檔案 |
| 目錄做什麼 | 照你的 commit 打包，比對雜湊 | 在同樣的容器裡重新編譯，比對雜湊 | 下載你的檔案，比對雜湊，不執行裡面的東西 |
| 使用者看到 | 從原始碼編譯 | 從原始碼編譯 | 「未核對原始碼」或「未公開原始碼」 |

三種的步驟一樣，差別只在指令多不多 `--prebuilt`。
每份清單收哪幾種寫在 `market.json` 的 `accepts`：`build` 是前兩種，`prebuilt` 是第三種。沒寫就只收 `build`。

## 第一次準備

1. **插件放在公開的 git repo**，根目錄（或某個子資料夾）有 `plugin.json`。
   名稱、版本、摘要、權限都從 `plugin.json` 讀，不用另外填表。`id` 是 1–64 個小寫英文、數字、`.`、`_`、`-`，上架後不能改。
2. **一把發佈專用的金鑰**，每一版都用它簽：

   ```sh
   ssh-keygen -t ed25519 -f ~/.ssh/indium-release
   ```

   **請備份私鑰。** App 只接受同一把金鑰簽的更新，掉了就只能換一個 `id` 重新上架（見「金鑰掉了」）。
   不要拿平常簽 commit 的那把，也不要放進 CI。
3. **工具**：`git`、GitHub 的 [`gh`](https://cli.github.com)（先 `gh auth login`）；要編譯的插件還要 Docker。
   `market-tool` 要從原始碼編譯，需要 Swift 6（macOS 或 Linux）和 `jq`。在這個 repo 裡跑，最後一行會印出它的位置：

   ```sh
   scripts/install-market-tool.sh
   ```

## 發佈

先把 `plugin.json` 的 `version` 改好、commit、push，再跑開頭那個指令。它會：

1. 從 commit 裡的檔案做出插件包（沒 commit 的不算），算出 sha256。
2. 做一個發佈用的 commit：檔案和你最新的 commit 一樣，訊息裡寫著插件包的雜湊，用你的金鑰簽章。
   這個 commit 只掛在 tag `v<版本>` 上（插件在子資料夾時是 `<id>-v<版本>`），不會出現在你的分支裡。
3. 列出接下來要做的事，問你要不要繼續。答 `n` 就什麼都沒發生。
4. 推 tag，然後對這個 repo 發 PR（沒有寫入權限時會先 fork）。

PR 只加一個檔案，`lists/<清單>/plugins/<id>.json`：

```json
{
  "authorKey": "ssh-ed25519 AAAA…",
  "commit": "發佈用 commit 的 40 碼 SHA",
  "repo": "https://github.com/you/my-plugin"
}
```

接著 CI 會重做一次插件包、驗簽章，把結果留言在 PR。維護者合併後，CI 把插件包放進這個 repo 的 release、更新清單，App 就看得到了。

## 要編譯的插件

在插件的資料夾放一個 `indium-build.json`。你的電腦和目錄的 CI 都照它編譯，結果必須一模一樣。

```json
{
  "image": "docker.io/library/node@sha256:<64 碼>",
  "command": "npm ci --ignore-scripts && npm run build",
  "outputDir": "dist"
}
```

| 欄位 | 說明 |
|---|---|
| `image` | 編譯用的容器映像，要用 `@sha256:` 寫死；tag 會變，不收。查法：`docker buildx imagetools inspect node:22-slim`，看 `Digest` |
| `command` | 在插件資料夾裡執行的指令（`sh`） |
| `outputDir` | 編好以後哪個資料夾是插件包，預設 `.`。`plugin.json` 要在它的最上層 |
| `include` | 只放這些路徑（相對於 `outputDir`）。`outputDir` 是 `.` 時通常要寫，不然 `node_modules` 也會進去 |
| `clean` | 編譯前先刪的路徑，避免用到 commit 進去的舊產物。預設是 `outputDir`；`outputDir` 是 `.` 時一定要寫 |
| `platform` | `linux/amd64` 或 `linux/arm64`。CI 是 amd64；結果和平台有關時要寫 |

不用編譯、但只想放一部分檔案時，也可以只寫 `include`。

**確認結果每次都一樣。** 這個指令跑兩次，印出的 `sha256` 要相同：

```sh
market-tool build ./my-plugin --out /tmp/test.tar
```

不一樣的時候，常見原因是：

- 相依套件沒鎖版本。要有鎖定檔，用 `npm ci`，不要用 `npm install`。
- 編譯時抓了會變的東西，例如「最新版」或目前時間。`SOURCE_DATE_EPOCH`、時區、語系已經固定好。
- 產物裡有亂數或編譯時間。
- 在 Apple Silicon 的 Mac 上編的是 arm64，CI 是 amd64。加上 `platform`。

編譯時看不到 `.git`，所以不要靠 `git describe` 取版本，從檔案讀。

## 自己編譯的插件

這份清單的 `accepts` 要有 `prebuilt`。把編好的資料夾（或 `market-tool pack` 打包好的檔案）交給它：

```sh
market-tool publish ./my-plugin --prebuilt ./out --store OWNER/REPO --list index --key ~/.ssh/indium-release.pub
```

- `./my-plugin` 是你的 repo，發佈用的 commit 會簽在上面；`./out` 是編好的插件包，`plugin.json` 要在最上層。
- 插件包會放進你自己 repo 的 GitHub release。目錄下載後自己留一份，App 是從那一份下載的。
- 沒有人重新編譯過，所以維護者看得比較仔細，App 也會告訴使用者「未核對原始碼」。
- 之後如果有人照你的原始碼編出一模一樣的檔案，維護者可以標成「已核對原始碼」。

### 閉源插件

再加上 `--closed-source`。repo 裡不用有原始碼，但要是公開的，而且有一份 `README.md`，寫清楚：

- 會連哪些伺服器、送出什麼資料；
- 要不要帳號、要不要付費；
- 有問題找誰。

還有幾條規則：

- 可以壓縮程式碼，不能刻意混淆。維護者看不懂它在做什麼，就不收。
- **發 PR 就是同意這個插件目錄重新散布你的檔案。**
- App 會標「未公開原始碼」，而且不能標成「已核對原始碼」。

App 本身是 GPLv3，但有一份附加許可（App 原始碼裡的 `LICENSE.PLUGINS.md`）：插件可以用任何授權，不會因為用了 `indium.*` 就要跟著公開原始碼。

## 更新

改 `version`、commit、push，再跑同一個指令。PR 只會改 `commit` 那一行（自己編譯的還有檔案網址）。

- 發佈過的版本不能換內容。有錯就發下一版。
- 要更多權限的更新，使用者安裝時會再被問一次。
- 清單開了 `autoApprove` 的話，同一把金鑰簽的、沒有要更多權限的更新會自動合併；其他的由維護者看。
- 從「目錄編譯」改成「自己編譯」，或改成閉源，使用者更新時也會再被問一次。

## 維護者會看什麼

- 程式做的事和說明一樣，沒有偷偷連別的地方。
- 權限只要剛好需要的。`network` 不要寫 `*`，除非真的要連任意網站。
- 授權寫清楚，插件包裡用到別人的東西也允許重新散布。
- 沒有刻意混淆的程式碼。

一個 PR 只放一個插件，不要順便改 `scripts/`、`.github/`、`pages/`、`market.json`。

## 下架

發 PR 在你的檔案加上 `"minimumVersion": "inf"`，想說明原因就再加 `"revocationReason"`。不要刪掉檔案，刪了 App 就收不到下架的消息。
只想撤掉有問題的舊版時，把 `minimumVersion` 寫成修好的版本號。
已經裝好的插件照常能用，App 會提醒使用者。

## 金鑰掉了

沒有辦法換。用新的金鑰、新的 `id` 重新上架，舊的那個下架，`revocationReason` 寫上新插件的名字。
私鑰外流也一樣，請馬上下架舊的。

這條規則是保護使用者的：目錄被入侵、或維護者換人，都沒辦法把你的插件換成別的東西。

## 別人的 Gopeed 擴充和使用者腳本

這兩種不用改原作者的檔案，也不用原作者簽章，由移植的人（通常是維護者）簽。先 fork 一份，再自己寫登錄檔，多一個 `port`：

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

然後在 fork 裡簽一版，它會把 `commit` 填好：

```sh
market-tool release ./gopeed-extension-xxx --entry lists/index/plugins/xxx.json --key ~/.ssh/indium-release.pub --out ./out
```

把 tag 推到 fork，把 `out/xxx.json` 放回 `lists/index/plugins/`，發 PR。

- `permissions` 要自己從程式碼整理出來：Gopeed 沒有權限的概念；使用者腳本看 `@connect`，`@connect example.com` 寫成 `*.example.com`。
- `port` 還可以寫 `name`、`homepage`、`minAppVersion`；沒寫就用原作者寫的。
- 要編譯的擴充，把上面 `indium-build.json` 的內容寫在 `port.build`。
- 使用者腳本的 `compat` 是 `userscript@1`，`build.include` 只放那個 `.user.js`，不能有 `command`。
- 使用者腳本的 `@require`、`@resource` 會抓下來放進插件包，內容要用雜湊固定：網址後面加 `#sha256=…`，或寫在 `port.pins`。
  先用 `market-tool build <資料夾> --entry <登錄檔> --out /tmp/test.tar --report report.md` 跑一次，報告會列出要貼的 `pins`。
- 先確認原作者的授權允許重新散布。

## 不能用 `publish` 的時候

`market-tool release` 做同樣的事，但不連網路：插件包、登錄檔放在 `--out` 的資料夾，tag 留在你的 repo。
之後自己推 tag、發 PR。插件不在 GitHub 上、或 `--prebuilt` 的檔案想放在別的地方（`--prebuilt-url`）時用這個。

## 常見的錯誤訊息

| 訊息 | 怎麼辦 |
|---|---|
| `commit your changes first` | 插件包是從 commit 做的，先 commit |
| `the tag v1.0.0 exists` | 這一版發過了，把 `version` 改大。上次沒發成功、確定沒人用過時，可以 `git tag -d v1.0.0` 再來 |
| `this plugin is published with the author key …` | 用錯金鑰，要用第一次上架的那把 |
| `this list only takes plugins it can build from source` | 這份清單不收自己編譯的插件，換一份清單，或改用 `indium-build.json` |
| `The author signed the bundle …, but this one is …` | 目錄編出來的和你簽的不一樣，見「確認結果每次都一樣」 |
| `a build command needs an "image" pinned by digest` | `image` 要寫 `@sha256:…`，不能只寫 tag |
