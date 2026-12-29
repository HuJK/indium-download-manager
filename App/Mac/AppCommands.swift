import DMCore
import SwiftUI

/// The menu bar.
struct AppCommands: Commands {
    let model: AppModel
    @Bindable var shell: DesktopShell
    let windows: Windows
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Only here does the app learn how it is opened.
        let _ = (windows.openMain = { openWindow(id: IndiumApp.mainWindow) })
        CommandGroup(replacing: .appSettings) { Button("Settings...") { windows.showSettings() }.keyboardShortcut(",") }
        CommandGroup(replacing: .newItem) {
            Button("New Download") { shell.overlayInFront(for: windows.front).present(NewTaskRequest()) }.keyboardShortcut("n")
            Button("Open File") { TaskCommands.openFile(model) }.keyboardShortcut("o").disabled(model.fileEndings.isEmpty)
        }
        CommandGroup(after: .sidebar) {
            Toggle("Details", isOn: $shell.showsDetails).keyboardShortcut("i", modifiers: [.command, .option])
        }
        CommandMenu("Downloads") {
            TaskCommands(model: model, shell: shell, tasks: shell.picked, hasKeys: true)
            Divider()
            Button("Pause All") { model.store.tasks.filter(\.isActive).forEach { model.pause($0.id) } }
                .disabled(!model.store.tasks.contains(where: \.isActive))
            Button("Resume All") { model.store.tasks.filter { $0.state == .paused }.forEach { model.resume($0.id) } }
                .disabled(!model.store.tasks.contains { $0.state == .paused })
        }
        CommandGroup(before: .windowList) {
            Button("Download List") { shell.showDownloads() }.keyboardShortcut("0")
        }
        // There is no help book.
        CommandGroup(replacing: .help) {}
    }
}

/// What can be done with the picked tasks: in the menu bar, and in the menu of the list.
struct TaskCommands: View {
    let model: AppModel
    let shell: DesktopShell
    let tasks: Set<UUID>
    /// Only in one place, or the system knows two for each.
    var hasKeys = false

    private var picked: [DownloadTask] { model.store.tasks.filter { tasks.contains($0.id) } }
    private var files: [URL] { picked.compactMap { $0.openURL(in: model.layout) } }

    var body: some View {
        let picked = picked, files = files
        Button("Open") { Self.open(files) }.keyboardShortcut(hasKeys ? KeyboardShortcut(.downArrow) : nil).disabled(files.isEmpty)
        Button("Quick Look") { shell.quickLook = files.first }.keyboardShortcut(hasKeys ? KeyboardShortcut("y") : nil).disabled(files.isEmpty)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(files) }.keyboardShortcut(hasKeys ? KeyboardShortcut("r") : nil).disabled(files.isEmpty)
        if !hasKeys, !files.isEmpty { ShareLink(items: files) { Text("Share") } }
        Divider()
        if picked.contains(where: { $0.state == .seeding }) {
            Button("Stop Seeding") { picked.filter { $0.state == .seeding }.forEach { model.coordinator.stopSeeding($0.id) } }
        }
        let running = picked.filter { $0.isActive && $0.state != .seeding }, stopped = picked.filter { [.paused, .failed, .needsForeground].contains($0.state) }
        Button("Pause") { running.forEach { model.pause($0.id) } }.disabled(running.isEmpty)
        Button("Resume") { stopped.forEach { model.resume($0.id) } }.disabled(stopped.isEmpty)
        Divider()
        Button("Copy Link") { model.platform.copy(picked.compactMap(\.source.originURL).map(LinkText.text(of:)).joined(separator: "\n"), html: false) }
            .disabled(!picked.contains { $0.source.originURL != nil })
        Divider()
        Button("Remove Task (Keep Files)") { shell.deletion = deletion(picked, withFiles: false) }.keyboardShortcut(hasKeys ? KeyboardShortcut(.delete) : nil).disabled(picked.isEmpty)
        Button("Remove Task and Files") { shell.deletion = deletion(picked, withFiles: true) }
            .keyboardShortcut(hasKeys ? KeyboardShortcut(.delete, modifiers: [.command, .option]) : nil).disabled(picked.isEmpty)
    }

    static func open(_ files: [URL]) { files.forEach { NSWorkspace.shared.open($0) } }

    private func deletion(_ picked: [DownloadTask], withFiles: Bool) -> Deletion {
        let title = picked.count == 1 ? L("Remove \"\(picked[0].title)\"?") : L("Remove the selected tasks?")
        return Deletion(title: title, button: withFiles ? L("Remove Task and Files") : L("Remove Task (Keep Files)")) {
            picked.forEach { model.delete($0.id, deleteFiles: withFiles) }
        }
    }

    static func openFile(_ model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = model.fileEndings.compactMap { .init(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach(model.openFile)
    }
}
