import DMCore
import Foundation

/// What the user does on the screens.
extension Bridge {
    /// - Returns: JSON, or a text, where the command has an answer.
    func perform(_ name: String, _ values: [String: JSONValue]) -> String? {
        func text(_ key: String) -> String { values[key]?.stringValue ?? "" }
        func isOn(_ key: String) -> Bool { values[key]?.boolValue ?? false }
        func number(_ key: String) -> Int { values[key]?.numberValue.map { Int($0) } ?? 0 }
        let id = values["task"]?.stringValue.flatMap(UUID.init(uuidString:))
        var item: TaskFiles.Item? {
            guard let id, let files = model.files(of: id) else { return nil }
            let path = text("path"), folder = path.split(separator: "/").dropLast().joined(separator: "/")
            return files.items(in: folder).first { $0.id == text("item") }
        }

        switch name {
        // MARK: The app
        case "text": return L(LocalText(stringLiteral: text("key")))
        case "onScreen": shell.appIsOnScreen(isOn("on"))
        case "answered": Kotlin.answered(number("reply"), values["value"])
        case "background":
            switch text("state") {
            case "began": surroundings.began()
            default: surroundings.end(bySystem: true)
            }
        case "openURL": if let url = URL(string: text("url")) { model.handleOpenURL(url) }
        case "openFile": model.openFile(URL(fileURLWithPath: text("path")))
        case "say": model.showBanner(text("text"))
        case "tapBanner": shell.overlay.tapBanner()
        case "closeNotice":
            if isOn("act") { model.notice?.act(model) }
            model.notice = nil

        // MARK: Pages
        case "tab": shell.selectedTab = text("tab") == "plugins" ? .plugins : text("tab") == "settings" ? .settings : .downloads
        case "filter":
            shell.selectedTab = .downloads
            shell.taskFilter = TaskFilter.allCases.first { "\($0)" == text("filter") } ?? .all
        case "openTask": if let id { shell.downloadsPath = [.task(id)] }
        case "openFolder": if let id { shell.downloadsPath.append(.folder(id, text("path"))) }
        case "back": if !shell.downloadsPath.isEmpty { shell.downloadsPath.removeLast() }

        // MARK: Tasks
        case "pause": if let id { model.pause(id) }
        case "resume": if let id { model.resume(id) }
        case "stopSeeding": if let id { model.coordinator.stopSeeding(id) }
        case "delete": if let id { model.delete(id, deleteFiles: isOn("files")) }
        case "renameTask":
            if let id, let task = model.store.task(id) { try? model.coordinator.edit(id, TaskPlacement(title: text("name"), directory: task.directory, outside: task.outside)) }
        case "renameFile": if let id, let item { model.rename(item, to: text("name"), in: id) }
        case "deleteFile": if let id, let item { model.delete(item, in: id) }
        case "fileFirst": if let id, let item { model.setFirst(item, isOn("on"), in: id) }
        case "fetchAgain": if let id, let item { model.fetchAgain(item, in: id) }
        case "play": if let id, let item { model.player.play(item, of: id) }

        case "player": (model.player as? FilePlayer)?.hear(values)
        case "newTask": shell.overlay.newTask = NewTaskRequest()

        // MARK: Pages made of rows, and windows
        case "act":
            let value = values["value"] ?? .null
            if text("page") == "task" { taskDeeds[text("act")]?(value) } else { places.page(text("page"))?.act(text("act"), value) }
        case "closePage": if let newTask, newTask.id == text("page") { closeNewTask(newTask) } else { places.close(text("page")) }
        case "browser": runner.perform(text("what"), text("text"), model)
        case "showBrowser": runner.showBrowser()
        case "exitPlugin": shell.exitPlugin(showDownloads: isOn("downloads"))
        case "remind":
            guard let id else { break }
            shell.showTask(id)
            model.pluginService.desk.present(id)
        // A plug-in's, or the app's own.
        case "log": return (try? JSONEncoder().encode(LogScreen(values["plugin"]?.stringValue.map(model.plugins.logLines) ?? model.log.lines))).map { String(decoding: $0, as: UTF8.self) }
        case "clearLog": if let id = values["plugin"]?.stringValue { model.plugins.clearLog(id) } else { model.log.clear() }
        default: Kotlin.log("unknown command: \(name)", error: true)
        }
        return nil
    }
}
