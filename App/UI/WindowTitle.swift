import SwiftUI

extension View {
    /// The title of a window with buttons beside it. Some languages leave little room for it: it gets smaller
    /// instead of being cut off, and where that isn't enough its text ("...||window") is a shorter one.
    func windowTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.7).accessibilityAddTraits(.isHeader)
                }
            }
    }
}

extension EnvironmentValues {
    /// Closes the window of its own the view is in; nil: it is in none, but in a sheet.
    @Entry var closeWindow: (() -> Void)?
}

/// A form that looks as in the system's settings: on a Mac it has to be said, in every window.
struct GroupedForm<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View { Form { content }.formStyle(.grouped) }
}
