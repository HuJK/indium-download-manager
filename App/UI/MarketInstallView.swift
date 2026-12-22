import SwiftUI
import DMCore
import DMMarket

/// Before a market's plugin is installed: what it may do. The market's review is the limit
/// (`PluginManifest.limit`), so this is what the plugin really gets. An update asks only when it may do
/// more than the version installed.
struct MarketInstallView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let prepared: MarketService.Prepared
    @State private var done = false

    private var manifest: PluginManifest { prepared.manifest }
    private var isUpdate: Bool { prepared.additions != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("名稱", value: manifest.name)
                    LabeledContent("版本", value: manifest.version)
                    LabeledContent("作者", value: prepared.entry.author)
                    LabeledContent("插件目錄", value: prepared.source.name)
                }
                Section {
                    ReleaseRows(release: prepared.release)
                    if let url = URL(string: prepared.entry.source.repo) {
                        Link(prepared.release.closedSource ? "作者的說明" : "原始碼", destination: url)
                    }
                } header: {
                    Text("來源")
                } footer: {
                    if prepared.isWeaker {
                        Text("裝著的版本出自公開的原始碼，這一版沒有人核對過。不同意的話，現在的版本繼續用。").foregroundStyle(.orange)
                    } else {
                        Text(prepared.release.explanation)
                    }
                }
                if let additions = prepared.additions, !additions.isEmpty {
                    Section {
                        ForEach(additions, id: \.self) { Text(Self.readable($0)) }
                    } header: {
                        Text("這個版本多要的權限")
                    } footer: {
                        Text("不同意的話，現在的版本繼續用。")
                    }
                }
                Section {
                    Text(manifest.type == .script ? manifest.allPermissions.scriptSummary : manifest.allPermissions.summary)
                } header: {
                    Text(isUpdate ? "更新後的全部權限" : "它可以做的事")
                } footer: {
                    Text("插件只拿得到目錄審查過的這些權限。安裝後可以在插件的設定頁再看。")
                }
            }
            .navigationTitle(isUpdate ? "更新插件" : "安裝插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(isUpdate ? "更新" : "安裝") { install() } }
            }
        }
        // All of it at once: where it comes from and what it may do are what the user agrees to.
        .presentationDetents([.large])
        .onDisappear { if !done { model.markets.discard(prepared) } }
    }

    private func install() {
        done = true
        do {
            try model.markets.finish(prepared)
            model.showBanner("\(isUpdate ? "已更新" : "已安裝")：\(manifest.name)")
        } catch {
            model.showBanner("安裝失敗：\(error.marketText)")
        }
        dismiss()
    }

    /// `AreaPermissions.beyond` names permissions as the manifest writes them.
    private static func readable(_ line: String) -> String {
        let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let value = parts.count > 1 ? parts[1].replacingOccurrences(of: ", ", with: "、") : ""
        let hosts = value == "*" ? "任何網站" : value
        switch parts.first {
        case "network": return "連線：\(hosts)"
        case "cookies": return value == "read" ? "讀取登入資料" : "使用登入資料（由 app 附上）"
        case "cookiesAdjustable": return "登入資料的託管可以在設定裡關掉"
        case "web": return "瀏覽網頁"
        case "web.navigate": return "開啟網站：\(hosts)"
        case "web.script": return value == "page" ? "在網頁自己的環境裡執行程式" : "在網頁裡執行程式"
        case "web.sniff": return "偵測媒體"
        case "web.hiddenOnly": return "開看得到的頁面"
        case "transfers": return "在背景下載它指定的任何網址"
        case "sockets": return "通訊端：\(value)"
        case "tasks": return "加入下載任務"
        case "engines": return "交給其他引擎：\(value)"
        case "storage": return "儲存資料"
        default: return line
        }
    }
}

/// How the store came by a plugin and who signed it, before installing and on the plugin's page.
struct ReleaseRows: View {
    let release: InstalledRelease

    var body: some View {
        LabeledContent("插件包", value: release.label)
        if release.closedSource { LabeledContent("原始碼", value: "未公開") }
        LabeledContent("作者簽章") {
            Text(release.authorFingerprint).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
    }
}

extension InstalledRelease {
    var label: String {
        if origin == .build { return "從原始碼編譯" }
        if closedSource { return "作者提供" }
        return matchesSource ? "作者提供，已核對原始碼" : "作者提供，未核對原始碼"
    }

    var explanation: String {
        if origin == .build { return "插件目錄從公開的原始碼編譯這個插件包，和作者簽章的是同一個檔案。" }
        if closedSource { return "作者自己編譯的檔案，沒有公開原始碼，別人沒辦法核對它做了什麼。簽章證明是作者發的、沒有被改過。" }
        if let verifiedBy, matchesSource { return "作者自己編譯的檔案；\(verifiedBy) 從原始碼重新編譯，得到同一個檔案。" }
        return "作者自己編譯的檔案。簽章證明是作者發的、沒有被改過，但沒有人核對它和原始碼是不是一致。"
    }
}

extension MarketEntry {
    /// For the list: only what is less than "built from source" needs saying.
    var releaseChip: String? {
        guard release.origin == .prebuilt else { return nil }
        if release.closedSource { return "未公開原始碼" }
        return release.matchesSource ? "已核對原始碼" : "未核對原始碼"
    }
}
