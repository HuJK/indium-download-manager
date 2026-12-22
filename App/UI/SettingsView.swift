import SwiftUI
import DMCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("同時下載數", selection: Binding(get: { model.maxConcurrent }, set: { model.maxConcurrent = $0 })) {
                        ForEach([1, 2, 3, 5, 8, 10], id: \.self) { Text("\($0)").tag($0) }
                        Text("不限").tag(0)
                    }
                    Toggle("即時動態", isOn: Binding(get: { model.liveActivityEnabled }, set: { model.liveActivityEnabled = $0 }))
                } header: {
                    Text("下載")
                } footer: {
                    Text("超過同時下載數的任務會排隊，前面的任務完成、暫停或失敗後自動開始。做種中的任務不算在內。即時動態在鎖定畫面和動態島顯示下載進度。")
                }
                Section {
                    NavigationLink("網頁下載的判斷") { DownloadGuessView() }
                } footer: {
                    Text("網頁上的回應要當成檔案下載，還是照常顯示。")
                }
                Section {
                    #if !STORE_BUILD
                    NavigationLink("更新源") { SourcesView() }
                    #endif
                    Toggle("搜尋未安裝的插件", isOn: Binding(get: { model.searchesUninstalled }, set: { model.searchesUninstalled = $0 }))
                    Toggle("顯示未安裝的插件", isOn: Binding(get: { model.showsUninstalled }, set: { model.showsUninstalled = $0 }))
                } header: {
                    Text("插件")
                } footer: {
                    Text("「插件管理」平常只列出已安裝的插件。這兩個開關決定搜尋時要不要也找還沒安裝的，以及要不要直接把它們列出來。")
                }
                if BuildFlavor.current.canLiftMDNSRule {
                    Section {
                        Toggle("封鎖 mDNS（5353）", isOn: Binding(get: { model.linuxDropsMDNS }, set: { model.linuxDropsMDNS = $0 }))
                    } header: {
                        Text("Linux 環境的防火牆")
                    } footer: {
                        Text("Linux 插件送往通訊埠 5353 的封包全部丟掉，避免插件在區域網路上廣播或探測裝置。關掉以後，插件可以用 mDNS 找區域網路上的服務（插件自己的網路權限仍然有效）。App Store 版固定封鎖。")
                    }
                }
                #if STORE_BUILD
                TipJarSection()
                #endif
                Section("關於") {
                    LabeledContent("版本", value: BuildFlavor.appVersion)
                    LabeledContent("版本類型", value: BuildFlavor.current.displayName)
                    LabeledContent("支援的執行環境", value: BuildFlavor.current.supportedEnvs.sorted().joined(separator: ", "))
                    NavigationLink("開放原始碼授權") { LicensesView() }
                }
            }
            .navigationTitle("設定")
            #if !STORE_BUILD
            .sheet(item: Binding(get: { model.addingSource }, set: { model.addingSource = $0 })) { AddSourceView(request: $0) }
            #endif
        }
    }
}

/// The app's own licence and the notices of the third-party code shipped in this build (texts in App/Licenses).
struct LicensesView: View {
    private static var items: [(name: String, summary: String, file: String)] {
        var items: [(name: String, summary: String, file: String)] = [
            ("Indium Download Manager", "這個 app・GNU GPL 第 3 版", "indium"),
        ]
        if BuildFlavor.hasBitTorrent {
            items += [
                ("libtorrent", "BitTorrent 引擎・BSD 3-Clause", "libtorrent"),
                ("Boost", "libtorrent 使用的 C++ 程式庫・Boost Software License 1.0", "boost"),
                ("OpenSSL", "HTTPS tracker 和 web seed 的加密連線・Apache License 2.0", "openssl"),
                ("Mozilla CA 憑證", "驗證 HTTPS 憑證用的根憑證清單・MPL 2.0", "mozilla-ca"),
            ]
        }
        items.append(("QuickJS-ng", "JavaScript 執行環境・MIT", "quickjs-ng"))
        items.append(("WasmKit", "WASM 環境的直譯器・MIT", "wasmkit"))
        items.append(("Swift System", "WasmKit 使用的系統呼叫介面・Apache License 2.0", "swift-system"))
        items.append(("iSH（ish-arm64 分支）", "Linux 環境的模擬器與系統呼叫層・GNU GPL 第 3 版＋LICENSE.IOS", "ish"))
        return items
    }

    var body: some View {
        List(Self.items, id: \.file) { item in
            NavigationLink {
                ScrollView {
                    Text(Self.text(item.file))
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle(item.name)
            } label: {
                VStack(alignment: .leading) {
                    Text(item.name)
                    Text(item.summary).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("開放原始碼授權")
    }

    private static func text(_ file: String) -> String {
        guard let url = Bundle.main.url(forResource: file, withExtension: "txt", subdirectory: "Licenses"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "（找不到授權文字）" }
        return text
    }
}

/// 設定 → 網頁下載的判斷: the rules both of the proxy's routes, and WebKit's own answer, go by.
struct DownloadGuessView: View {
    @Environment(AppModel.self) private var model
    @State private var extensionsText = ""

    private static let sizes: [Int64] = [10, 50, 100, 500, 1000].map { $0 * 1_000_000 }

    var body: some View {
        List {
            Section {
                Toggle("標成附件的（Content-Disposition）", isOn: binding(\.attachment))
                Toggle("瀏覽器顯示不了的類型", isOn: binding(\.undisplayable))
            } footer: {
                Text("只看網頁的導覽（打開網頁、iframe）和你選了「下載連結」的請求；網頁自己用程式抓的不算，那常是網頁要自己顯示的內容。")
            }
            Section {
                Toggle("超過指定大小", isOn: Binding(
                    get: { model.downloadGuess.sizeOver != nil },
                    set: { model.downloadGuess.sizeOver = $0 ? 100_000_000 : nil }))
                if let size = model.downloadGuess.sizeOver {
                    Picker("大小", selection: Binding(get: { size }, set: { model.downloadGuess.sizeOver = $0 })) {
                        ForEach(Self.sizes, id: \.self) { Text(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)).tag($0) }
                    }
                }
            } footer: {
                Text("看回應標頭裡的大小。打開時，很大的影片、PDF 也會變成下載，不在網頁裡播放或顯示。")
            }
            Section {
                TextField("例如 zip, iso, pdf", text: $extensionsText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(saveExtensions)
            } header: {
                Text("一律下載的副檔名")
            } footer: {
                Text("看網址或標頭裡檔名的副檔名，用逗號或空白隔開。")
            }
        }
        .navigationTitle("網頁下載的判斷")
        .onAppear { extensionsText = model.downloadGuess.extensions.joined(separator: ", ") }
        .onDisappear(perform: saveExtensions)
    }

    private func binding(_ key: WritableKeyPath<DownloadGuess, Bool>) -> Binding<Bool> {
        Binding(get: { model.downloadGuess[keyPath: key] }, set: { model.downloadGuess[keyPath: key] = $0 })
    }

    private func saveExtensions() {
        let extensions = DownloadGuess.extensions(from: extensionsText)
        if extensions != model.downloadGuess.extensions { model.downloadGuess.extensions = extensions }
    }
}
