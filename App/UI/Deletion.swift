import SwiftUI

/// Something the user is about to delete: nothing goes before they said so.
struct Deletion {
    /// `Delete "name"?`
    let title: String
    /// What the button does, in words: what goes, and what stays.
    let button: String
    let action: @MainActor () -> Void
}

extension View {
    func asks(_ deletion: Binding<Deletion?>) -> some View {
        alert(deletion.wrappedValue?.title ?? "", isPresented: Binding(get: { deletion.wrappedValue != nil }, set: { if !$0 { deletion.wrappedValue = nil } }),
              presenting: deletion.wrappedValue) { deletion in
            Button(deletion.button, role: .destructive, action: deletion.action)
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// What can be done with a file or a folder that is there: in menus, and swiping from the leading edge.
struct FileActions: View {
    @Environment(AppModel.self) private var model
    let url: URL

    var body: some View {
        ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }.tint(.blue)
        Button { model.showInFiles(url) } label: { Label("Show in Files", systemImage: "folder") }.tint(.indigo)
    }
}
