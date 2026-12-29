import DMCore
import Foundation

/// What the user does on the screens.
extension Bridge {
    func perform(_ name: String, _ values: [String: JSONValue]) {
        func text(_ key: String) -> String { values[key]?.stringValue ?? "" }
        func isOn(_ key: String) -> Bool { values[key]?.boolValue ?? false }
        func number(_ key: String) -> Int { values[key]?.numberValue.map { Int($0) } ?? 0 }
        func list(_ key: String) -> [String] { values[key]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        /// The tasks a command is about, in the order of the list.
        var tasks: [DownloadTask] {
            let ids = Set(list("tasks").compactMap(UUID.init(uuidString:)))
            return model.store.tasks.filter { ids.contains($0.id) }
        }
        let owner = values["task"]?.stringValue.flatMap(UUID.init(uuidString:))
        var item: TaskFiles.Item? {
            guard let owner, let files = model.files(of: owner) else { return nil }
            let folder = text("path").split(separator: "/").dropLast().joined(separator: "/")
            return files.items(in: folder).first { $0.id == text("item") }
        }

        if performInPlugin(name, values) { return }
        switch name {
        // MARK: The app
        case "open": list("what").forEach(open)
        case "quit": end(nil)
        case "pickFiles": Task { await platform.pick(model.fileEndings).forEach(model.openFile) }
        case "newTaskWith": shell.overlayInFront(for: nil).present(NewTaskRequest(subject: .links(text("links"))))
        case "tapBanner": shell.overlay.tapBanner()
        case "closeNotice":
            if isOn("act") { model.notice?.act(model) }
            model.notice = nil
        case "answer": if let id = UUID(uuidString: text("id")) { windows.answered(id, values["button"]?.numberValue.map { Int($0) }) }
        case "keep":
            var kept = UserDefaults.standard.dictionary(forKey: "desktopKept") ?? [:]
            kept[text("name")] = text("value")
            UserDefaults.standard.set(kept, forKey: "desktopKept")
        case "copy": platform.copy(text("text"), html: false)
        #if HAS_WEB
        case "closePlayer": platform.film?.player?.close()
        case "playerFull": platform.film?.full(isOn("on"))
        case "playerKey": platform.film?.key(text("key"))
        #endif

        // MARK: The main window
        case "page": shell.page = text("page") == "plugins" ? .plugins : .downloads(TaskFilter.allCases.first { "\($0)" == text("page") } ?? .all)
        case "pick": shell.picked = Set(list("tasks").compactMap(UUID.init(uuidString:)))
        case "showsDetails": shell.showsDetails = isOn("on")
        case "showTask": if let owner { shell.showTask(owner) }
        case "openFolder": if let owner { (details.task, details.folder) = (owner, text("folder")) }

        // MARK: Tasks
        case "openTasks": tasks.compactMap { $0.openURL(in: model.layout) }.forEach(platform.open)
        case "revealTasks": platform.reveal(tasks.compactMap { $0.openURL(in: model.layout) })
        case "pause": tasks.filter { $0.isActive && $0.state != .seeding }.forEach { model.pause($0.id) }
        case "resume": tasks.filter { [.paused, .failed, .needsForeground].contains($0.state) }.forEach { model.resume($0.id) }
        case "stopSeeding": tasks.filter { $0.state == .seeding }.forEach { model.coordinator.stopSeeding($0.id) }
        case "pauseAll": model.store.tasks.filter(\.isActive).forEach { model.pause($0.id) }
        case "resumeAll": model.store.tasks.filter { $0.state == .paused }.forEach { model.resume($0.id) }
        case "copyLinks": platform.copy(tasks.compactMap(\.source.originURL).map(LinkText.text(of:)).joined(separator: "\n"), html: false)
        case "remove":
            let picked = tasks, withFiles = isOn("files")
            guard !picked.isEmpty else { return }
            shell.deletion = Deletion(title: picked.count == 1 ? L("Remove \"\(picked[0].title)\"?") : L("Remove the selected tasks?"),
                                      button: withFiles ? L("Remove Task and Files") : L("Remove Task (Keep Files)")) { [model] in
                picked.forEach { model.delete($0.id, deleteFiles: withFiles) }
            }
        case "deletion":
            let deletion = shell.deletion
            shell.deletion = nil
            if isOn("go") { deletion?.action() }
        case "renameTask":
            if let owner, let task = model.store.task(owner) { try? model.coordinator.edit(owner, TaskPlacement(title: text("name"), directory: task.directory, outside: task.outside)) }
        case "saveTaskIn":
            guard let owner, let task = model.store.task(owner) else { return }
            Task {
                do {
                    guard let spot = try await spot(values, from: SaveSpot(outside: task.outside, directory: task.directory)) else { return }
                    try model.coordinator.edit(owner, TaskPlacement(directory: spot.directory, outside: spot.outside))
                } catch { model.showBanner(error.localizedDescription) }
            }
        case "release": if let owner { model.releaseHandle(of: owner) }

        // MARK: Files of a task
        case "openFile": if let owner, let item, let place = model.place(of: item, in: owner) { platform.open(place) }
        case "revealFile": if let owner, let item, let place = model.place(of: item, in: owner) { platform.reveal([place]) }
        case "play": if let owner, let item { model.player.play(item, of: owner) }
        case "renameFile": if let owner, let item { model.rename(item, to: text("name"), in: owner) }
        case "fileFirst": if let owner, let item { model.setFirst(item, isOn("on"), in: owner) }
        case "fetchAgain":
            guard let owner, let item else { return }
            shell.deletion = Deletion(title: L("Delete \"\(item.name)\" and download it again?"), button: L("Download Again")) { [model] in model.fetchAgain(item, in: owner) }
        case "deleteFile":
            guard let owner, let item else { return }
            shell.deletion = Deletion(title: L("Delete \"\(item.name)\"?"), button: model.isAll(item, of: owner) ? L("Remove Task and Files") : L("Delete")) { [model] in model.delete(item, in: owner) }

        case "newTask":
            let request = NewTaskRequest()
            askedFor = request.id
            shell.overlayInFront(for: nil).present(request)
        // The user thought better of it before it was there.
        case "noNewTask": if let askedFor { shell.overlayInFront(for: nil).withdraw(askedFor) }

        // MARK: Pages made of rows, and windows
        case "act": act(text("page"), text("act"), values["value"] ?? .null)
        case "closePage": close(text("page"))
        case "showSettings": windows.showSettings()
        case "closeSettings": windows.showsSettings = false
        case "settingsPage": shell.settingsPage = SettingsPage(id: text("page"))
        case "front": windows.came(Places.Window(id: text("window")), toFront: isOn("on"))
        default: Kotlin.log("unknown command: \(name)")
        }
    }

    /// The folder that was chosen: one of those known, or one picked in the system's window; nil: the user picked none.
    private func spot(_ values: [String: JSONValue], from old: SaveSpot) async throws -> SaveSpot? {
        var spot = SaveSpot(outside: values["place"]?.stringValue.flatMap(UUID.init(uuidString:)))
        if values["pick"]?.boolValue == true {
            guard let folder = await platform.pick(nil, from: model.layout.directory(old.directory, in: old.outside)).first else { return nil }
            spot = try SaveSpot(folder, in: model.layout)
        }
        // The folder of a task goes with it.
        if let task = model.store.ownedFolders.owner(of: spot.directory, in: spot.outside) {
            throw UserFacingError(L("This is the folder of the task \"\(task)\"; other downloads can't go in it"))
        }
        return spot
    }
}
