import AppKit
import DMCore
import SwiftUI

/// The field the address is written in. It takes the keys by itself when it comes: SwiftUI's own, in a toolbar, leaves them with the
/// web page that had them, which then reads what is written.
struct AddressField: NSViewRepresentable {
    @Binding var text: String
    let submit: () -> Void
    /// The user goes on elsewhere, or gives up.
    let end: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = Field(string: text)
        field.placeholderString = L("Search or enter address")
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) { context.coordinator.field = self }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Not in the middle of the change that brings it.
            Task { @MainActor [weak self] in
                guard let self, let window, currentEditor() == nil else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: AddressField
        init(_ field: AddressField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) { (notification.object as? NSTextField).map { field.text = $0.stringValue } }
        func controlTextDidEndEditing(_ notification: Notification) { field.end() }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)): field.submit()
            case #selector(NSResponder.cancelOperation(_:)): field.end()
            default: return false
            }
            return true
        }
    }
}
