import DMCore
import Foundation

/// The review report for a userscript bundle (`UserscriptPacker`): what the script asks for, what the
/// app will let it do, and what a reviewer should look at. Markdown in Traditional Chinese, for the
/// registry's PR comment. Everything from the script is untrusted: it only appears inside code spans.
struct Review {
    var entry: RegistryEntry
    var meta: UserscriptMetadata
    var info: UserscriptCompat
    var manifest: PluginManifest
    var script: String
    var scriptData: Data
    var source: String
    var files: [UserscriptPacker.File]
    var unpinned: [String: String]

    /// The first line, `<!-- userscript-warnings: N -->`, lets CI read the count.
    func write() -> (warnings: [String], report: String) {
        let area = manifest.operation
        let rule = area?.scripts?.first
        let permissions = area?.permissions
        let grants = info.grants
        let pageWorld = permissions?.web?.script == "page"
        let network = permissions?.network ?? []
        var warnings: [String] = []

        // Who may use it
        if (info.license ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            warnings.append("沒寫 `@license`：插件目錄會重新散布這個腳本，要作者同意才能上架。")
        }
        // Where it runs
        // As the script wrote them: the app reads `@match` the way Tampermonkey does (`UserscriptMatch`).
        var rules: [String] = []
        for key in ["match", "include", "exclude", "exclude-match"] {
            for value in meta.values(key) {
                rules.append("`@\(key)` " + code(value))
                guard key == "match" || key == "include" else { continue }
                if UserscriptPacker.coversEverySite(value) {
                    warnings.append("套用到所有網站（`@\(key)` \(code(value))）：請作者縮小範圍或說明原因。")
                } else if key == "include", value.hasPrefix("/") {
                    warnings.append("`@include` 用正規表示式，請確認它比對的範圍：\(code(value))")
                }
            }
        }
        if (rule?.matches ?? []).isEmpty, (rule?.includes ?? []).isEmpty {
            warnings.append("沒寫 `@match` 或 `@include`：腳本不會在任何網頁上跑。")
        }
        // What it asks the app for
        let unsupported = manifest.unsupported ?? []
        if !unsupported.isEmpty {
            warnings.append("不支援的功能：\(unsupported.map(code).joined(separator: "、"))。裝得上，用到時會失敗（插件設定頁也會列出）。")
        }
        let requests = grants.contains { UserscriptConversion.requestGrants.contains($0) }
        let bridged = grants.filter { UserscriptConversion.bridgedGrants.contains($0) }
        if pageWorld, !bridged.isEmpty {
            warnings.append("跑在網頁的 world，又用 app 的功能（\(bridged.map(code).joined(separator: "、"))）："
                + "網頁改得到內建物件，腳本也可能把 `GM_*` 交給網頁。看它有沒有把 `GM_*` 或拿到的資料掛到 `unsafeWindow` 上。")
        }
        // Network
        let connects = info.connects.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if requests, connects.isEmpty {
            warnings.append("用 `GM_xmlhttpRequest` 但沒寫 `@connect`：只能連目前網頁的網站，除非登錄檔的 `permissions.network` 另外開。")
        }
        if connects.contains("*") { warnings.append("`@connect *`：要求連任何網站。") }
        if network.contains(where: { $0.raw == "*" }) {
            warnings.append("登錄檔的 `permissions.network` 有 `*`：可以連任何網站，還帶著宿主瀏覽器的 cookie。")
        }
        for host in connects where host != "*" && host.lowercased() != "self" {
            let bare = host.hasPrefix("*.") ? String(host.dropFirst(2)) : host
            if requests, !network.contains(where: { $0.matches(host: bare.lowercased()) }) {
                warnings.append("`@connect` \(code(host)) 不在登錄檔的 `permissions.network`：連不到。需要的話要加上。")
            }
        }
        let declared = UserscriptConversion.connectPatterns(connects)
        for pattern in network where pattern.raw != "*" {
            let host = pattern.raw.hasPrefix("*.") ? String(pattern.raw.dropFirst(2)) : pattern.raw
            if !declared.contains(where: { $0.matches(host: host) }) {
                warnings.append("登錄檔開了腳本沒寫在 `@connect` 的網站：\(code(pattern.raw))。")
            }
        }
        // Files
        for file in files {
            if file.url.lowercased().hasPrefix("http:") {
                // `@…` outside a code span would mention a GitHub user.
                warnings.append("`\(file.kind.split(separator: " ").first.map(String.init) ?? "")` \(code(file.url)) 用 http，不是 https。")
            }
            if !file.hints.isEmpty {
                warnings.append("`@require` \(code(file.url)) 壓縮或混淆過：確認它是函式庫的正式版本（比對官方發佈的檔案）。")
            }
        }
        if !unpinned.isEmpty {
            warnings.append("\(unpinned.count) 個 `@require`／`@resource` 沒有固定雜湊：審查後在登錄檔加上 `pins`（見下面），否則發佈會失敗。")
        }
        let scriptHints = UserscriptPacker.codeHints(source)
        if !scriptHints.isEmpty {
            warnings.append("腳本本身看起來壓縮或混淆過（看不懂的程式碼不收）：\(scriptHints.joined(separator: "；"))。")
        }
        for antifeature in info.antifeatures ?? [] {
            warnings.append("腳本自己標了 `@antifeature` \(code(antifeature))（廣告、追蹤、挖礦這類）：安裝畫面會顯示，確認說明屬實。")
        }
        if let icon = info.icon, !files.contains(where: { $0.kind == "@icon" }) {
            warnings.append("`@icon` 抓不到或太大，app 會用預設圖示：\(code(String(icon.prefix(120))))")
        }

        // Write it
        var md: [String] = ["<!-- userscript-warnings: \(warnings.count) -->"]
        md.append("#### 使用者腳本 \(code(info.name)) \(code(info.version ?? "?"))")
        md.append("")
        md.append("- 檔案：\(code(script))，\(scriptData.count) bytes，sha256 `\(Digest.sha256Hex(scriptData))`")
        if let namespace = info.namespace { md.append("- `@namespace`：\(code(namespace))") }
        if let author = info.author { md.append("- `@author`：\(code(author))") }
        md.append("- `@license`：" + (info.license.map(code) ?? "**沒寫**"))
        if let description = info.description { md.append("- `@description`：\(code(description))") }
        let runAt = info.runAt ?? "document-idle"
        md.append("- 執行：`@run-at` \(code(runAt))（轉成 `\(rule?.runAt ?? "end")`）；"
                  + (rule?.frames == "main" ? "只跑主框架（`@noframes`）" : "iframe 裡也跑"))
        md.append("- world：" + (pageWorld ? "網頁的 world（`unsafeWindow` 就是網頁的 `window`）" : "腳本自己的 world（看不到網頁的變數）")
                  + (info.sandbox.map { "；`@sandbox` \(code($0))" } ?? ""))
        if info.unwrap == true { md.append("- `@unwrap`：原樣放進網頁，沒有 `GM_*`，最上層的變數會變成網頁的全域變數。") }
        if let tags = info.tags { md.append("- `@tag`：" + tags.map(code).joined(separator: "、")) }
        if let support = info.supportURL { md.append("- `@supportURL`：\(code(support))") }
        if let copyright = info.copyright { md.append("- `@copyright`：\(code(copyright))") }
        md.append("- 經過 app 的功能：" + (bridged.isEmpty ? "沒有" : "有（`GM_*` 走 app 的通道）"))
        md.append("")
        if warnings.isEmpty {
            md.append("**需要注意**：沒有。")
        } else {
            md.append("**需要注意（\(warnings.count)）**")
            md.append("")
            for (index, warning) in warnings.enumerated() { md.append("\(index + 1). \(warning)") }
        }
        md.append("")
        md.append("**套用的網址**")
        md.append("")
        md.append(contentsOf: (rules.isEmpty ? ["（沒有）"] : rules).map { "- " + $0 })
        md.append("")
        md.append("**`@grant`**")
        md.append("")
        let groups: [(String, Set<String>)] = [
            ("不經過 app", UserscriptConversion.builtinGrants.union(["unsafeWindow"])),
            ("值（存在 app 裡，每個腳本一份）", UserscriptConversion.storageGrants),
            ("連線（只能連下面「轉換後能連」的網站和目前的網頁，帶宿主的 cookie）", UserscriptConversion.requestGrants),
            ("下載（建立 Indium 的下載任務）", UserscriptConversion.downloadGrants),
            ("分頁", UserscriptConversion.tabGrants),
            ("「腳本」選單", UserscriptConversion.menuGrants),
            ("通知", UserscriptConversion.notificationGrants),
            ("剪貼簿（只能寫）", UserscriptConversion.clipboardGrants),
            ("分頁資料（分頁關掉就清掉）", UserscriptConversion.tabDataGrants),
            ("網站的 cookie（腳本執行的網站；託管的登入看不到）", UserscriptConversion.cookieGrants),
            ("分頁的聲音（靜音、是否在播放）", UserscriptConversion.audioGrants),
            ("腳本所在的分頁（關掉、切過去、網址變了）", UserscriptConversion.windowGrants),
        ]
        var listed = false
        for (title, set) in groups {
            let used = grants.filter(set.contains)
            guard !used.isEmpty else { continue }
            md.append("- \(title)：\(used.map(code).joined(separator: "、"))")
            listed = true
        }
        let other = grants.filter { grant in !groups.contains { $0.1.contains(grant) } }
        if !other.isEmpty { md.append("- 不支援：\(other.map(code).joined(separator: "、"))"); listed = true }
        if !listed { md.append("- （沒有）") }
        if !meta.has("grant") { md.append("- 腳本沒寫 `@grant`，上面是從程式碼裡找到的 `GM_*`（Tampermonkey 也這樣做）。") }
        md.append("")
        md.append("**連線**")
        md.append("")
        md.append("- 腳本的 `@connect`：" + (connects.isEmpty ? "沒寫" : connects.map(code).joined(separator: "、")))
        md.append("- 登錄檔的 `permissions.network`：" + (entryNetwork.map { $0.isEmpty ? "（空的）" : $0.map(code).joined(separator: "、") } ?? "沒寫"))
        md.append("- 轉換後能連：" + ((network.map { code($0.raw) }) + ["目前網頁的網站"]).joined(separator: "、"))
        md.append("")
        if !files.isEmpty {
            md.append("**`@require`／`@resource`／`@icon`**（上架時抓下來放進 bundle，App 不會再去抓）")
            md.append("")
            for file in files {
                let pin: String
                switch file.pin {
                case .integrity: pin = "網址裡的雜湊"
                case .registry: pin = "登錄檔的 `pins`"
                case .none: pin = file.kind == "@icon" ? "不用（只拿來顯示）" : "**沒有固定**"
                }
                md.append("- `\(file.kind.split(separator: " ").first ?? "")`" + (file.kind.contains(" ") ? " \(code(String(file.kind.split(separator: " ", maxSplits: 1)[1])))" : "") + " \(code(file.url))")
                md.append("  - `\(file.path)`，\(file.size) bytes，sha256 `\(file.sha256)`；固定：\(pin)")
                if !file.hints.isEmpty { md.append("  - 程式碼：\(file.hints.joined(separator: "；"))") }
            }
            md.append("")
        }
        if !unpinned.isEmpty {
            md.append("審查過這些檔案後，把下面這段加進登錄檔。之後發佈時檔案內容變了，建置會失敗：")
            md.append("")
            md.append("```json")
            md.append("\"pins\": {")
            md.append(unpinned.keys.sorted().map { "  \(jsonString($0)): \"\(unpinned[$0]!)\"" }.joined(separator: ",\n"))
            md.append("}")
            md.append("```")
            md.append("")
        }
        md.append("**程式碼（\(code(script))）**：" + (scriptHints.isEmpty ? "沒看到壓縮或混淆的跡象。" : scriptHints.joined(separator: "；")))
        md.append("")
        md.append("<details><summary>metadata 區塊</summary>")
        md.append("")
        md.append("```")
        md.append(String(info.metaBlock.prefix(4000)).replacingOccurrences(of: "```", with: "ˋˋˋ"))
        md.append("```")
        md.append("</details>")
        return (warnings, md.joined(separator: "\n") + "\n")
    }

    /// `permissions.network` as the registry entry wrote it (nil when missing).
    var entryNetwork: [String]? {
        guard case .object(let object)? = entry.port?.permissions, let value = object["network"] else { return nil }
        guard case .array(let items) = value else { return [] }
        return items.compactMap { if case .string(let text) = $0 { return text } else { return nil } }
    }

    /// Untrusted text as one inline code span: no backticks, no line breaks, at most 200 characters.
    func code(_ text: String) -> String {
        var clean = text.replacingOccurrences(of: "`", with: "'")
            .components(separatedBy: .newlines).joined(separator: " ")
        if clean.count > 200 { clean = String(clean.prefix(200)) + "…" }
        return "`" + clean + "`"
    }

    func jsonString(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = (try? encoder.encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
