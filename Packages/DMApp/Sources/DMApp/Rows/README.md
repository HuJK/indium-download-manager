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
Android 的接法：`Android/Core/Sources/IndiumAndroid/Pages/Rows.swift`、`Pages/Places.swift`、`FilmWindow.swift`。

由程式自己排的：
- 任務頁：`groups(above:)`、`recording(_:)`、`torrent(_:)`、`options(of:showsDetails:onDetails:)`。
- 設定：`sourcesPage()`、`licensesPage(_:)`（給它自己的清單）、`FirewallPages`、`PluginSettings`。「一般」和「關於」在各自的程式。
- `pageToAdd(_:)`、`pageToInstall(_:)` 只做出頁面，開在哪裡由程式決定。
