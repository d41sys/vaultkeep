import SwiftUI
import VaultCore
import VaultPlatform

/// Everything about one item, as lines of a label and its value.
struct CredentialDetailView: View {
    let model: AppModel
    let id: UUID
    let onEdit: () -> Void
    let onToggleFavorite: () -> Void
    let onToggleArchive: () -> Void
    let onShowLarge: (LargeSecret) -> Void
    #if os(iOS)
    let onDelete: () -> Void
    #endif
    /// Receives the name of what was copied, or nil when copying failed.
    var onCopy: (String?) -> Void = { _ in }

    @Environment(\.openURL) private var openURL
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealPassword = false
    @State private var revealedCardValues: Set<String> = []
    /// By the whole field: an edit or a sync can put another one in its place.
    @State private var revealedFields: Set<CustomField> = []
    @State private var revealedHistory: Set<PasswordHistoryEntry> = []
    @State private var historyExpanded = false

    var body: some View {
        if let credential = model.credential(id) {
            details(credential)
                #if os(iOS)
                .navigationTitle(credential.displayTitle)
                .toolbar {
                    ToolbarItem {
                        Button(favoriteTitle(credential), systemImage: credential.favorite.value ? "star.fill" : "star",
                               action: onToggleFavorite)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit", action: onEdit)
                            .keyboardShortcut("e", modifiers: .command)
                    }
                    ToolbarItem(placement: .secondaryAction) {
                        Button(archiveTitle(credential), systemImage: archiveSymbol(credential), action: onToggleArchive)
                    }
                    ToolbarItem(placement: .secondaryAction) {
                        Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                    }
                }
                #endif
        } else {
            ContentUnavailableView("Item deleted", systemImage: "trash")
        }
    }

    private func details(_ c: Credential) -> some View {
        VKPageScroll {
            VStack(alignment: .leading, spacing: 0) {
                header(c)
                switch c.kind {
                case .login: account(c)
                case .card: card(c.card?.details ?? CardDetails())
                case .note: notes(c)
                }
                websites(c)
                customFields(c)
                if c.kind != .note { notes(c) }
                VKRowDivider()
                history(c)
                VKMetadataRow(label: "Last updated") {
                    Text(c.lastModified.date.formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(VKSpace.inset)
            .vkPageWidth()
        }
    }

    private func header(_ c: Credential) -> some View {
        VKTitleRow(pictureSize: MonogramAvatar.Size.large.dimension) {
            MonogramAvatar(c, size: .large)
        } words: {
            Text(c.displayTitle)
                .font(.title2.weight(.semibold))
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            let subtitle = c.kind == .login ? (text: c.primaryHost ?? "", spoken: c.primaryHost ?? "") : c.subtitle
            let showsSubtitle = !subtitle.text.isEmpty
            if showsSubtitle || c.archived.value {
                HStack(spacing: VKSpace.xs) {
                    if showsSubtitle {
                        Text(subtitle.text)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityLabel(subtitle.spoken)
                    }
                    if c.archived.value { TagPill(text: "Archived", systemImage: "archivebox.fill") }
                }
            }
        } buttons: {
            #if os(macOS)
            HStack(spacing: VKSpace.xxs) {
                VKIconButton(title: favoriteTitle(c), systemImage: c.favorite.value ? "star.fill" : "star",
                             tint: c.favorite.value ? .yellow : .secondary,
                             shortcut: LoginCommand.toggleFavorite.shortcut, action: onToggleFavorite)
                VKIconButton(title: archiveTitle(c), systemImage: archiveSymbol(c),
                             shortcut: LoginCommand.toggleArchive.shortcut, action: onToggleArchive)
                VKIconButton(title: "Edit \(c.kind.name)", systemImage: "pencil", shortcut: LoginCommand.edit.shortcut,
                             action: onEdit)
            }
            #endif
        }
        .padding(.leading, VKSpace.sm)
        .padding(.trailing, VKSpace.inset)
        .padding(.vertical, VKSpace.sm)
    }

    private func favoriteTitle(_ c: Credential) -> String {
        c.favorite.value ? "Remove from favorites" : "Add to favorites"
    }

    private func archiveTitle(_ c: Credential) -> String { c.archived.value ? "Unarchive" : "Archive" }

    private func archiveSymbol(_ c: Credential) -> String { c.archived.value ? "tray.and.arrow.up" : "archivebox" }

    // MARK: Rows

    @ViewBuilder
    private func account(_ c: Credential) -> some View {
        if !c.username.value.isEmpty || !c.password.value.isEmpty || !c.totpSecret.value.isEmpty { VKRowDivider() }
        if !c.username.value.isEmpty {
            VKMetadataRow(label: "Username") {
                Text(c.username.value).textSelection(.enabled)
            } accessory: {
                copyButton("username", c.username.value)
            }
        }
        if !c.password.value.isEmpty {
            VKMetadataRow(label: "Password") {
                SecretText(value: c.password.value, revealed: revealPassword)
            } accessory: {
                RevealButton(isRevealed: revealing($revealPassword))
                largeButton("Password", name: "password", c.password.value)
                copyButton("password", c.password.value)
            }
            if revealPassword {
                VKMetadataRow(label: "Strength") { StrengthMeter(strength: PasswordStrength(c)) }
                    .transition(.opacity)
            }
        }
        if let totp = c.totp {
            VKMetadataRow(label: "One-time code") {
                TOTPCodeView(totp: totp)
            } accessory: {
                CopyFeedbackButton(label: "one-time code") { copy(totp.code(), "one-time code") }
            }
        } else if !c.totpSecret.value.isEmpty {
            VKMetadataRow(label: "One-time code") {
                UnusableSecretLabel(text: "VaultKeep cannot make codes from the saved secret. Edit the login to fix it.")
            }
        }
    }

    @ViewBuilder
    private func card(_ card: CardDetails) -> some View {
        if card != CardDetails() { VKRowDivider() }
        if !card.holder.isEmpty {
            VKMetadataRow(label: "Name on card") {
                Text(card.holder).textSelection(.enabled)
            } accessory: {
                copyButton("name on card", card.holder)
            }
        }
        cardSecret("Number", name: "number", value: CardNumberText.plain(card.number),
                   shown: CardNumberText.grouped(card.number))
        if !card.expiry.isEmpty {
            VKMetadataRow(label: "Expiry date") {
                Text(card.expiry).textSelection(.enabled)
            } accessory: {
                copyButton("expiry date", card.expiry)
            }
        }
        cardSecret("Security code", name: "security code", value: card.code)
        cardSecret("PIN", name: "PIN", value: card.pin)
    }

    @ViewBuilder
    private func cardSecret(_ label: String, name: String, value: String, shown: String? = nil) -> some View {
        if !value.isEmpty {
            VKMetadataRow(label: label) {
                SecretText(value: shown ?? value, revealed: revealedCardValues.contains(name))
            } accessory: {
                RevealButton(label: name, isRevealed: revealing(membership(of: name, in: $revealedCardValues)))
                largeButton(label, name: name, value)
                copyButton(name, value)
            }
        }
    }

    @ViewBuilder
    private func websites(_ c: Credential) -> some View {
        if !c.urls.value.isEmpty || !c.tags.value.isEmpty { VKRowDivider() }
        ForEach(Array(c.urls.value.enumerated()), id: \.offset) { index, url in
            VKMetadataRow(label: index == 0 ? "Website" : "Website \(index + 1)") {
                if let target = openableURL(url) {
                    Button(url) {
                        model.session.noteActivity()
                        openURL(target)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(accent.accentTextColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("Open \(url)")
                } else {
                    Text(url)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } accessory: {
                copyButton("website", url)
            }
        }
        if !c.tags.value.isEmpty {
            VKMetadataRow(label: "Tags") {
                TagFlowLayout(spacing: VKSpace.xxs) {
                    ForEach(c.tags.value, id: \.self) { TagPill(text: $0) }
                }
            }
        }
    }

    @ViewBuilder
    private func customFields(_ c: Credential) -> some View {
        if !c.customFields.value.isEmpty { VKRowDivider() }
        ForEach(Array(c.customFields.value.enumerated()), id: \.offset) { _, field in
            let label = field.name.isEmpty ? "Field" : field.name
            VKMetadataRow(label: label) {
                if field.isSecret {
                    SecretText(value: field.value, revealed: revealedFields.contains(field))
                } else {
                    Text(field.value).textSelection(.enabled)
                }
            } accessory: {
                if field.isSecret {
                    RevealButton(label: label, isRevealed: revealing(membership(of: field, in: $revealedFields)))
                    largeButton(label, name: label, field.value)
                }
                copyButton(label, field.value)
            }
        }
    }

    @ViewBuilder
    private func notes(_ c: Credential) -> some View {
        if !c.notes.value.isEmpty {
            // The text of a secure note is what the other kinds have notes beside.
            let label = c.kind == .note ? "Text" : "Notes"
            VKRowDivider()
            #if os(macOS)
            VKMetadataRow(label: label) {
                SecretTextArea(text: c.notes.value) { copy($0, "selected text") }
            } accessory: {
                copyButton(label.lowercased(), c.notes.value)
            }
            #else
            VStack(alignment: .leading, spacing: 0) {
                VKMetadataRow(label: label) {
                    Color.clear.frame(height: 0)
                } accessory: {
                    copyButton(label.lowercased(), c.notes.value)
                }
                // Not selectable: the system's Copy would share the text with other devices and never clear it.
                Text(c.notes.value)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button("Copy \(label)", systemImage: "doc.on.doc") { _ = copy(c.notes.value, label.lowercased()) }
                    }
                    .padding(.horizontal, VKSpace.sm)
                    .padding(.bottom, VKSpace.xs)
            }
            #endif
        }
    }

    /// The disclosure keeps its size while pressed, and what is below moves with it.
    @ViewBuilder
    private func history(_ c: Credential) -> some View {
        if !c.passwordHistory.isEmpty {
            Button {
                withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) { historyExpanded.toggle() }
                model.session.noteActivity()
            } label: {
                VKMetadataRow(label: "Previous passwords") {
                    HStack(alignment: .firstTextBaseline, spacing: VKSpace.xs) {
                        Text("\(c.passwordHistory.count)").monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(historyExpanded ? 90 : 0))
                    }
                    .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous passwords (\(c.passwordHistory.count))")
            .accessibilityValue(historyExpanded ? "Expanded" : "Collapsed")

            VStack(spacing: 0) {
                if historyExpanded {
                    // By the whole entry: two devices can give different old passwords the same stamp.
                    ForEach(c.passwordHistory, id: \.self) { entry in
                        // An imported password can have no date.
                        VKMetadataRow(label: entry.stamp.millis == 0 ? "Old password"
                                      : "Set \(entry.stamp.date.formatted(date: .abbreviated, time: .shortened))") {
                            SecretText(value: entry.password, revealed: revealedHistory.contains(entry))
                        } accessory: {
                            RevealButton(label: "old password",
                                         isRevealed: revealing(membership(of: entry, in: $revealedHistory)))
                            largeButton("Old password", name: "old password", entry.password)
                            copyButton("old password", entry.password)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .clipped()
        }
    }

    // MARK: Actions

    private func largeButton(_ label: String, name: String, _ value: String) -> some View {
        VKIconButton(title: "Show \(name) in large letters", systemImage: "textformat.size") {
            onShowLarge(LargeSecret(label: label, item: model.credential(id)?.displayTitle ?? "", value: value))
        }
    }

    private func copyButton(_ name: String, _ value: String) -> some View {
        CopyFeedbackButton(label: name) { copy(value, name) }
    }

    private func copy(_ value: String, _ name: String) -> Bool {
        let copied = model.copy(value)
        onCopy(copied ? name : nil)
        return copied
    }

    private func membership<Element: Hashable>(of element: Element, in set: Binding<Set<Element>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(element) },
                set: { if $0 { set.wrappedValue.insert(element) } else { set.wrappedValue.remove(element) } })
    }

    /// Revealing is animated, because it can add a line, and counts as using the vault.
    private func revealing(_ isRevealed: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { isRevealed.wrappedValue }, set: { newValue in
            withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) { isRevealed.wrappedValue = newValue }
            model.session.noteActivity()
        })
    }
}

// MARK: - Flow Layout for Tag Chips

struct TagFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // As wide as the widest line, so that placing within this size breaks the lines at the same chips.
        frames(of: subviews, width: proposal.width ?? .infinity).reduce(CGRect.zero) { $0.union($1) }.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // The bounds may be rounded down to a pixel.
        for (subview, frame) in zip(subviews, frames(of: subviews, width: bounds.width + 0.5)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    /// Beside a label, the middle of the first line of chips is level with the middle of the label's text.
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .firstTextBaseline, let first = subviews.first else { return nil }
        return bounds.minY + first.sizeThatFits(.unspecified).height / 2 + VKLayout.bodyBaseline
    }

    private func frames(of subviews: Subviews, width: CGFloat) -> [CGRect] {
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        return subviews.map { subview in
            var size = subview.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if origin.x + size.width > width, origin.x > 0 {
                origin = CGPoint(x: 0, y: origin.y + rowHeight + spacing)
                rowHeight = 0
            }
            defer {
                origin.x += size.width + spacing
                rowHeight = max(rowHeight, size.height)
            }
            return CGRect(origin: origin, size: size)
        }
    }
}
