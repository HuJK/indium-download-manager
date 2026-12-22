import SwiftUI
import DMCore
import DMMarket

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
                Section("插件目錄") {
                    NavigationLink("插件目錄管理") { MarketListView() }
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
        }
    }
}

/// Store build: the official market only, read-only. Full build: add and remove markets.
struct MarketListView: View {
    @Environment(AppModel.self) private var model
    @State private var adding = false

    var body: some View {
        List {
            Section {
                ForEach(model.markets.sources) { source in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(source.name).font(.body.weight(.medium))
                            if source.builtin { Chip(text: "內建", color: .gray) }
                        }
                        Text(source.indexURL.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text("公鑰指紋：\(source.keyFingerprint ?? "無效")").font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    #if !STORE_BUILD
                    .swipeActions {
                        if !source.builtin {
                            Button(role: .destructive) { model.markets.removeSource(source.id) } label: {
                                Label("刪除", systemImage: "trash")
                            }
                        }
                    }
                    #endif
                }
            } footer: {
                if BuildFlavor.current.canManageMarkets {
                    Text("刪除插件目錄後，從它安裝的插件會保留，但不會再收到更新。第三方目錄的審核標準由該目錄自己決定。")
                } else {
                    Text("App Store 版只使用官方插件目錄。需要其他目錄請使用完整版。")
                }
            }
        }
        .navigationTitle("插件目錄管理")
        #if !STORE_BUILD
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { adding = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("新增插件目錄")
            }
        }
        .sheet(isPresented: $adding) { AddMarketView() }
        #endif
    }
}

#if !STORE_BUILD
/// A market is an index URL plus the Ed25519 key that signs it. The user confirms the key fingerprint.
private struct AddMarketView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var id = ""
    @State private var name = ""
    @State private var url = ""
    @State private var key = ""
    @State private var error: String?
    @State private var checking = false

    var body: some View {
        NavigationStack {
            Form {
                Section("插件目錄") {
                    TextField("ID（英數字，例如 my-plugins）", text: $id)
                    TextField("名稱", text: $name)
                    TextField("索引網址（…/index.json）", text: $url).keyboardType(.URL)
                }
                Section {
                    TextField("Ed25519 公鑰（base64）", text: $key, axis: .vertical)
                        .font(.callout.monospaced())
                } header: {
                    Text("簽章公鑰")
                } footer: {
                    if let source = candidate {
                        Text("指紋：\(source.keyFingerprint ?? "無效")\n請向目錄的經營者確認這組指紋。之後索引若改用別的金鑰簽章，App 會拒絕載入。")
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("新增插件目錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if checking {
                        ProgressView()
                    } else {
                        Button("新增") { add() }.disabled(candidate == nil)
                    }
                }
            }
        }
    }

    private var candidate: MarketSource? {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !name.isEmpty, let indexURL = URL(string: url.trimmingCharacters(in: .whitespaces)),
              indexURL.scheme?.hasPrefix("http") == true,
              let raw = Data(base64Encoded: trimmedKey), raw.count == 32 else { return nil }
        return MarketSource(id: id, name: name, indexURL: indexURL, publicKey: trimmedKey, builtin: false)
    }

    /// Only adds the market after its index downloads and verifies with the entered key.
    private func add() {
        guard let source = candidate else { return }
        checking = true
        error = nil
        Task {
            do {
                _ = try await model.markets.preview(source)
                try model.markets.addSource(source)
                dismiss()
                await model.markets.refresh()
            } catch {
                self.error = error.marketText
            }
            checking = false
        }
    }
}
#endif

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
