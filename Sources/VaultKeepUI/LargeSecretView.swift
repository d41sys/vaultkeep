import SwiftUI
import VaultCore

/// A secret to read off the screen, one character at a time.
struct LargeSecret: Identifiable {
    let id = UUID()
    /// What the secret is: "Password".
    let label: String
    /// What it belongs to.
    let item: String
    let characters: [LargeCharacter]

    init(label: String, item: String, value: String) {
        self.label = label; self.item = item
        characters = value.enumerated().map { LargeCharacter($1, position: $0 + 1) }
    }
}

extension LargeSecret {
    /// The password of a login or the number of a card. Nil if there is none, and for a note, which is no secret to type.
    init?(mainOf item: Credential) {
        guard item.kind != .note, let source = ItemCopy.main.source(in: item) else { return nil }
        self.init(label: source.name.capitalized, item: item.displayTitle, value: source.value())
    }
}

/// One character as it is shown and spoken. What a person sees as one, such as a letter with its accents or an emoji,
/// counts as one.
struct LargeCharacter: Identifiable, Equatable {
    enum Kind { case letter, digit, sign }

    /// Counted from 1, as a bank does that asks for "the third character".
    let position: Int
    let shown: String
    let spoken: String
    let kind: Kind
    /// `shown` stands for something that has no shape of its own.
    let isStandIn: Bool
    /// The code of what sticks to the character and cannot be seen: who types only what is seen types another secret.
    let hidden: String?
    var id: Int { position }

    init(_ character: Character, position: Int) {
        self.position = position
        let scalars = character.unicodeScalars
        let unseen = Self.unseen(in: character)
        let attached = zip(scalars, unseen).filter(\.1).map(\.0)
        if let (shown, spoken) = Self.blanks[character] {
            (self.shown, self.spoken, kind, isStandIn, hidden) = (shown, spoken, .sign, true, nil)
        } else if attached.count == scalars.count, !attached.isEmpty {
            let code = Self.code(attached)
            (shown, spoken, kind, isStandIn, hidden) = (code, Self.name(of: character) ?? code, .sign, true, nil)
        } else if !attached.isEmpty {
            var visible = String.UnicodeScalarView()
            visible.append(contentsOf: zip(scalars, unseen).filter { !$0.1 }.map(\.0))
            let text = String(visible)
            // Two signs that only the joiner made one.
            let plain = text.count == 1 ? Self(Character(text), position: position) : nil
            let names = attached.map { $0.properties.name?.lowercased() ?? Self.code([$0]) }
            (shown, kind, isStandIn) = (plain?.shown ?? text, plain?.kind ?? .sign, plain?.isStandIn ?? false)
            hidden = Self.code(attached)
            spoken = "\(plain?.spoken ?? text), followed by \(names.joined(separator: ", "))"
        } else {
            shown = String(character)
            (isStandIn, hidden) = (false, nil)
            if character.isWholeNumber {
                (kind, spoken) = (.digit, shown)
            } else if character.isLetter {
                (kind, spoken) = (.letter, character.isUppercase ? "capital \(character.lowercased())" : shown)
            } else {
                (kind, spoken) = (.sign, Self.name(of: character) ?? shown)
            }
        }
    }

    private static let blanks: [Character: (shown: String, spoken: String)] = [
        " ": ("␣", "space"), "\t": ("⇥", "tab"),
        "\n": ("↵", "line break"), "\r": ("↵", "line break"), "\r\n": ("↵", "line break"),
    ]

    /// Words people use, where Unicode's are others.
    private static let names: [Character: String] = [
        ".": "dot", "-": "hyphen", "_": "underscore", "/": "slash", "\\": "backslash", "@": "at sign", "^": "caret",
        "`": "backtick",
    ]

    /// Nil for what VoiceOver says better itself: an emoji of several parts.
    private static func name(of character: Character) -> String? {
        if let name = names[character] { return name }
        guard character.unicodeScalars.count == 1 else { return nil }
        return character.unicodeScalars.first?.properties.name?.lowercased()
    }

    private static func code(_ scalars: [Unicode.Scalar]) -> String {
        scalars.map { "U+" + String(format: "%04X", $0.value) }.joined(separator: " ")
    }

    /// For each scalar, whether it leaves no trace. In an emoji a joiner, a selector and the letters of a flag show, as the
    /// picture they make, but only in their place: a joiner that joins nothing is as unseen as after a letter.
    private static func unseen(in character: Character) -> [Bool] {
        let scalars = Array(character.unicodeScalars)
        guard isEmoji(character) else { return scalars.map(isInvisible) }
        return scalars.indices.map { index in
            let scalar = scalars[index]
            guard isInvisible(scalar) else { return false }
            let before = index > 0 ? scalars[index - 1] : nil
            switch scalar.value {
            case 0xFE0F: return before?.properties.isEmoji != true
            case 0x200D:
                let joins = before.map { $0.properties.isEmoji || $0 == "\u{FE0F}" } ?? false
                return !(joins && index + 1 < scalars.count && scalars[index + 1].properties.isEmoji)
            case 0xE0020...0xE007F: return scalars[0] != "\u{1F3F4}"
            default: return true
            }
        }
    }

    /// Whether it is shown as a picture.
    private static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        return scalars.contains { $0.properties.isEmojiPresentation || $0 == "\u{20E3}" }
            || (scalars.contains("\u{FE0F}") && scalars.contains { $0.properties.isEmoji && !$0.isASCII })
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace || scalar.properties.isDefaultIgnorableCodePoint { return true }
        return switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .unassigned: true
        default: false
        }
    }
}

/// A sheet with every character of a secret in its own box, and its place under it.
struct LargeSecretView: View {
    let secret: LargeSecret
    /// Empties the sheet at once, before the system has moved it away.
    let isLocked: Bool
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    private let columns = 10
    private static let shownRows = 5
    #else
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var columns: Int { sizeClass == .compact ? 5 : 10 }
    #endif

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: VKSpace.hair) {
                Text(secret.label)
                    .font(.title3.bold())
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(secret.item)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, VKSpace.lg)
            .padding(.top, VKSpace.lg)
            .padding(.bottom, VKSpace.md)
            let rows = (secret.characters.count + columns - 1) / columns
            if rows <= Self.shownRows {
                characters.padding(.bottom, VKSpace.lg)
            } else {
                // Half a row more says that there is more.
                VKPageScroll { characters.padding(.bottom, VKSpace.lg) }
                    .frame(height: (CGFloat(Self.shownRows) + 0.5) * (VKLayout.largeCharacterHeight + VKSpace.xxs))
            }
            VKActionBar(actions: [VKAction(title: "Close", systemImage: "xmark", shortcut: .cancelAction) { dismiss() }]) {
                VKBarTitle(title: "\(secret.characters.count) character\(secret.characters.count == 1 ? "" : "s")",
                           systemImage: "textformat.size")
            }
        }
        .frame(width: CGFloat(columns) * (VKLayout.largeCharacterWidth + VKSpace.xxs) - VKSpace.xxs + 2 * VKSpace.lg)
        #else
        NavigationStack {
            ScrollView { characters.padding(.vertical, VKSpace.lg) }
                .navigationTitle(secret.label)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .presentationDetents([.medium, .large])
        #endif
    }

    private var characters: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: VKSpace.xxs), count: columns), spacing: VKSpace.xxs) {
            if !isLocked {
                ForEach(secret.characters) { LargeCharacterBox(character: $0) }
            }
        }
        .padding(.horizontal, VKSpace.lg)
    }
}

/// The monospaced font draws 0 and O, and 1, l and I, in different shapes. The color comes on top of that.
private struct LargeCharacterBox: View {
    let character: LargeCharacter

    private var color: Color {
        switch character.kind {
        case .letter: .primary
        case .digit: VKCharacterColor.digit
        case .sign: VKCharacterColor.sign
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(character.shown)
                .font(.system(character.shown.count > 2 ? .caption : .title, design: .monospaced).weight(.medium))
                .foregroundStyle(character.isStandIn ? AnyShapeStyle(.secondary) : AnyShapeStyle(color))
                .minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let hidden = character.hidden {
                Text(hidden)
                    .font(.caption.monospaced())
                    .foregroundStyle(VKTextColor.warning)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            Text("\(character.position)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, VKSpace.xxs)
        .frame(height: VKLayout.largeCharacterHeight)
        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(character.position), \(character.spoken)")
    }
}
