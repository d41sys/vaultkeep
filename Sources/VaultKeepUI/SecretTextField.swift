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

/// Several lines of text that may be a secret: the text of a secure note, the notes of a login. Copy and Cut work as in
/// `SecretTextField`. It is as high as its text, and at least as high as `minHeight`. Without a binding it is read only.
struct SecretTextArea: View {
    let text: String
    /// The same text with its fonts and links, if it has any.
    var styled: NSAttributedString?
    var edit: ((String) -> Void)?
    var placeholder = ""
    var minHeight: CGFloat = 0
    let onCopy: (String) -> Bool

    init(text: String, onCopy: @escaping (String) -> Bool) {
        self.text = text
        self.onCopy = onCopy
    }

    /// Keep one `text` for as long as it says the same: another one is laid out anew.
    init(styled text: NSAttributedString, onCopy: @escaping (String) -> Bool) {
        self.init(text: text.string, onCopy: onCopy)
        styled = text
    }

    init(_ placeholder: String, text: Binding<String>, minHeight: CGFloat, onCopy: @escaping (String) -> Bool) {
        self.placeholder = placeholder
        self.text = text.wrappedValue
        edit = { text.wrappedValue = $0 }
        self.minHeight = minHeight
        self.onCopy = onCopy
    }

    var body: some View {
        MacSecretTextArea(text: text, styled: styled, edit: edit, minHeight: minHeight, onCopy: onCopy)
            .background(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .accessibilityHidden(true)
                }
            }
            // The first line stands where that of a `Text` would.
            .alignmentGuide(.firstTextBaseline) { _ in MacSecretTextArea.font.ascender.rounded() }
    }
}

private struct MacSecretTextArea: NSViewRepresentable {
    static let font = NSFont.preferredFont(forTextStyle: .body)

    let text: String
    let styled: NSAttributedString?
    let edit: ((String) -> Void)?
    let minHeight: CGFloat
    let onCopy: (String) -> Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.vkAccent) private var accent

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SecretFieldEditor {
        let view = SecretFieldEditor(isFieldEditor: false)
        view.isEditable = edit != nil
        view.font = Self.font
        view.textColor = .labelColor
        // `vkField` draws the surface and the ring.
        view.drawsBackground = false
        view.focusRingType = .none
        // SwiftUI sets its height. Resizing itself, it would leave the top of a tall field empty.
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.onCopy = { [coordinator = context.coordinator] in coordinator.parent.onCopy($0) }
        view.string = text
        if let styled { view.textStorage?.setAttributedString(styled) }
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: SecretFieldEditor, context: Context) {
        let old = context.coordinator.parent.styled
        context.coordinator.parent = self
        view.linkTextAttributes = [.foregroundColor: NSColor(accent.accentTextColor), .cursor: NSCursor.pointingHand]
        guard styled !== old || view.string != text else { return }
        view.string = text
        if let styled { view.textStorage?.setAttributedString(styled) }
        // The recorded edits belong to the replaced text.
        view.undoHistory.removeAllActions()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SecretFieldEditor, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let room = CGSize(width: width, height: .greatestFiniteMagnitude)
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let height = if let styled {
            styled.boundingRect(with: room, options: options).height
        } else {
            // An empty last line has no height of its own.
            ((text.isEmpty || text.last?.isNewline == true ? text + " " : text) as NSString)
                .boundingRect(with: room, options: options, attributes: [.font: Self.font]).height
        }
        return CGSize(width: width, height: max(height.rounded(.up), minHeight))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MacSecretTextArea

        init(_ parent: MacSecretTextArea) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.edit?(view.string)
            // Once the view has grown by the new line, which is out of sight until then.
            Task { view.scrollRangeToVisible(view.selectedRange()) }
        }

        func textView(_ view: NSTextView, clickedOnLink link: Any, at index: Int) -> Bool {
            if let url = link as? URL { parent.openURL(url) }
            return true
        }

        /// The system's Copy Link would share the address with other devices and never clear it.
        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at index: Int) -> NSMenu? {
            guard let text = view.textStorage, index < text.length,
                  let url = text.attribute(.link, at: index, effectiveRange: nil) as? URL else { return menu }
            let menu = NSMenu()
            for (title, action) in [("Open Link", #selector(openLink)), ("Copy Link", #selector(copyLink))] {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = url
            }
            return menu
        }

        @objc private func openLink(_ item: NSMenuItem) {
            if let url = item.representedObject as? URL { parent.openURL(url) }
        }

        @objc private func copyLink(_ item: NSMenuItem) {
            if let url = item.representedObject as? URL { _ = parent.onCopy(url.absoluteString) }
        }
    }
}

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
        let old = field.stringValue
        guard old != text else { return }
        let caret = field.currentEditor()?.selectedRange.location
        field.stringValue = text
        // A card number is grouped anew while it is typed.
        if let caret {
            field.currentEditor()?.selectedRange = NSRange(location: CardNumberText.caret(after: caret, in: old, movedTo: text),
                                                           length: 0)
        }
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
    let editor = SecretFieldEditor(isFieldEditor: true)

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
        case #selector(paste(_:)) where onImage != nil && QRImage.mayHoldImage(.general): true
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

    // On its own, not as the editor of a field, Tab and Esc leave it as they leave a field. Option-Tab types a tab.
    override func insertTab(_ sender: Any?) {
        if isFieldEditor { super.insertTab(sender) } else { window?.selectNextKeyView(self) }
    }

    override func insertBacktab(_ sender: Any?) {
        if isFieldEditor { super.insertBacktab(sender) } else { window?.selectPreviousKeyView(self) }
    }

    override func keyDown(with event: NSEvent) {
        // While a letter is being composed, Esc ends that.
        let isEscape = event.charactersIgnoringModifiers == "\u{1b}"
        if isEscape, !isFieldEditor, !hasMarkedText() { nextResponder?.keyDown(with: event) } else { super.keyDown(with: event) }
    }

    /// Without a default: `init()` is the one of `NSView`, which sets nothing of this.
    convenience init(isFieldEditor: Bool) {
        self.init(frame: .zero)
        self.isFieldEditor = isFieldEditor
        isRichText = false
        allowsUndo = true
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isContinuousSpellCheckingEnabled = false
        smartInsertDeleteEnabled = false
        inlinePredictionType = .no
        isAutomaticTextCompletionEnabled = false
        writingToolsBehavior = .none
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
