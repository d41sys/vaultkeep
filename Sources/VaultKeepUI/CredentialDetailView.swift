import SwiftUI
import VaultCore
import VaultPlatform

struct CredentialDetailView: View {
    let model: AppModel
    let id: UUID
    var onDeleted: (() -> Void)?

    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent
    @State private var revealPassword = false
    @State private var revealedFields: Set<Int> = []
    @State private var revealedHistory: Set<Stamp> = []
    @State private var historyExpanded = false
    @State private var isEditing = false
    @State private var showDeleteConfirmation = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let credential = model.credential(id) {
                detailScroll(credential)
                    #if os(iOS)
                    .navigationTitle(credential.displayTitle)
                    .toolbar {
                        ToolbarItem {
                            Button {
                                toggleFavorite(credential)
                            } label: {
                                Label(credential.favorite.value ? "Remove from favorites" : "Add to favorites",
                                      systemImage: credential.favorite.value ? "star.fill" : "star")
                            }
                        }
                        ToolbarItem {
                            Button(role: .destructive) {
                                showDeleteConfirmation = true
                            } label: {
                                Label("Delete login", systemImage: "trash")
                            }
                        }
                        ToolbarItem(placement: .primaryAction) {
                            Button("Edit") { isEditing = true }
                                .keyboardShortcut("e", modifiers: .command)
                        }
                    }
                    #endif
                    .sheet(isPresented: $isEditing) {
                        CredentialEditorView(model: model, existing: credential) { _ in }
                            .privacyCover()
                    }
                    .confirmationDialog("Delete “\(credential.displayTitle)”?",
                                        isPresented: $showDeleteConfirmation,
                                        titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { delete(credential) }
                    } message: {
                        Text("The login is also removed from your paired devices.")
                    }
                    .errorAlert($errorMessage)
            } else {
                ContentUnavailableView("Login deleted", systemImage: "trash")
            }
        }
        .onChange(of: id) {
            resetRevealedState()
        }
        .onChange(of: historyExpanded) { _, expanded in
            if !expanded {
                revealedHistory.removeAll()
            }
        }
        .onChange(of: model.session.vault == nil) { _, locked in
            if locked {
                resetRevealedState()
                isEditing = false
                showDeleteConfirmation = false
            }
        }
        .onDisappear {
            resetRevealedState()
        }
    }

    private func detailScroll(_ c: Credential) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.lg) {
                headerCard(c)

                if !c.username.value.isEmpty || !c.password.value.isEmpty {
                    credentialsCard(c)
                }

                if !c.totpSecret.value.isEmpty {
                    totpCard(c)
                }

                if !c.urls.value.isEmpty {
                    websitesCard(c)
                }

                if !c.customFields.value.isEmpty {
                    customFieldsCard(c)
                }

                if !c.tags.value.isEmpty {
                    tagsCard(c)
                }

                if !c.notes.value.isEmpty {
                    notesCard(c)
                }

                if !c.passwordHistory.isEmpty {
                    passwordHistoryCard(c)
                }

                HStack {
                    Text("Last updated \(c.lastModified.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.horizontal, VKSpace.xxs)
            }
            .padding(VKSpace.xl)
            .frame(maxWidth: VKLayout.detailMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Header

    private func headerCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(alignment: .center, spacing: VKSpace.md) {
                MonogramAvatar(title: c.displayTitle, seed: c.avatarSeed, size: .large)

                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(c.displayTitle)
                        .font(.title2.bold())
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let firstURL = c.urls.value.first, let target = openableURL(firstURL) {
                        Button {
                            model.session.noteActivity()
                            openURL(target)
                        } label: {
                            HStack(spacing: VKSpace.xxs) {
                                Image(systemName: "globe")
                                    .font(.caption)
                                Text(c.primaryHost ?? firstURL)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(accent.accentTextColor)
                            .padding(.horizontal, VKSpace.xs)
                            .padding(.vertical, VKSpace.xxs)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, -VKSpace.xs)
                        .help("Open \(firstURL)")
                    } else if !c.username.value.isEmpty {
                        Text(c.username.value)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .layoutPriority(1)
            }

            Divider()

            ViewThatFits(in: .horizontal) {
                actionBar(compact: false, c: c)
                actionBar(compact: true, c: c)
            }
        }
        .vkCard()
    }

    private func actionBar(compact: Bool, c: Credential) -> some View {
        HStack(spacing: VKSpace.xs) {
            if !c.username.value.isEmpty {
                CopyActionPill(title: compact ? "Username" : "Copy Username", systemImage: "person") {
                    model.copy(c.username.value)
                }
            }
            if !c.password.value.isEmpty {
                CopyActionPill(title: compact ? "Password" : "Copy Password", systemImage: "key") {
                    model.copy(c.password.value)
                }
            }

            Spacer(minLength: VKSpace.xs)

            #if os(macOS)
            HStack(spacing: VKSpace.xs) {
                Button {
                    toggleFavorite(c)
                } label: {
                    Label(c.favorite.value ? "Remove from favorites" : "Add to favorites",
                          systemImage: c.favorite.value ? "star.fill" : "star")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(c.favorite.value ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.bordered)
                .help(c.favorite.value ? "Remove from favorites" : "Add to favorites")

                Button("Edit", systemImage: "pencil") {
                    isEditing = true
                }
                .buttonStyle(.bordered)
                .keyboardShortcut("e", modifiers: .command)
                .help("Edit login (⌘E)")

                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label("Delete login", systemImage: "trash")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .help("Delete login")
            }
            .fixedSize()
            #endif
        }
    }

    // MARK: - Credentials Card

    private func credentialsCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Credentials", systemImage: "key.fill")

            VStack(alignment: .leading, spacing: 0) {
                if !c.username.value.isEmpty {
                    HStack(alignment: .center, spacing: VKSpace.sm) {
                        VStack(alignment: .leading, spacing: VKSpace.xxs) {
                            Text("Username")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(c.username.value)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: VKSpace.xs)
                        CopyFeedbackButton(label: "username") {
                            model.copy(c.username.value)
                        }
                    }
                    .padding(.vertical, VKSpace.sm)
                }

                if !c.username.value.isEmpty && !c.password.value.isEmpty {
                    Divider()
                }

                if !c.password.value.isEmpty {
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        HStack(alignment: .center, spacing: VKSpace.sm) {
                            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                                Text("Password")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                SecretText(value: c.password.value, revealed: revealPassword)
                            }
                            Spacer(minLength: VKSpace.xs)
                            Button {
                                revealPassword.toggle()
                                model.session.noteActivity()
                            } label: {
                                Label(revealPassword ? "Hide password" : "Show password",
                                      systemImage: revealPassword ? "eye.slash" : "eye")
                                    .labelStyle(.iconOnly)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                            .help(revealPassword ? "Hide password" : "Show password")

                            CopyFeedbackButton(label: "password") {
                                model.copy(c.password.value)
                            }
                        }

                        if revealPassword {
                            StrengthMeter(password: c.password.value)
                        }
                    }
                    .padding(.vertical, VKSpace.sm)
                }
            }
            .padding(.horizontal, VKSpace.md)
            .padding(.vertical, VKSpace.xxs)
            .vkCard(padding: 0)
        }
    }

    // MARK: - TOTP Card

    private func totpCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "One-Time Code", systemImage: "clock")

            Group {
                if let totp = c.totp {
                    TOTPCodeView(totp: totp) { model.copy($0) }
                } else {
                    Label("The saved secret is not a valid one-time code key. Edit the login to fix it.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            .vkCard()
        }
    }

    // MARK: - Websites Card

    private func websitesCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Websites", systemImage: "globe")

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(c.urls.value.enumerated()), id: \.offset) { index, url in
                    if index > 0 { Divider() }
                    HStack(spacing: VKSpace.sm) {
                        Image(systemName: "link")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let target = openableURL(url) {
                            Button(url) {
                                model.session.noteActivity()
                                openURL(target)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(accent.accentTextColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        } else {
                            Text(url)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: VKSpace.xs)
                        CopyFeedbackButton(label: "website") { model.copy(url) }
                    }
                    .padding(.vertical, VKSpace.xs)
                }
            }
            .padding(.horizontal, VKSpace.md)
            .padding(.vertical, VKSpace.xxs)
            .vkCard(padding: 0)
        }
    }

    // MARK: - Custom Fields Card

    private func customFieldsCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Custom Fields", systemImage: "list.bullet.rectangle")

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(c.customFields.value.enumerated()), id: \.offset) { index, field in
                    if index > 0 { Divider() }
                    let label = field.name.isEmpty ? "Field" : field.name
                    HStack(alignment: .center, spacing: VKSpace.sm) {
                        VStack(alignment: .leading, spacing: VKSpace.xxs) {
                            Text(label)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            if field.isSecret {
                                SecretText(value: field.value, revealed: revealedFields.contains(index))
                            } else {
                                Text(field.value).textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: VKSpace.xs)
                        if field.isSecret {
                            Button {
                                revealedFields.formSymmetricDifference([index])
                                model.session.noteActivity()
                            } label: {
                                Label(revealedFields.contains(index) ? "Hide \(label)" : "Show \(label)",
                                      systemImage: revealedFields.contains(index) ? "eye.slash" : "eye")
                                    .labelStyle(.iconOnly)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                            .help(revealedFields.contains(index) ? "Hide \(label)" : "Show \(label)")
                        }
                        CopyFeedbackButton(label: label) { model.copy(field.value) }
                    }
                    .padding(.vertical, VKSpace.sm)
                }
            }
            .padding(.horizontal, VKSpace.md)
            .padding(.vertical, VKSpace.xxs)
            .vkCard(padding: 0)
        }
    }

    // MARK: - Tags Card

    private func tagsCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Tags", systemImage: "tag")

            TagFlowLayout(spacing: VKSpace.xs) {
                ForEach(c.tags.value, id: \.self) { tag in
                    TagPill(text: tag)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard()
        }
    }

    // MARK: - Notes Card

    private func notesCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: "Notes", systemImage: "note.text")

            HStack(alignment: .top, spacing: VKSpace.sm) {
                Text(c.notes.value)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                CopyFeedbackButton(label: "notes") { model.copy(c.notes.value) }
            }
            .vkCard()
        }
    }

    // MARK: - Password History Card

    private func passwordHistoryCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                    historyExpanded.toggle()
                }
                model.session.noteActivity()
            } label: {
                HStack(spacing: VKSpace.xs) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Previous passwords (\(c.passwordHistory.count))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(historyExpanded ? 90 : 0))
                }
                .padding(.horizontal, VKSpace.md)
                .padding(.vertical, VKSpace.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .vkHoverFill(cornerRadius: VKRadius.md)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous passwords (\(c.passwordHistory.count))")

            if historyExpanded {
                Divider()
                    .padding(.horizontal, VKSpace.md)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(c.passwordHistory.enumerated()), id: \.element.stamp) { index, entry in
                        if index > 0 { Divider() }
                        HStack(alignment: .center, spacing: VKSpace.sm) {
                            VStack(alignment: .leading, spacing: VKSpace.xxs) {
                                SecretText(value: entry.password, revealed: revealedHistory.contains(entry.stamp))
                                Text("Set \(entry.stamp.date.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: VKSpace.xs)
                            Button {
                                revealedHistory.formSymmetricDifference([entry.stamp])
                                model.session.noteActivity()
                            } label: {
                                Label(revealedHistory.contains(entry.stamp) ? "Hide old password" : "Show old password",
                                      systemImage: revealedHistory.contains(entry.stamp) ? "eye.slash" : "eye")
                                    .labelStyle(.iconOnly)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                            .help(revealedHistory.contains(entry.stamp) ? "Hide old password" : "Show old password")

                            CopyFeedbackButton(label: "old password") { model.copy(entry.password) }
                        }
                        .padding(.vertical, VKSpace.sm)
                    }
                }
                .padding(.horizontal, VKSpace.md)
                .padding(.bottom, VKSpace.xxs)
            }
        }
        .vkCard(padding: 0)
    }

    // MARK: - Actions

    private func resetRevealedState() {
        revealPassword = false
        revealedFields.removeAll()
        revealedHistory.removeAll()
        historyExpanded = false
    }

    private func toggleFavorite(_ credential: Credential) {
        var draft = CredentialDraft(credential)
        draft.favorite.toggle()
        reportingErrors(to: $errorMessage) { try model.session.update(credential.id, to: draft) }
    }

    private func delete(_ credential: Credential) {
        reportingErrors(to: $errorMessage) {
            try model.session.delete(credential.id)
            onDeleted?()
        }
    }
}

// MARK: - Flow Layout for Tag Chips

private struct TagFlowLayout: Layout {
    var spacing: CGFloat = VKSpace.xs

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, max(x - spacing, 0)), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
