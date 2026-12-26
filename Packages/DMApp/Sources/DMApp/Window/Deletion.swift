import Foundation

/// Something the user is about to delete: nothing goes before they said so.
struct Deletion {
    /// `Delete "name"?`
    let title: String
    /// What the button does, in words: what goes, and what stays.
    let button: String
    let action: @MainActor () -> Void
}
