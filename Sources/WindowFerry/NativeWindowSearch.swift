import AppKit
import SwiftUI

struct NativeWindowSearch: NSViewRepresentable {
    @Binding var text: String
    var onSubmit: () -> Void
    /// Up (-1) or down (1).
    var onMove: (Int) -> Void
    var onCancel: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search windows or apps"
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Search windows or apps")
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.search = self
        if field.stringValue != text { field.stringValue = text }
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var search: NativeWindowSearch
        init(_ search: NativeWindowSearch) { self.search = search }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { search.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)): search.onSubmit()
            case #selector(NSResponder.moveUp(_:)): search.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): search.onMove(1)
            case #selector(NSResponder.cancelOperation(_:)):
                if search.text.isEmpty { search.onCancel() } else { search.text = ""; control.stringValue = "" }
            default: return false
            }
            return true
        }
    }
}
