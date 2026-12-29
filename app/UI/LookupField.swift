import AppKit
import SwiftUI

/// The field editor receives arrow keys before SwiftUI's scroll view.
/// Handle just result navigation, leaving editing and input methods to AppKit.
struct LookupField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let command: (Command) -> Bool

    enum Command { case previous, next, open, clear }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    final class Editor: NSObject, NSTextFieldDelegate {
        var field: LookupField
        init(_ field: LookupField) { self.field = field }
        func controlTextDidBeginEditing(_ note: Notification) { field.focused = true }
        func controlTextDidEndEditing(_ note: Notification) { field.focused = false }
        func controlTextDidChange(_ note: Notification) {
            if let input = note.object as? NSTextField { field.text = input.stringValue }
        }
        func control(_ control: NSControl, textView editor: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !editor.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): return field.command(.previous)
            case #selector(NSResponder.moveDown(_:)): return field.command(.next)
            case #selector(NSResponder.insertNewline(_:)): return field.command(.open)
            case #selector(NSResponder.cancelOperation(_:)): return field.command(.clear)
            default: return false
            }
        }
    }

    func makeCoordinator() -> Editor { Editor(self) }
    func makeNSView(context: Context) -> Field {
        let input = Field()
        input.placeholderString = "Search by file name or path"
        input.setAccessibilityLabel("Search by file name or path")
        input.setAccessibilityHelp("Use the arrow keys to select a result, then press Return.")
        input.font = .systemFont(ofSize: 14)
        input.isBezeled = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.isEditable = true
        input.isSelectable = true
        input.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.setContentHuggingPriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        input.delegate = context.coordinator
        return input
    }
    func updateNSView(_ input: Field, context: Context) {
        context.coordinator.field = self
        if input.stringValue != text, (input.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            input.stringValue = text
        }
    }
}
