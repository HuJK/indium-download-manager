import SwiftUI
import DMCore
import DMRuntime

/// The new-task window (plan section 1.2): one download per line, the engine (「自動」 or one that
/// takes every line), the chosen plugin's `newTask` fields, and an optional preview to pick files.
struct NewTaskView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var text: String
    /// What a browser saw for some of the lines (keyed by the line's text), and where they came from.
    let prepared: [String: NewTaskLine]
    let source: TaskSource?
    @State private var engine: NewTaskEngine = .auto
    @State private var fieldValues: [String: JSONValue] = [:]
    /// The HTTP engine's own fields (Cookie, headers): they change the request, not the options.
    @State private var requestValues: [String: JSONValue] = [:]
    /// The two fixed fields (plan section 7): blank keeps the default (the file's name).
    @State private var taskTitle = ""
    @State private var fileName = ""
    /// A folder under Documents; nil: Documents itself.
    @State private var directory: String?
    /// The user picked the folder here: the engine's last one no longer replaces it.
    @State private var pickedDirectory = false
    @State private var folderError: String?
    @State private var previews: [String: LinePreview] = [:]
    /// Picked file indices per previewed line (resolved files) or torrent task (libtorrent indices).
    @State private var picks: [String: Set<Int>] = [:]
    @State private var errors: [String: String] = [:]
    @State private var working = false
    /// Torrents added for a preview that 「下載」 kept; the others are removed when the window closes.
    @State private var keptTorrents: Set<UUID> = []
    /// Lines a plugin could not resolve until the user signs in or fills in its settings.
    @State private var needs: [String: PluginNeedsUser] = [:]
    @State private var login: LoginRequest?
    @State private var settingsFor: InstalledPlugin?
    /// What to run again once the user signed in (or closed the settings): the preview or the download.
    @State private var retryDownload = false
    @FocusState private var editing: Bool

    let onClose: (@MainActor () -> Void)?
    /// A page's download the local proxy holds (plan section 10): 「下載」 under 「自動」 takes that very
    /// response over, another engine requests it again, 「取消」 gives it back to the page.
    let held: HeldResponse?
    /// A plugin's files with their engines chosen (`tasks.create`): the user picks which and where.
    let proposal: PluginResolution?
    /// A daemon's `tasks.create`: the proposal is one folder task on one engine.
    let single: SingleTaskProposal?
    private static let proposalLine = "proposal"

    init(text: String = "", prepared: [String: NewTaskLine] = [:], source: TaskSource? = nil,
         held: HeldResponse? = nil, proposal: PluginResolution? = nil, title: String? = nil,
         single: SingleTaskProposal? = nil, onClose: (@MainActor () -> Void)? = nil) {
        self.single = single
        _text = State(initialValue: text)
        _taskTitle = State(initialValue: title ?? "")
        self.proposal = proposal
        if let proposal { _previews = State(initialValue: [Self.proposalLine: .plan(.resolved(proposal))]) }
        // A page's file comes with its name: it starts filled in, ready to change.
        let known = held.flatMap { $0.knowsName ? $0.name : nil } ?? (prepared.count == 1 ? prepared.values.first?.name : nil)
        _fileName = State(initialValue: known ?? "")
        self.prepared = prepared
        self.source = source
        self.held = held
        self.onClose = onClose
    }

    /// The held response is taken over as it is (no engine of its own to pick).
    private func takesHeld(_ line: String) -> Bool { held?.line == line && engine == .auto }

    /// A line a plugin handed over (its browser, `tasks.create`) goes to the built-in engines under
    /// 「自動」, never to another plugin (plan section 8); a typed line goes through the plugins.
    private func plan(_ text: String, _ url: URL) async throws -> LinePlan {
        if engine == .auto, source?.pluginID != nil, prepared[text] != nil { return try model.planBuiltin(line(text, url)) }
        return try await model.plan(self.line(text, url), engine: engine, options: options)
    }

    private func line(_ text: String, _ url: URL) -> NewTaskLine {
        AppModel.applying(requestValues, to: prepared[text] ?? NewTaskLine(TaskRequest(url: url)))
    }

    /// What the two fixed fields add up to: the name and title only when the window adds one thing.
    private var placement: TaskPlacement {
        let one = lines.count == 1
        return TaskPlacement(title: one ? taskTitle : nil, name: one ? fileName : nil, directory: directory)
    }

    /// The engine whose last folder the window starts with (plan section 0): the one chosen, or the
    /// one 「自動」 is about to pick for the first line.
    private var folderKey: String {
        if let proposal {
            let builtin = proposal.resource.files.first.flatMap { model.engineChoices(for: [$0.request.url]).builtins.first?.id }
            return single?.engine ?? proposal.engine(for: 0) ?? builtin ?? EngineRef.http.id
        }
        if openedFile != nil { return EngineRef.libtorrent.id }
        switch engine {
        case .plugin(let id), .builtin(let id): return id
        case .auto:
            if let held { return held.recording ? EngineRef.recorder.id : held.replayable ? EngineRef.http.id : EngineRef.webKit.id }
            let choices = model.engineChoices(for: lines.prefix(1).compactMap(\.url))
            let plugin = source?.pluginID == nil ? choices.plugins.first?.id : nil
            return plugin ?? choices.builtins.first?.id ?? EngineRef.http.id
        }
    }

    /// The name a line gets when the field is left blank.
    private func defaultName(_ text: String, _ url: URL?) -> String {
        if let held, held.line == text { return held.name }
        if case .plan(.resolved(let resolution))? = previews[text] {
            if let name = resolution.resource.name, !name.isEmpty { return name }
            if resolution.resource.files.count == 1 { return resolution.resource.files[0].name }
        }
        if case .torrent(let id)? = previews[text], let task = model.store.task(id),
           task.entries.contains(where: { model.torrentFileIndex($0) != nil }) {
            return (task.kind == .folder ? task.folderName : task.entries.first?.name) ?? task.title
        }
        if let name = prepared[text]?.name { return name }
        guard let url else { return "download" }
        if url.scheme?.lowercased() == "magnet" {
            let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "dn" }?.value
            return name.flatMap { $0.isEmpty ? nil : FileNames.sanitize($0) } ?? "BitTorrent"
        }
        let name = FileNames.name(from: url) ?? url.host ?? "download"
        // A torrent's own name is known once it is read; the file's is the closest until then.
        return url.pathExtension.lowercased() == "torrent" ? (name as NSString).deletingPathExtension : name
    }

    /// A line that becomes a folder (a torrent, several resolved files) is named by its folder.
    private func namesFolder(_ text: String) -> Bool {
        if single != nil { return true }
        switch previews[text] {
        case .plan(.resolved(let resolution))?:
            return resolution.resource.files.count > 1 || !(resolution.resource.name ?? "").isEmpty
        case .torrent(let id)?: return model.store.task(id)?.kind != .file
        case .plan(.torrent)?: return true
        default: return false
        }
    }

    private func taskSource(_ url: URL) -> TaskSource {
        var s = source ?? TaskSource()
        if s.originURL == nil, !url.isFileURL { s.originURL = url }
        return s
    }

    enum LinePreview {
        case loading
        case plan(LinePlan)
        /// A torrent added for the preview, waiting for its files to be picked.
        case torrent(UUID)
        case failed(String)
    }

    private var lines: [(line: String, url: URL?)] {
        if let proposal { return [(Self.proposalLine, proposal.resource.files.first?.request.url)] }
        // A held download is the one line, whatever its scheme (a page's `blob:` file, a script's bytes).
        if let held { return [(held.line, URL(string: held.line) ?? URL(string: "about:blank"))] }
        return AppModel.parseLines(text, schemes: model.pluginSchemes).map { line, url in
            // What the app filled in itself (a .torrent file it was opened with) is not a link to check.
            (line, url ?? prepared[line]?.request.url)
        }
    }

    /// The name of the .torrent file the app was opened with, when that is what the window is about.
    private var openedFile: String? {
        guard lines.count == 1, let url = lines[0].url, model.openedTorrents[url] != nil else { return nil }
        return url.lastPathComponent
    }

    /// The field values the plugin gets: what the user set, else each field's default.
    private var options: [String: JSONValue] {
        var all: [String: JSONValue] = [:]
        for field in model.newTaskFields(engine) { all[field.name] = fieldValues[field.name] ?? field.value }
        return all
    }

    var body: some View {
        let lines = self.lines
        let choices = model.engineChoices(for: lines.compactMap(\.url))
        NavigationStack {
            Form {
                if let held {
                    HeldResponseSection(held: held)
                } else if let proposal {
                    Section {
                        LabeledContent("提議的插件", value: proposal.plugin.manifest.name)
                        if single?.managedBy != nil { LabeledContent("之後", value: "由這個插件管理") }
                    } footer: {
                        if single?.managedBy != nil {
                            Text("這些檔案放進一個資料夾任務。同意後，「\(proposal.plugin.manifest.name)」可以往這個任務加新檔案、暫停和繼續，不用再問你；不能改名稱、搬位置或刪除。你可以在任務頁收回。")
                        } else {
                            Text("引擎由插件選好。按「下載」加入下載列表；不要的話按「取消」。")
                        }
                    }
                } else if let openedFile {
                    Section { LabeledContent("種子檔", value: openedFile) }
                } else {
                Section {
                    HStack(alignment: .top) {
                        TextField("https://", text: $text, axis: .vertical)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...8)
                            .focused($editing)
                        // PasteButton reads the clipboard without the system "Allow Paste" prompt.
                        PasteButton(payloadType: String.self) { strings in
                            let pasted = strings.joined(separator: "\n")
                            text = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? pasted : text + "\n" + pasted
                        }
                        .labelStyle(.iconOnly)
                    }
                } header: {
                    Text("連結（一行一個）")
                } footer: {
                    let bad = lines.filter { $0.url == nil }.map(\.line)
                    if !bad.isEmpty {
                        Text("不是可以下載的連結：\(bad.joined(separator: "、"))").foregroundStyle(.red)
                    } else if lines.count > 1 {
                        Text("\(lines.count) 個下載")
                    }
                }
                }
                taskSection(lines)
                if proposal == nil, openedFile == nil, held?.recording != true {
                Section {
                    Picker("引擎", selection: $engine) {
                        Text("自動").tag(NewTaskEngine.auto)
                        ForEach(choices.plugins) { Text($0.manifest.name).tag(NewTaskEngine.plugin($0.id)) }
                        ForEach(choices.builtins, id: \.id) { Text(Self.name(of: $0)).tag(NewTaskEngine.builtin($0.id)) }
                    }
                    .disabled(held?.replayable == false)
                } footer: {
                    if let held {
                        Text(!held.replayable ? "只能下載網頁給的這一份，不能換引擎重新請求。"
                             : engine == .auto ? "「自動」接手網頁已經收到的這個回應，不會再請求一次。"
                             : "改用這個引擎會重新請求一次，網頁收到的回應就不用了。")
                    } else {
                        Text(engine == .auto && source?.pluginID != nil
                             ? "「自動」用內建引擎下載，不會交給別的插件。"
                             : engine == .auto
                             ? "每一行各自選：先交給吃得下它的插件解析，沒有結果再選內建引擎。"
                             : "每一行都交給這個引擎；清單只列出吃得下每一行的。")
                    }
                }
                }
                PluginFieldsSection(fields: model.newTaskFields(engine), values: fieldValues) { field, value in
                    fieldValues[field.name] = value
                    dropPreviews()
                }
                .id(engine)
                PluginFieldsSection(fields: proposal == nil && held?.recording != true ? model.requestFields(engine, urls: lines.compactMap(\.url)) : [],
                                    values: requestValues) { field, value in
                    requestValues[field.name] = value
                    dropPreviews()
                }
                .id("request-\(engine)")
                if proposal == nil, openedFile == nil, held == nil || engine != .auto {
                Section {
                    Button {
                        editing = false
                        Task { await preview() }
                    } label: {
                        Label("預覽", systemImage: "list.bullet.rectangle")
                    }
                    .disabled(working || lines.compactMap(\.url).isEmpty)
                } footer: {
                    Text("先解析，列出檔案讓你勾選。也可以直接按「下載」。")
                }
                }
                ForEach(lines.filter { $0.url != nil }, id: \.line) { item in
                    if previews[item.line] != nil || errors[item.line] != nil {
                        Section {
                            previewRows(item.line)
                            if let error = errors[item.line] {
                                Text(error).font(.callout).foregroundStyle(.red)
                            }
                            if let need = needs[item.line] {
                                Button(need.kind == .settings ? "打開「\(need.pluginName)」的設定" : "登入「\(need.pluginName)」") {
                                    open(need)
                                }
                            }
                        } header: {
                            Text(proposal == nil && openedFile == nil ? item.line : "檔案").lineLimit(1).truncationMode(.middle).textCase(nil)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("新增下載")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { editing = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("下載") {
                            editing = false
                            Task { await download() }
                        }
                            .disabled(lines.isEmpty || lines.contains { $0.url == nil })
                    }
                }
            }
            // Its content is at hand: what is in it is shown right away.
            .task { if openedFile != nil, previews.isEmpty { await preview() } }
            .onChange(of: folderKey, initial: true) { _, key in
                if !pickedDirectory { directory = model.lastDirectory(for: key) }
            }
            .onChange(of: text) { dropPreviews(keeping: Set(self.lines.map(\.line))) }
            .onChange(of: engine) {
                fieldValues = [:]
                requestValues = [:]
                dropPreviews()
            }
            .onChange(of: choices.plugins.map(\.id) + choices.builtins.map(\.id)) {
                if !isOffered(engine, choices) { engine = .auto }
            }
            .sheet(item: $login) { LoginView(request: $0).environment(model) }
            .sheet(item: $settingsFor, onDismiss: retryAfterSettings) { PluginSettingsView(plugin: $0).environment(model) }
        }
        // On the window, not on the form in it: the form also disappears behind the folder picker.
        .onDisappear {
            removeUnkeptTorrents()
            // Closed without taking it (「取消」, a swipe): the page gets its response.
            held?.decide(.page)
            onClose?()
        }
        .presentationDetents([.large])
    }

    // MARK: The two fixed fields

    @ViewBuilder
    private func taskSection(_ lines: [(line: String, url: URL?)]) -> some View {
        let one = lines.count == 1 ? lines.first : nil
        let name = one.map { defaultName($0.line, $0.url) } ?? ""
        let folder = one.map { namesFolder($0.line) } ?? false
        Section {
            if one != nil {
                LabeledContent("任務名稱") {
                    TextField("任務名稱", text: $taskTitle, prompt: Text(fileName.isEmpty ? name : fileName))
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent(folder ? "資料夾名稱" : "檔名") {
                    TextField(folder ? "資料夾名稱" : "檔名", text: $fileName, prompt: Text(name))
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            NavigationLink {
                DocumentsFolderPicker(root: model.layout.downloadsRoot, owned: model.store.ownedFolders, selection: Binding(
                    get: { directory },
                    set: { directory = $0; pickedDirectory = true; folderError = nil }))
            } label: {
                LabeledContent("下載位置", value: directory.map { "Indium › " + $0.replacingOccurrences(of: "/", with: " › ") } ?? "Indium")
            }
        } header: {
            Text("任務")
        } footer: {
            if let folderError {
                Text(folderError).foregroundStyle(.red)
            } else if one != nil {
                let shown = TaskPlacement(name: fileName.isEmpty ? name : fileName).cleanName ?? name
                Text("下載路徑：檔案 App › 我的 iPhone › Indium › " + ((directory.map { $0.replacingOccurrences(of: "/", with: " › ") + " › " } ?? "") + shown)
                    + (held?.recording == true ? "\n錄到多支影片時，會放進同名的資料夾。" : ""))
            } else if lines.count > 1 {
                Text("每一行用自己的檔名，都存到這個資料夾。")
            }
        }
    }

    // MARK: The held response

    /// What the page received, before anyone decided: name, size, type, and whether it resumes.
    private struct HeldResponseSection: View {
        let held: HeldResponse

        var body: some View {
            if held.recording { recording } else { file }
        }

        private var recording: some View {
            Section {
                LabeledContent("影片", value: (held.name as NSString).deletingPathExtension)
                Text(held.line).font(.caption).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
            } header: {
                Text("MSE 錄製")
            } footer: {
                Text("網頁會移到任務裡，在那裡把影片抓下來。按「取消」照原本的方式播放。")
            }
        }

        private var file: some View {
            Section {
                LabeledContent("檔案", value: held.name)
                if let size = held.size { LabeledContent("大小", value: Bytes.string(size)) }
                if let type = held.type { LabeledContent("類型", value: type) }
                LabeledContent("中斷後", value: held.resumable ? "可以續傳" : "不能續傳")
                if held.replayable || held.line.hasPrefix("http") {
                    Text(held.line).font(.caption).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            } header: {
                Text("網頁要下載的檔案")
            } footer: {
                Text(held.note ?? "按「下載」加入下載列表。不是要下載的話按「取消」，交回網頁：網頁顯示得了的就直接顯示。")
            }
        }
    }

    // MARK: Preview rows

    @ViewBuilder
    private func previewRows(_ line: String) -> some View {
        switch previews[line] {
        case .loading?:
            HStack { ProgressView(); Text("解析中…").foregroundStyle(.secondary) }
        case .failed(let message)?:
            Text(message).font(.callout).foregroundStyle(.red)
        case .plan(.resolved(let resolution))?:
            LabeledContent("解析", value: resolution.plugin.manifest.name)
            if let name = resolution.resource.name { LabeledContent("名稱", value: name) }
            ForEach(Array(resolution.resource.files.enumerated()), id: \.offset) { index, file in
                Toggle(isOn: pickBinding(line, index)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.path.isEmpty ? file.name : file.path + "/" + file.name).lineLimit(2)
                        Text(fileDetail(size: file.size, engine: resolution.engine(for: index), request: file.request))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        case .plan(.direct(let line, let ref))?:
            LabeledContent("檔案", value: line.name ?? FileNames.name(from: line.request.url) ?? line.request.url.lastPathComponent)
            if let size = line.size { LabeledContent("大小", value: Bytes.string(size)) }
            LabeledContent("引擎", value: Self.name(of: ref))
        case .plan(.torrent)?:
            Text("BitTorrent 種子").foregroundStyle(.secondary)
        case .torrent(let id)?:
            torrentRows(line, id)
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private func torrentRows(_ line: String, _ id: UUID) -> some View {
        if let task = model.store.task(id) {
            if task.entries.contains(where: { model.torrentFileIndex($0) == nil }) {
                HStack { ProgressView(); Text("正在取得種子資訊…").foregroundStyle(.secondary) }
                Text("可以先按「下載」，之後在任務裡選檔案。").font(.caption).foregroundStyle(.secondary)
            } else {
                LabeledContent("種子", value: task.title)
                ForEach(task.entries) { entry in
                    if let index = model.torrentFileIndex(entry) {
                        Toggle(isOn: pickBinding(line, index, default: true)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.path.isEmpty ? entry.name : entry.path + "/" + entry.name).lineLimit(2)
                                if let size = entry.expectedBytes {
                                    Text(Bytes.string(size)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        } else {
            Text("種子已從下載列表移除").foregroundStyle(.secondary)
        }
    }

    private func fileDetail(size: Int64?, engine: String?, request: TaskRequest) -> String {
        var parts: [String] = []
        if let size { parts.append(Bytes.string(size)) }
        if let engine {
            parts.append(model.plugins.plugin(engine)?.manifest.name
                         ?? EngineDeclaration.builtins.first { $0.ref.id == engine }?.ref.displayName ?? engine)
        } else if AppModel.looksLikeTorrent(request) {
            parts.append("BitTorrent")
        }
        return parts.joined(separator: "・")
    }

    /// Unpicked indices are kept in `picks`; a line with no entry yet has everything picked.
    private func pickBinding(_ line: String, _ index: Int, default all: Bool = true) -> Binding<Bool> {
        Binding(
            get: { picks[line]?.contains(index) ?? all },
            set: { on in
                var set = picks[line] ?? allIndices(line)
                if on { set.insert(index) } else { set.remove(index) }
                picks[line] = set
            })
    }

    private func allIndices(_ line: String) -> Set<Int> {
        switch previews[line] {
        case .plan(.resolved(let resolution))?: return Set(resolution.resource.files.indices)
        case .torrent(let id)?:
            return Set(model.store.task(id)?.entries.compactMap { model.torrentFileIndex($0) } ?? [])
        default: return []
        }
    }

    // MARK: Actions

    private func preview() async {
        working = true
        defer { working = false }
        for (line, url) in lines {
            guard let url, previews[line] == nil else { continue }
            errors[line] = nil
            previews[line] = .loading
            needs[line] = nil
            do {
                let plan = try await plan(line, url)
                if case .torrent(let request) = plan {
                    if let id = try await model.previewTorrent(request, source: taskSource(url)) {
                        previews[line] = .torrent(id)
                    } else {
                        previews[line] = .failed("這個種子已經在下載列表")
                    }
                } else {
                    previews[line] = .plan(plan)
                }
            } catch let need as PluginNeedsUser {
                previews[line] = .failed(need.localizedDescription)
                needs[line] = need
            } catch {
                previews[line] = .failed(error.localizedDescription)
            }
        }
        askForNeeds(download: false)
    }

    /// Adds every line; the ones that fail stay in the window with their error.
    private func download() async {
        working = true
        defer { working = false }
        do {
            try model.coordinator.checkFolder(directory)
        } catch {
            folderError = error.localizedDescription
            return
        }
        model.rememberDirectory(directory, for: folderKey)
        var left: [String] = []
        for (line, url) in lines {
            guard let url else { left.append(line); continue }
            errors[line] = nil
            needs[line] = nil
            if takesHeld(line) {
                held?.decide(.take(placement))
                continue
            }
            do {
                switch previews[line] {
                case .plan(.resolved(let resolution))? where single != nil:
                    try model.addFolderTask(resolution, keep: picks[line] ?? allIndices(line), single: single!,
                                            source: taskSource(url), placement: placement)
                case .plan(let plan)?:
                    try await model.add(plan, keep: picks[line] ?? allIndices(line), options: options, source: taskSource(url),
                                        placement: placement)
                case .torrent(let id)?:
                    keptTorrents.insert(id)
                    model.placeTorrent(id, placement)
                    let picked = picks[line] ?? allIndices(line)
                    // Without the file list yet, the torrent waits and the files are picked in its task.
                    if !picked.isEmpty, !model.selectTorrentFiles(id, indices: picked), model.store.task(id) == nil {
                        throw UserFacingError("種子已從下載列表移除")
                    }
                case .failed?, .loading?, nil:
                    let plan = try await plan(line, url)
                    try await model.add(plan, options: options, source: taskSource(url), placement: placement)
                }
                // Another engine requested it again: the page's response is not needed.
                if held?.line == line { held?.decide(.elsewhere) }
            } catch let need as PluginNeedsUser {
                errors[line] = need.localizedDescription
                needs[line] = need
                left.append(line)
            } catch {
                errors[line] = error.localizedDescription
                left.append(line)
            }
        }
        if left.isEmpty {
            dismiss()
        } else {
            text = left.joined(separator: "\n")
            askForNeeds(download: true)
        }
    }

    // MARK: Sign-in and settings (plan sections 1.7 and 7)

    /// The first line that needs the user opens the login window (or the settings page) right away;
    /// when it is done the preview or the download runs again.
    private func askForNeeds(download: Bool) {
        guard login == nil, settingsFor == nil, let need = needs.values.first else { return }
        retryDownload = download
        open(need)
    }

    private func open(_ need: PluginNeedsUser) {
        guard let plugin = model.plugins.plugin(need.pluginID) else { return }
        switch need.kind {
        case .settings:
            settingsFor = plugin
        case .login(let account):
            guard let request = model.loginRequest(plugin, account: account, onSignedIn: { retry(plugin: need.pluginID) })
            else {
                // The plugin asked for a login but declared no site: its own screen has to do it.
                for (line, n) in needs where n.pluginID == need.pluginID {
                    errors[line] = "「\(need.pluginName)」需要登入，但沒有宣告登入的網站；請到插件的畫面登入。"
                }
                return
            }
            login = request
        }
    }

    private func retry(plugin id: String) {
        let lines = needs.filter { $0.value.pluginID == id }.map(\.key)
        for line in lines {
            needs[line] = nil
            if case .failed? = previews[line] { previews[line] = nil }
        }
        Task {
            // Let the login window go before the next one could open.
            try? await Task.sleep(nanoseconds: 400_000_000)
            if retryDownload { await download() } else { await preview() }
        }
    }

    private func retryAfterSettings() {
        guard let need = needs.values.first(where: { $0.kind == .settings }),
              model.plugins.missingSettings(for: need.pluginID).isEmpty else { return }
        retry(plugin: need.pluginID)
    }

    /// Forgets previews of lines that are gone (all of them when the engine or fields changed);
    /// a torrent added only for a preview is removed again.
    private func dropPreviews(keeping lines: Set<String> = []) {
        for (line, preview) in previews where !lines.contains(line) {
            if case .torrent(let id) = preview, !keptTorrents.contains(id) { model.delete(id, deleteFiles: true) }
            previews[line] = nil
            picks[line] = nil
            errors[line] = nil
        }
    }

    private func removeUnkeptTorrents() {
        for preview in previews.values {
            if case .torrent(let id) = preview, !keptTorrents.contains(id) { model.delete(id, deleteFiles: true) }
        }
    }

    private func isOffered(_ engine: NewTaskEngine, _ choices: (plugins: [InstalledPlugin], builtins: [EngineRef])) -> Bool {
        switch engine {
        case .auto: return true
        case .plugin(let id): return choices.plugins.contains { $0.id == id }
        case .builtin(let id): return choices.builtins.contains { $0.id == id }
        }
    }

    static func name(of ref: EngineRef) -> String {
        switch ref.id {
        case EngineRef.http.id: return "HTTP（背景下載）"
        case EngineRef.libtorrent.id: return "BitTorrent"
        default: return ref.displayName
        }
    }
}

/// Picks a folder under Documents (the app's own space in the Files app): one level at a time,
/// with a new folder made where the user is. The choice is relative to Documents. One screen for every
/// level, so choosing goes straight back to where it was opened.
/// A task's own folder is shown but cannot be entered: it goes when that task is deleted with its files.
struct DocumentsFolderPicker: View {
    let root: URL
    let owned: OwnedFolders
    @Binding var selection: String?
    /// Where this level is, relative to `root` ("" for Documents itself).
    @State private var path = ""
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [String] = []
    @State private var naming = false
    @State private var newName = ""
    @State private var failure: String?

    private var here: URL { path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true) }

    var body: some View {
        List {
            Section {
                Button {
                    selection = path.isEmpty ? nil : path
                    dismiss()
                } label: {
                    Label(path.isEmpty ? "存在 Indium 最上層" : "存在這裡", systemImage: "checkmark.circle")
                }
            }
            Section {
                if !path.isEmpty {
                    Button { path = (path as NSString).deletingLastPathComponent } label: {
                        Label("上一層", systemImage: "arrow.up")
                    }
                }
                ForEach(folders, id: \.self) { name in
                    let inside = path.isEmpty ? name : path + "/" + name
                    if let task = owned.owner(of: inside) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).foregroundStyle(.secondary)
                                Text("任務「\(task)」的資料夾，不能放別的下載").font(.caption).foregroundStyle(.tertiary)
                            }
                        } icon: {
                            Image(systemName: "folder.badge.gearshape").foregroundStyle(.secondary)
                        }
                    } else {
                        Button { path = inside } label: {
                            HStack {
                                Label(name, systemImage: "folder")
                                Spacer()
                                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .tint(.primary)
                    }
                }
                Button {
                    newName = ""
                    naming = true
                } label: {
                    Label("新增資料夾", systemImage: "folder.badge.plus")
                }
            } footer: {
                if let failure { Text(failure).foregroundStyle(.red) }
            }
        }
        .navigationTitle(path.isEmpty ? "Indium" : (path as NSString).lastPathComponent)
        .onAppear {
            // Where it was put last, if that is still there.
            if let selection, owned.owner(of: selection) == nil,
               FileManager.default.fileExists(atPath: root.appendingPathComponent(selection).path) { path = selection }
            load()
        }
        .onChange(of: path) {
            failure = nil
            load()
        }
        .alert("新增資料夾", isPresented: $naming) {
            TextField("名稱", text: $newName)
            Button("取消", role: .cancel) {}
            Button("新增") { make() }
        }
    }

    private func load() {
        let items = (try? FileManager.default.contentsOfDirectory(at: here, includingPropertiesForKeys: [.isDirectoryKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        folders = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .filter { !(path.isEmpty && $0 == "Inbox") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func make() {
        guard let name = TaskPlacement(name: newName).cleanName else { return }
        do {
            try FileManager.default.createDirectory(at: here.appendingPathComponent(name, isDirectory: true),
                                                    withIntermediateDirectories: true)
            failure = nil
            // Made to be used: go in, one tap from 「存在這裡」.
            path = path.isEmpty ? name : path + "/" + name
        } catch {
            failure = error.localizedDescription
        }
    }
}
