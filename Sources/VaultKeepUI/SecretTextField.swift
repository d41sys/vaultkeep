import SwiftUI
import VaultPlatform

/// An editable secret shown in clear. On the Mac, Copy and Cut hand the selected text to `onCopy` instead of the
/// system, which would put it on the clipboard without `ClipboardService`: shared with other devices and never
/// cleared. With `onImage`, an image pasted or dropped there goes to it; text is pasted as ever. On iOS this is an
/// ordinary text field.
struct SecretTextField: View {
    let title: String
    @Binding var text: String
    let onCopy: (String) -> Bool
    var onImage: ((QRImage) -> Void)?

    var body: some View {
        #if os(macOS)
        MacSecretTextField(title: title, text: $text, onCopy: onCopy, onImage: onImage)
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
    let onCopy: (String) -> Bool
    let onImage: ((QRImage) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        let cell = SecretFieldCell(textCell: "")
        cell.isEditable = true
        cell.isSelectable = true
        // `vkField` draws the surface and the ring.
        cell.isBordered = false
        cell.drawsBackground = false
        cell.focusRingType = .none
        cell.isScrollable = true
        cell.usesSingleLineMode = true
        cell.editor.onCopy = { [coordinator = context.coordinator] in coordinator.parent.onCopy($0) }
        if onImage != nil {
            cell.editor.onImage = { [coordinator = context.coordinator] in coordinator.parent.onImage?($0) }
        }
        field.cell = cell
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.placeholderString = title
        // Set on the field, which overrides its editor's own settings for these two when editing starts.
        field.isAutomaticTextCompletionEnabled = false
        if #available(macOS 15.2, *) { field.allowsWritingTools = false }
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        guard field.stringValue != text else { return }
        field.stringValue = text
        // The recorded edits belong to the replaced text.
        (field.cell as? SecretFieldCell)?.editor.undoHistory.removeAllActions()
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
    var onCopy: ((String) -> Bool)?
    var onImage: ((QRImage) -> Void)?
    /// Its own, because the window's would outlive this editor and keep the secret.
    let undoHistory = UndoManager()
    override var undoManager: UndoManager? { undoHistory }

    // The Edit menu's actions. Unhandled here, they would go to the window and its own undo manager.
    @objc func undo(_ sender: Any?) { undoHistory.undo() }
    @objc func redo(_ sender: Any?) { undoHistory.redo() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): undoHistory.canUndo
        case #selector(redo(_:)): undoHistory.canRedo
        // An image alone would leave Paste disabled.
        case #selector(paste(_:)) where onImage != nil && QRImage.isOffered(on: .general): true
        default: super.validateUserInterfaceItem(item)
        }
    }

    override func paste(_ sender: Any?) {
        if let onImage, let image = QRImage(pasteboard: .general) { onImage(image) } else { super.paste(sender) }
    }

    // Left to the text view, a dropped image file would be typed into the field as its path.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + (onImage == nil ? [] : [.fileURL, .png, .tiff])
    }

    /// Decided when a drag comes in: it asks again at every move, and the image is loaded only when it is dropped.
    private var dragHoldsImage = false

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dragHoldsImage = onImage != nil && QRImage.isOffered(on: sender.draggingPasteboard)
        return dragHoldsImage ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dragHoldsImage ? .copy : super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dragHoldsImage || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard dragHoldsImage, let onImage, let image = QRImage(pasteboard: sender.draggingPasteboard) else {
            return super.performDragOperation(sender)
        }
        onImage(image)
        return true
    }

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
        smartInsertDeleteEnabled = false
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undoHistoryDidChange), name: name,
                                                   object: undoHistory)
        }
    }

    /// Undo and Redo change the text without a text-change notification. Without one, the field would show one
    /// password and the draft would save another.
    @objc private func undoHistoryDidChange(_ notification: Notification) { didChangeText() }

    /// ⌘-dragging can select several parts.
    private var selectedText: String {
        selectedRanges.map { (string as NSString).substring(with: $0.rangeValue) }.joined()
    }

    override func copy(_ sender: Any?) { _ = copySelection() }

    override func cut(_ sender: Any?) {
        // Nothing is deleted that is not on the clipboard.
        if copySelection() { delete(sender) }
    }

    /// False if nothing was selected, or it could not be copied.
    private func copySelection() -> Bool {
        let selected = selectedText
        return !selected.isEmpty && onCopy?(selected) == true
    }

    // Dragging and Services write the selection to a pasteboard as well.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }
    override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool { false }
}
#endif
