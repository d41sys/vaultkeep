import SwiftUI

extension UserDefaults {
    /// Whether notes are shown as they were typed.
    var showsPlainNotes: Bool {
        get { bool(forKey: "VaultKeepPlainNotes") }
        set { set(newValue, forKey: "VaultKeepPlainNotes") }
    }
}

/// The notes of an item, or the text of a secure note, with the headings, lists and links in it shown as such. Copying
/// gives the text as typed.
struct NoteRow: View {
    let label: String
    let note: String
    let defaults: UserDefaults
    let onActivity: () -> Void
    /// Copies a value under a name, and says whether that worked.
    let onCopy: (String, String) -> Bool

    @State private var isPlain: Bool
    @State private var layout = NoteLayout()
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(label: String, note: String, defaults: UserDefaults, onActivity: @escaping () -> Void,
         onCopy: @escaping (String, String) -> Bool) {
        self.label = label
        self.note = note
        self.defaults = defaults
        self.onActivity = onActivity
        self.onCopy = onCopy
        _isPlain = State(initialValue: defaults.showsPlainNotes)
    }

    var body: some View {
        let blocks = layout.blocks(of: note)
        #if os(macOS)
        VKMetadataRow(label: label) {
            text(blocks)
        } accessory: {
            buttons(blocks)
        }
        #else
        VStack(alignment: .leading, spacing: 0) {
            VKMetadataRow(label: label) {
                Color.clear.frame(height: 0)
            } accessory: {
                buttons(blocks)
            }
            text(blocks)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .contextMenu {
                    Button("Copy \(label)", systemImage: "doc.on.doc") { _ = onCopy(note, label.lowercased()) }
                }
                .padding(.horizontal, VKSpace.sm)
                .padding(.bottom, VKSpace.xs)
        }
        #endif
    }

    @ViewBuilder
    private func buttons(_ blocks: [NoteLayout.Block]?) -> some View {
        if blocks != nil {
            VKIconButton(title: isPlain ? "Show formatted" : "Show as plain text",
                         systemImage: isPlain ? "doc.richtext" : "doc.plaintext") {
                withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) { isPlain.toggle() }
                defaults.showsPlainNotes = isPlain
                onActivity()
            }
        }
        CopyFeedbackButton(label: label.lowercased()) { onCopy(note, label.lowercased()) }
    }

    @ViewBuilder
    private func text(_ blocks: [NoteLayout.Block]?) -> some View {
        if let blocks, !isPlain {
            NoteBlocks(blocks: blocks, onCopy: onCopy)
                .environment(\.openURL, OpenURLAction { url in
                    onActivity()
                    openURL(url)
                    return .handled
                })
                .transition(.opacity)
        } else {
            #if os(macOS)
            SecretTextArea(text: note) { onCopy($0, "selected text") }
                .transition(.opacity)
            #else
            // Not selectable: the system's Copy would share the text with other devices and never clear it.
            Text(note)
            #endif
        }
    }
}

/// Keeps what was worked out for a note, which can be long, for as long as the note stays the same.
@MainActor
private final class NoteLayout {
    struct Block: Identifiable {
        enum Content {
            case heading(level: Int, AttributedString)
            case text(StyledText)
            case quote(StyledText)
            case code(String)
        }

        let id: Int
        let content: Content
    }

    private var last: (note: String, blocks: [Block]?)?

    /// Nil if the note looks the same as plain text.
    func blocks(of note: String) -> [Block]? {
        if let last, last.note == note { return last.blocks }
        let format = NoteFormat(note)
        let blocks = format.isPlain ? nil : format.blocks.enumerated().map { id, block in
            let content: Block.Content = switch block {
            case .heading(let level, let runs): .heading(level: level, AttributedString(runs))
            case .text(let lines): .text(styledText(lines, isQuoted: false))
            case .quote(let lines): .quote(styledText(lines, isQuoted: true))
            case .code(let code): .code(code)
            }
            return Block(id: id, content: content)
        }
        last = (note, blocks)
        return blocks
    }
}

private struct NoteBlocks: View {
    let blocks: [NoteLayout.Block]
    let onCopy: (String, String) -> Bool
    @Environment(\.vkAccent) private var accent

    var body: some View {
        // Only what is on screen, if there are many. A few are better measured at once: the scroll bar then never jumps.
        if blocks.count > 40 {
            LazyVStack(alignment: .leading, spacing: VKSpace.xs) { rows }
        } else {
            VStack(alignment: .leading, spacing: VKSpace.xs) { rows }
        }
    }

    private var rows: some View {
        ForEach(blocks) { block in
            switch block.content {
            case .heading(let level, let words):
                Text(words)
                    .font(level == 1 ? .title3.weight(.semibold) : .headline)
                    .foregroundStyle(level > 2 ? .secondary : .primary)
                    .tint(accent.accentTextColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, block.id == 0 ? 0 : VKSpace.xxs)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHeading(AccessibilityHeadingLevel(note: level))
            case .text(let text):
                styled(text)
            case .quote(let text):
                styled(text)
                    .padding(.leading, VKSpace.sm)
                    .overlay(alignment: .leading) {
                        Capsule().fill(VKSurface.hairline).frame(width: VKSpace.hair)
                    }
            case .code(let code):
                NoteCode(code: code, onCopy: onCopy)
            }
        }
    }

    private func styled(_ text: StyledText) -> some View {
        #if os(macOS)
        SecretTextArea(styled: text) { onCopy($0, "selected text") }
        #else
        Text(text)
            .tint(accent.accentTextColor)
            .frame(maxWidth: .infinity, alignment: .leading)
        #endif
    }
}

/// A block of code with a button that copies it.
private struct NoteCode: View {
    let code: String
    let onCopy: (String, String) -> Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: VKSpace.xxs) {
            Text(code)
                .font(.body.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, VKSpace.inset)
            CopyFeedbackButton(label: "code") { onCopy(code, "code") }
                .alignmentGuide(.firstTextBaseline) { $0.height / 2 + VKLayout.bodyBaseline }
        }
        .padding(.leading, VKSpace.sm)
        .padding([.vertical, .trailing], VKSpace.inset)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))
    }
}

private extension AccessibilityHeadingLevel {
    init(note level: Int) {
        self = switch level {
        case 1: .h1
        case 2: .h2
        case 3: .h3
        case 4: .h4
        case 5: .h5
        default: .h6
        }
    }
}

// MARK: - Fonts

private extension AttributedString {
    init(_ runs: [NoteFormat.Run]) {
        self.init()
        for run in runs {
            var text = AttributedString(run.text)
            var intent: InlinePresentationIntent = []
            if run.style.contains(.bold) { intent.insert(.stronglyEmphasized) }
            if run.style.contains(.italic) { intent.insert(.emphasized) }
            if run.style.contains(.code) { intent.insert(.code) }
            if !intent.isEmpty { text.inlinePresentationIntent = intent }
            text.link = run.link
            append(text)
        }
    }
}

private extension NoteFormat.Marker {
    /// What stands before the words.
    var sign: String {
        switch kind {
        case .bullet: "•"
        case .number(let number): number
        case .tick(let isDone): isDone ? "☑" : "☐"
        }
    }

    /// Where the words start. The same for every kind, so that lists below each other share one edge.
    var indent: CGFloat { CGFloat(level + 1) * VKSpace.xl }
}

#if os(macOS)
private typealias StyledText = NSAttributedString

/// The lines with their signs hanging beside them.
private func styledText(_ lines: [NoteFormat.Line], isQuoted: Bool) -> NSAttributedString {
    let body = NSFont.preferredFont(forTextStyle: .body)
    let color = isQuoted ? NSColor.secondaryLabelColor : .labelColor
    let text = NSMutableAttributedString()
    for (index, line) in lines.enumerated() {
        let start = text.length
        if let marker = line.marker {
            text.append(NSAttributedString(string: marker.sign + "\t",
                                           attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        for run in line.runs {
            var font = run.style.contains(.code) ? NSFont.monospacedSystemFont(ofSize: body.pointSize, weight: .regular) : body
            if run.style.contains(.bold) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if run.style.contains(.italic) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            attributes[.link] = run.link
            text.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        if index < lines.count - 1 {
            text.append(NSAttributedString(string: "\n", attributes: [.font: body, .foregroundColor: color]))
        }
        if let marker = line.marker {
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = marker.indent - VKSpace.xl
            style.headIndent = marker.indent
            style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
            text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: start, length: text.length - start))
        }
    }
    return text
}
#else
private typealias StyledText = AttributedString

private func styledText(_ lines: [NoteFormat.Line], isQuoted: Bool) -> AttributedString {
    var text = AttributedString()
    for (index, line) in lines.enumerated() {
        if index > 0 { text.append(AttributedString("\n")) }
        if let marker = line.marker {
            text.append(AttributedString(String(repeating: "    ", count: marker.level) + marker.sign + " "))
        }
        text.append(AttributedString(line.runs))
    }
    if isQuoted { text.foregroundColor = .secondary }
    return text
}
#endif
