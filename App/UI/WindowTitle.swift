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
