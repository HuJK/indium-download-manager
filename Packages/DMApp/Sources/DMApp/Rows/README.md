# Rows：由一列一列組成的頁面，和影片播放的順序

給畫面用 Kotlin 畫的程式（`Android/`、`Desktop/`）共用。頁面上有什麼、按了會怎樣都寫在這裡；Apple 的 app 有自己的畫面（`App/`），不編這個資料夾。

手機和電腦不一樣的地方由程式回答，協定在 `RowsProgram.swift`、`Topic.swift`、`FilePlayer.swift`。這裡不寫「如果是 Android」或「如果是桌面」。

| 協定 | 誰來做 | 是什麼 |
|---|---|---|
| `RowsProgram` | `Bridge` | 選資料夾、發問、提醒，還有各自長得不一樣的列（存到哪裡、磁力連結、日期、紀錄） |
| `PagePlaces` | `Places` | 頁面開在哪裡：清單旁邊、某一頁後面、蓋在使用者現在的地方上面 |
| `TopicScreens` | `Kotlin` | 把 JSON 送給畫面，還有兩次之間最短隔多久 |
| `FilmScreen` | 播放畫面 | 只管放影片；下一部是哪一部、失敗了怎麼辦由 `FilePlayer` 決定 |

桌面版的接法：`Desktop/Core/Sources/Indium/Pages/Rows.swift`、`Pages/Places.swift`、`Player/FilmPage.swift`。

由程式自己排的：
- 任務頁：`groups(above:)`、`recording(_:)`、`torrent(_:)`、`options(of:showsDetails:onDetails:)`。
- 設定：`sourcesPage()`、`licensesPage(_:)`（給它自己的清單）、`FirewallPages`、`PluginSettings`。「一般」和「關於」在各自的程式。
- `pageToAdd(_:)`、`pageToInstall(_:)` 只做出頁面，開在哪裡由程式決定。

## Android 接手（做完就刪掉這一節）

1. `Android/Core/Package.swift` 的 exclude 拿掉 `"DMApp/Rows"`，換成 `"DMApp/Rows/README.md"`。
2. 刪掉 `Pages/` 的 Form、Fields、Firewall、Login、NewTaskPage（留下 `FolderPicker`）、PluginPages、PluginSettings、Questions、TaskPage，還有 `FilePlayer.swift`、`Bridge.swift` 的 `Topic`、`Places.swift` 的 `FormPage`、`Kotlin.swift` 的 `JSONValue.intValue`。`SettingsPages.swift` 只留 `settingsTab()` 和函式庫清單。
3. 補上協定，缺什麼編譯器會說。

`Bridge: RowsProgram`：

| 要有的 | Android 現在的做法 |
|---|---|
| `model`、`places`、`closeNewTask(_:)` | 原本就有 |
| `pageState` | `shell.pages` |
| `overlays` | `[shell.overlay]` |
| `viewID(of:)` | `WebViewPage` 的 `number`，寫成字串。`ui/Form.kt` 讀 `web.page` 的地方要從 `getInt` 改掉 |
| `pick(_:)` | `.folder`：原本的 `folder: .path`。`.contents`：原本的 `.address` 加 `copyFolder`，複製失敗就 throw。`.file(["js"])`：原本的 `pickScript`。使用者取消時要回答 nil，不然會一直等：`MainActivity` 的 `folders` 現在取消時什麼都不回 |
| `release(_:)` | 刪掉 `.contents` 的複本 |
| `ask(_:title:buttons:over:)` | `surroundings.ask`，不用理會 `over` |
| `remind(_:title:text:)` | 在前景回 false，會改用橫幅；不在前景就送系統通知，回 true |
| `forgetReminder(of:)` | 原本的 `Questions.forget` |
| `rootName` | `BuildFlavor.appName` |
| `saveRow(_:on:failed:_:)` | `Row.link`，用 `places.push(..., over: page.id)` 開 `FolderPicker` |
| `magnetRow(_:)` | "Share Magnet Link" 加 `shareText` |
| `text(of:)` | 原本的 `Kotlin.ask("date")` |
| `log(of:)` | `.string(plugin ?? "")`，`LogPage` 不用改 |

`Places: PagePlaces`：
- `Tab` 換成 `PageList`；頁面的 `open()`、`close()` 換成 `begin(on: Kotlin.self)`、`end()`。
- `open(_:_:)`：`.here`、`.window` 蓋在使用者現在的地方上面。原本由呼叫的人給 `above:`，現在 `Places` 自己判斷：`newTask != nil || !above.isEmpty` 就放 `above`，否則放 `sheets`。`.front(isHeld:)` 放 `above`。

`Kotlin: TopicScreens`：`pause` 是 `.zero`。

`FilmScreen`：`folder` 是暫存資料夾的 `Player`；`comeToFront`、`wait`、`open`、`steps`、`close` 是原本的 `player/show`、`wait`、`open`、`steps`、`close`。播放器說的話照舊交給 `hear(_:)`。

任務頁原本的順序：移動、`recording`、收回控制、`torrent`、`options`。

接手後要看一下的：
- 從來源清單點進一個來源，會接在「來源」頁後面；原本會把「來源」頁換掉。
- 「貼上」按鈕的標題帶著 "Paste"；`ui/Form.kt` 本來就改用系統的字。
- 播放器關掉時也會刪暫存資料夾。
