import SwiftUI
import DMCore
import DMRuntime

/// The new-task window (plan section 1.2). Every task goes through it: it says that one is about to be made and shows all
/// that its engine is given (user decision 2026-12-23).
struct NewTaskView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var form: NewTaskForm
    /// The user picked the folder here: the engine's last one no longer replaces it.
    @State private var pickedDirectory = false
    @State private var login: LoginRequest?
    @State private var settingsFor: InstalledPlugin?
    /// Parameters with something unreadable in them (`RequestParameters`).
    @State private var unreadable: Set<String> = []
    @FocusState private var editing: Bool
    #if STORE_BUILD
    @State private var buying: PurchaseNeed?
    #endif

    init(_ request: NewTaskRequest, model: AppModel) { _form = State(initialValue: NewTaskForm(request, model: model)) }

    var body: some View {
        NavigationStack {
            Form {
                aboutSection
                openLines
                mergeSections
                taskSection
                fileSections
                engineSection
                parameterSections
            }
            .scrollDismissesKeyboard(.interactively)
            .windowTitle("New Download||window")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    // Whichever field has it.
                    Button("Done") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if form.isWorking { ProgressView() } else { confirmButton }
                }
            }
            .onChange(of: form.lead?.id ?? EngineRef.http.id, initial: true) { _, engine in
                if !pickedDirectory { form.spot = model.lastSpot(for: engine) }
            }
            .onChange(of: form.text) { form.changed() }
            .onChange(of: form.draft?.request) { form.changed() }
            .onChange(of: form.written) { form.changed() }
            .sheet(item: $login) { LoginView(request: $0).environment(model) }
            .sheet(item: $settingsFor, onDismiss: settingsClosed) { PluginSettingsView(plugin: $0).environment(model) }
            #if STORE_BUILD
            .sheet(item: $buying) { PurchaseView(need: $0).environment(model) }
            #endif
        }
        .onChange(of: form.givenPlan?.handle?.names) { _, names in if let names { form.rename(names) } }
        .onAppear { form.begin() }
        // On the window, not on the form in it: the form also disappears behind the folder picker.
        .onDisappear { form.close() }
        .presentationDetents([.large])
    }

    /// "Download", or "Buy" while the task limit is reached.
    @ViewBuilder
    private var confirmButton: some View {
        #if STORE_BUILD
        if let missing {
            Button("Buy") {
                editing = false
                buying = missing
            }
        } else {
            downloadButton
        }
        #else
        downloadButton
        #endif
    }

    private var downloadButton: some View {
        Button("Download") {
            editing = false
            Task {
                #if STORE_BUILD
                // Asking the engines took a while: a task may have been resumed or failed since.
                let isDone = await form.make { missing == nil }
                #else
                let isDone = await form.make()
                #endif
                if isDone { dismiss() }
            }
        }
        .disabled(!form.canMake || !unreadable.isEmpty)
    }

    #if STORE_BUILD
    /// What has to be unlocked before these can become tasks; nil: nothing. The only place the limit is asked: every new
    /// task comes through this window.
    private var missing: PurchaseNeed? {
        let need = PurchaseNeed.tasks(unfinished: model.store.unfinishedCount, more: max(1, form.units.count))
        return need.isMet(by: model.allowance) ? nil : need
    }
    #endif

    private func pluginName(_ id: String?) -> String? { id.flatMap { model.plugins.plugin($0)?.manifest.name } }

    // MARK: What it is about

    @ViewBuilder
    private var aboutSection: some View {
        if form.isLinks {
            Section {
                HStack(alignment: .top) {
                    TextField("https://", text: $form.text, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(2...8)
                        .focused($editing)
                    // PasteButton reads the clipboard without the system "Allow Paste" prompt.
                    PasteButton(payloadType: String.self) { strings in
                        let pasted = strings.joined(separator: "\n")
                        form.text = form.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? pasted : form.text + "\n" + pasted
                    }
                    .labelStyle(.iconOnly)
                }
            } header: {
                Text("Links (One per Line)")
            } footer: {
                if !form.badLines.isEmpty {
                    Text("Links that can't be downloaded: \(form.badLines.joinedAsList())").foregroundStyle(.red)
                } else if form.units.count > 1 {
                    Text("\(form.units.count) downloads")
                }
            }
        } else if let file = form.file {
            Section { LabeledContent("File", value: file.name) }
        } else {
            Section {
                if let from = pluginName(form.source?.pluginID) { LabeledContent("Suggested By", value: from) }
                if let page = form.source?.originURL?.host { LabeledContent("Page", value: page) }
                if form.request.managedBy != nil { LabeledContent("Afterwards", value: L("Managed by this plug-in")) }
            } footer: {
                if let manager = pluginName(form.request.managedBy) {
                    Text("\"\(manager)\" can add files to this task, pause it and resume it without asking you again. You can take this back on the task's page.")
                } else if let note = form.givenPlan?.handle?.note ?? form.held?.note ?? (form.held == nil ? nil : L("Tap \"Cancel\" to give it back to the page.")) {
                    Text(note)
                }
            }
        }
    }

    /// What is still being asked, or got no answer.
    @ViewBuilder
    private var openLines: some View {
        let slow = form.lines.filter(\.isSlow)
        let stuck = form.lines.filter { $0.isFailed || $0.problem != nil }
        if !slow.isEmpty || !stuck.isEmpty {
            Section {
                ForEach(stuck) { line in
                    VStack(alignment: .leading, spacing: 4) {
                        if form.lines.count > 1 { Text(line.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                        if case .failed(let message) = line.state { Text(message).foregroundStyle(.red) }
                        if let problem = line.problem { Text(problem).foregroundStyle(.red) }
                    }
                    if let need = line.needs {
                        Button(need.kind == .settings ? "Open \"\(need.pluginName)\" Settings" : "Sign In to \"\(need.pluginName)\"") { open(need) }
                    } else if line.isFailed {
                        Button("Try Again") { form.retry(line) }
                    }
                }
                if !slow.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Getting the list of files...").foregroundStyle(.secondary)
                    }
                    Toggle("Let Me Choose When Listed", isOn: $form.choose)
                }
            }
        }
    }

    // MARK: Several addresses, one task

    @ViewBuilder
    private var mergeSections: some View {
        let groups = form.groups, isOnly = form.units.count == 1
        ForEach(groups) { group in
            if let engine = group.engine {
                Section {
                    Toggle("Merge into One Task", isOn: Binding(get: { form.merges(engine) }, set: { form.merge(engine, $0) }))
                    // The only task's folder is named with the rest of it.
                    if form.merges(engine), !isOnly {
                        LabeledContent("Folder Name") {
                            TextField("Folder Name", text: Binding(get: { form.folders[engine.id] ?? "" }, set: { form.folders[engine.id] = $0 }), prompt: Text(form.defaultName(group)))
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                } header: {
                    if groups.count > 1 { Text("\(Self.name(of: engine)): \(group.lines.count)") }
                }
            }
        }
    }

    // MARK: The task

    private var taskSection: some View {
        let units = form.units, one = units.count == 1 ? units.first : nil
        let name = one.map(form.defaultName) ?? "", isFolder = one.map(form.isFolder) == true
        return Section {
            if one != nil {
                LabeledContent("Task Name") {
                    TextField("Task Name", text: $form.taskTitle, prompt: Text(form.fileName.isEmpty ? name : form.fileName))
                        .multilineTextAlignment(.trailing)
                }
                // A list still on its way: nobody knows yet whether it is a file or a folder.
                if !form.lines.contains(where: \.isSlow) {
                    LabeledContent(isFolder ? "Folder Name" : "File Name") {
                        TextField(isFolder ? "Folder Name" : "File Name", text: $form.fileName, prompt: Text(name))
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
            }
            NavigationLink {
                SaveFolderPicker(selection: Binding(
                    get: { form.spot },
                    set: { form.spot = $0; pickedDirectory = true; form.folderError = nil }))
            } label: {
                LabeledContent("Save In", value: form.spot.name(in: model.layout))
            }
            NavigationLink {
                FirewallView(owner: .task, rules: $form.firewall)
            } label: {
                LabeledContent("Firewall", value: form.firewall.summary)
            }
        } header: {
            Text("Task")
        } footer: {
            if let folderError = form.folderError {
                Text(folderError).foregroundStyle(.red)
            } else if one != nil {
                let shown = TaskPlacement(name: form.fileName.isEmpty ? name : form.fileName).cleanName ?? name
                if form.spot.outside != nil {
                    Text(L("Saved to: \(form.spot.name(in: model.layout) + " \u{203A} " + shown)"))
                } else {
                    let path = (form.spot.directory.map { $0.replacingOccurrences(of: "/", with: " \u{203A} ") + " \u{203A} " } ?? "") + shown
                    Text(L("Saved to: Files app > On My \(UIDevice.current.model) > \(BuildFlavor.appName) > \(path)"))
                }
            }
        }
    }

    // MARK: Its files

    private var fileSections: some View {
        ForEach(form.lines.filter { $0.files != nil }) { line in
            // One file with nothing to say of it (what a plug-in makes by itself) needs no heading either.
            if let plan = line.plan, let files = plan.answer.files, files.count != 1 || files[0].size != nil || hasOwnParameters(line, 0) {
                let title = form.lines.count > 1 ? line.id : files.count == 1 ? L("Parameters for the Engine") : L("Files")
                Section {
                    if files.count == 1 {
                        if let size = files[0].size { LabeledContent("Size", value: Bytes.string(size)) }
                        parameters(line, 0)
                    } else {
                        FileChoiceRows(files: files.map(OfferedFile.init), chosen: Binding(get: { line.keep ?? Set(files.indices) }, set: { line.keep = $0 })) { index in
                            if hasOwnParameters(line, index) { DisclosureGroup("Parameters") { parameters(line, index) }.font(.callout) }
                        }
                    }
                } header: {
                    Text(title).lineLimit(1).truncationMode(.middle).textCase(nil)
                }
            }
        }
    }

    /// A file inside of what the user wrote has nothing of its own to say.
    private func hasOwnParameters(_ line: NewTaskForm.Line, _ index: Int) -> Bool {
        guard let plan = line.plan, let files = plan.answer.files else { return false }
        return plan.answer.handles[index] != nil || form.givenPlan != nil || files[index].request.url != plan.offer.request.url
    }

    @ViewBuilder
    private func parameters(_ line: NewTaskForm.Line, _ index: Int) -> some View {
        if hasOwnParameters(line, index), let request = line.plan?.answer.files?[index].request {
            if let handle = line.plan?.answer.handles[index] {
                HandleParameter(title: handleTitle(handle), handle: handle)
            } else {
                RequestParameters(form: form.form(request), request: Binding(get: { line.plan?.answer.files?[index].request ?? request }, set: { line.plan?.answer.files?[index].request = $0 }),
                                  login: pluginName(form.source?.pluginID ?? line.engine?.id), unreadable: $unreadable, key: "\(line.id)/\(index)")
            }
        }
    }

    // MARK: The engine, and what it is given

    @ViewBuilder
    private var engineSection: some View {
        if let plan = form.givenPlan {
            Section { LabeledContent("Engine", value: Self.name(of: plan.engine)) }
        } else {
            Section {
                Picker("Engine", selection: Binding(get: { form.engine }, set: { form.pick($0); unreadable = [] })) {
                    Text(automaticTitle).tag(String?.none)
                    ForEach(form.choices, id: \.id) { Text(Self.name(of: $0)).tag(String?.some($0.id)) }
                }
                .disabled(form.held?.replayable == false)
            } footer: {
                if let held = form.held {
                    Text(!held.replayable ? "Only the copy the page gave can be downloaded."
                         : form.takesHeld ? "To change the address, headers or cookies, choose an engine to request it again."
                         : "It will be requested again, and the current download is dropped.")
                }
            }
        }
    }

    private var automaticTitle: String {
        if form.held != nil { return L("Take over the current download") }
        let engines = Set(form.lines.compactMap { $0.engine?.id })
        guard form.engine == nil, engines.count == 1, let lead = form.lead else { return L("Automatic") }
        return L("Automatic - \(Self.name(of: model.coordinator.engine(lead, outside: form.spot.outside)))")
    }

    @ViewBuilder
    private var parameterSections: some View {
        if let handle = form.givenPlan?.handle ?? (form.takesHeld ? form.held : nil) {
            Section("Parameters for the Engine") { HandleParameter(title: handleTitle(handle), handle: handle) }
        } else if let draft = form.draft {
            Section("Parameters for the Engine") {
                RequestParameters(form: form.form(draft.request), request: Binding(get: { form.draft?.request ?? draft.request }, set: { form.draft?.request = $0 }),
                                  login: pluginName(form.source?.pluginID), unreadable: $unreadable, key: "request")
            }
            .id("parameters-\(form.engine ?? "")")
        }
        if !form.fields.isEmpty {
            PluginFieldsSection(fields: form.fields, values: form.fieldValues) { form.set($0, $1) }
                .id("fields-\(form.lead?.id ?? "")")
        }
        if !form.otherOptions.isEmpty {
            Section { ReadOnlyParameter(title: L("Options"), text: form.otherOptions.sorted { $0.key < $1.key }.map { L("\($0.key): \($0.value.displayString)") }.joined(separator: "\n")) }
        }
        if let parameters = form.writtenForm {
            Section {
                RequestParameters(form: parameters, request: $form.written, login: nil, unreadable: $unreadable, key: "written")
            } header: {
                Text("Parameters for the Engine")
            } footer: {
                if form.lines.count > 1 { Text("Used for every line.") }
            }
            .id("written-\(form.engine ?? "")")
        }
    }

    /// What the engine calls its handle.
    private func handleTitle(_ handle: any TaskHandle) -> String {
        model.coordinator.selector.declaration(for: handle.engine.id)?.form(with: handle.kind)?.parameters.first?.title ?? L("What's there now")
    }

    static func name(of ref: EngineRef) -> String {
        switch ref.id {
        case EngineRef.http.id: L("HTTP (background download)")
        case EngineRef.libtorrent.id: "BitTorrent"
        default: ref.displayName
        }
    }

    // MARK: Sign-in and settings (plan sections 1.7 and 7)

    private func open(_ need: PluginNeedsUser) {
        guard let plugin = model.plugins.plugin(need.pluginID) else { return }
        switch need.kind {
        case .settings: settingsFor = plugin
        case .login(let account):
            if let request = model.loginRequest(plugin, account: account, onSignedIn: { form.retry(plugin: need.pluginID) }) {
                login = request
            } else {
                // It asked for a login but declared no site: its own screen has to do it.
                model.showBanner(L("\"\(need.pluginName)\" needs you to sign in but doesn't declare a sign-in site. Sign in from the plug-in's own screen."))
            }
        }
    }

    private func settingsClosed() {
        guard let need = form.lines.lazy.compactMap(\.needs).first(where: { $0.kind == .settings }), model.plugins.missingSettings(for: need.pluginID).isEmpty else { return }
        form.retry(plugin: need.pluginID)
    }
}

/// Files to tick: in the new-task window, or for a task whose list came later. `more` comes under each.
struct FileChoiceRows<More: View>: View {
    let files: [OfferedFile]
    @Binding var chosen: Set<Int>
    @ViewBuilder var more: (Int) -> More

    var body: some View {
        Toggle(isOn: Binding(get: { chosen.count == files.count }, set: { chosen = $0 ? Set(files.indices) : [] })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("All Files")
                // Files whose size nobody knows yet: nothing to add up.
                if chosen.allSatisfy({ files[$0].size != nil }) {
                    Text("\(Bytes.string(chosen.reduce(0) { $0 + (files[$1].size ?? 0) })) selected").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        ForEach(files.indices, id: \.self) { index in
            Toggle(isOn: Binding(get: { chosen.contains(index) }, set: { if $0 { chosen.insert(index) } else { chosen.remove(index) } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(files[index].innerPath).lineLimit(2)
                    if let size = files[index].size { Text(Bytes.string(size)).font(.caption).foregroundStyle(.secondary) }
                }
            }
            more(index)
        }
    }
}

extension FileChoiceRows where More == EmptyView {
    init(files: [OfferedFile], chosen: Binding<Set<Int>>) { self.init(files: files, chosen: chosen) { _ in EmptyView() } }
}
