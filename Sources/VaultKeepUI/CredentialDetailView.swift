import SwiftUI
import VaultCore
import VaultPlatform

/// Everything about one login, as lines of a label and its value.
struct CredentialDetailView: View {
    let model: AppModel
    let id: UUID
    let onEdit: () -> Void
    let onToggleFavorite: () -> Void
    /// Receives the name of what was copied, or nil when copying failed.
    var onCopy: (String?) -> Void = { _ in }

    @Environment(\.openURL) private var openURL
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealPassword = false
    @State private var revealedFields: Set<Int> = []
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
                }
                #endif
        } else {
            ContentUnavailableView("Login deleted", systemImage: "trash")
        }
    }

    private func details(_ c: Credential) -> some View {
        VKPageScroll {
            VStack(alignment: .leading, spacing: 0) {
                header(c)
                account(c)
                websites(c)
                customFields(c)
                notes(c)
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
            MonogramAvatar(title: c.displayTitle, seed: c.avatarSeed, size: .large)
        } words: {
            Text(c.displayTitle)
                .font(.title2.weight(.semibold))
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            if let host = c.primaryHost {
                Text(host)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } buttons: {
            #if os(macOS)
            HStack(spacing: VKSpace.xxs) {
                VKIconButton(title: favoriteTitle(c), systemImage: c.favorite.value ? "star.fill" : "star",
                             tint: c.favorite.value ? .yellow : .secondary,
                             shortcut: LoginCommand.toggleFavorite.shortcut, action: onToggleFavorite)
                VKIconButton(title: "Edit login", systemImage: "pencil", shortcut: LoginCommand.edit.shortcut, action: onEdit)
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
        ForEach(Array(c.customFields.value.enumerated()), id: \.offset) { index, field in
            let label = field.name.isEmpty ? "Field" : field.name
            VKMetadataRow(label: label) {
                if field.isSecret {
                    SecretText(value: field.value, revealed: revealedFields.contains(index))
                } else {
                    Text(field.value).textSelection(.enabled)
                }
            } accessory: {
                if field.isSecret {
                    RevealButton(label: label, isRevealed: revealing(membership(of: index, in: $revealedFields)))
                }
                copyButton(label, field.value)
            }
        }
    }

    @ViewBuilder
    private func notes(_ c: Credential) -> some View {
        if !c.notes.value.isEmpty {
            VKRowDivider()
            #if os(macOS)
            VKMetadataRow(label: "Notes") {
                Text(c.notes.value).textSelection(.enabled)
            } accessory: {
                copyButton("notes", c.notes.value)
            }
            #else
            VStack(alignment: .leading, spacing: 0) {
                VKMetadataRow(label: "Notes") {
                    Color.clear.frame(height: 0)
                } accessory: {
                    copyButton("notes", c.notes.value)
                }
                Text(c.notes.value)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
