import SwiftUI

/// An editable secret shown in clear. Copy and Cut hand the selected text to `onCopy` instead of the system, which
/// would put it on the clipboard without `ClipboardService`: shared with other devices and never cleared.
struct SecretTextField: View {
    let title: String
    @Binding var text: String
    let onCopy: (String) -> Void

    var body: some View {
        #if os(macOS)
        MacSecretTextField(title: title, text: $text, onCopy: onCopy)
        #else
        TextField(title, text: $text)
            .font(.body.monospaced())
            .plainTextEntry()
        #endif
    }
}

#if os(macOS)
import AppKit

private struct MacSecretTextField: NSViewRepresentable {
    let title: String
    @Binding var text: String
    let onCopy: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        let cell = SecretFieldCell(textCell: "")
        cell.isEditable = true
        cell.isSelectable = true
        cell.isBezeled = true
        cell.bezelStyle = .roundedBezel
        cell.isScrollable = true
        cell.usesSingleLineMode = true
        cell.editor.onCopy = { [coordinator = context.coordinator] in coordinator.parent.onCopy($0) }
        field.cell = cell
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.placeholderString = title
        field.setAccessibilityLabel(title)
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MacSecretTextField

        init(_ parent: MacSecretTextField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
    }
}

/// Gives the field an editor of its own. The window's shared one also serves ordinary fields.
private final class SecretFieldCell: NSTextFieldCell {
    let editor = SecretFieldEditor()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
}

private final class SecretFieldEditor: NSTextView {
    var onCopy: ((String) -> Void)?

    convenience init() {
        self.init(frame: .zero)
        isFieldEditor = true
        isRichText = false
        allowsUndo = true
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isContinuousSpellCheckingEnabled = false
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undoManagerDidChange), name: name, object: nil)
        }
    }

    /// Undo and Redo change the text without a text-change notification. Without one, the field would show one
    /// password and the draft would save another.
    @objc private func undoManagerDidChange(_ notification: Notification) {
        guard let manager = notification.object as? UndoManager, manager === undoManager else { return }
        didChangeText()
    }

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0 else { return }
        onCopy?((string as NSString).substring(with: range))
    }

    override func cut(_ sender: Any?) {
        guard selectedRange().length > 0 else { return }
        copy(sender)
        delete(sender)
    }

    // Dragging and Services write the selection to a pasteboard as well.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }
    override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool { false }
}
#endif
