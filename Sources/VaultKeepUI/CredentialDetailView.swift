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

    private func detailScroll(_ c: Credential) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.lg) {
                headerCard(c)

                switch c.kind.value {
                case .login:
                    if !c.username.value.isEmpty || !c.password.value.isEmpty {
                        credentialsCard(c)
                    }
                case .secureNote:
                    if !c.notes.value.isEmpty {
                        MarkdownNoteCard(notes: c.notes.value, title: "Secure Note") {
                            model.copy(c.notes.value)
                        }
                    }
                case .wifi:
                    if let wifi = c.wifi.value {
                        WiFiDetailCard(
                            details: wifi,
                            password: c.password.value,
                            onActivity: { model.session.noteActivity() },
                            onCopy: { model.copy($0) }
                        )
                        if !wifi.ssid.isEmpty {
                            WiFiQRCard(
                                details: wifi,
                                password: c.password.value,
                                onActivity: { model.session.noteActivity() }
                            )
                        }
                    } else if !c.password.value.isEmpty {
                        credentialsCard(c)
                    }
                case .card:
                    if let card = c.card.value, !card.isEmpty {
                        CardDetailCard(
                            card: card,
                            onActivity: { model.session.noteActivity() },
                            onCopy: { model.copy($0) }
                        )
                    }
                case .identity:
                    if let identity = c.identity.value, !identity.isEmpty {
                        IdentityDetailCard(
                            identity: identity,
                            onActivity: { model.session.noteActivity() },
                            onCopy: { model.copy($0) }
                        )
                    }
                case .bankAccount:
                    if let bank = c.bankAccount.value, !bank.isEmpty {
                        BankAccountDetailCard(
                            bank: bank,
                            onActivity: { model.session.noteActivity() },
                            onCopy: { model.copy($0) }
                        )
                    }
                }

                if c.kind.value != .login && c.kind.value != .wifi && (!c.username.value.isEmpty || !c.password.value.isEmpty) {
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

                if c.kind.value != .secureNote && !c.notes.value.isEmpty {
                    MarkdownNoteCard(notes: c.notes.value) {
                        model.copy(c.notes.value)
                    }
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
                            .padding(.vertical, 3)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, -VKSpace.xs)
                        .help("Open \(firstURL)")
                    } else if let subtitle = c.rowSubtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    TagFlowLayout(spacing: VKSpace.xs) {
                        ItemKindPill(kind: c.kind.value)
                        if let expiresAt = c.expiresAt.value {
                            ExpiryBadgeView(expiresAt: expiresAt)
                        }
                    }
                    .padding(.top, VKSpace.xxs)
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
            switch c.kind.value {
            case .login:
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
            case .secureNote:
                if !c.notes.value.isEmpty {
                    CopyActionPill(title: compact ? "Note" : "Copy Note", systemImage: "doc.text") {
                        model.copy(c.notes.value)
                    }
                }
            case .wifi:
                if let ssid = c.wifi.value?.ssid, !ssid.isEmpty {
                    CopyActionPill(title: compact ? "SSID" : "Copy Network", systemImage: "wifi") {
                        model.copy(ssid)
                    }
                }
                if !c.password.value.isEmpty {
                    CopyActionPill(title: compact ? "Password" : "Copy Password", systemImage: "key") {
                        model.copy(c.password.value)
                    }
                }
            case .card:
                if let number = c.card.value?.number, !number.isEmpty {
                    CopyActionPill(title: compact ? "Number" : "Copy Number", systemImage: "creditcard") {
                        model.copy(number)
                    }
                }
                if let cvv = c.card.value?.cvv, !cvv.isEmpty {
                    CopyActionPill(title: compact ? "CVV" : "Copy CVV", systemImage: "lock") {
                        model.copy(cvv)
                    }
                }
            case .identity:
                if let email = c.identity.value?.email, !email.isEmpty {
                    CopyActionPill(title: compact ? "Email" : "Copy Email", systemImage: "envelope") {
                        model.copy(email)
                    }
                }
                if let doc = c.identity.value?.documentNumber, !doc.isEmpty {
                    CopyActionPill(title: compact ? "Document" : "Copy Document", systemImage: "person.text.rectangle") {
                        model.copy(doc)
                    }
                }
            case .bankAccount:
                if let account = c.bankAccount.value?.accountNumber, !account.isEmpty {
                    CopyActionPill(title: compact ? "Account" : "Copy Account", systemImage: "building.columns") {
                        model.copy(account)
                    }
                }
                if let iban = c.bankAccount.value?.iban, !iban.isEmpty {
                    CopyActionPill(title: compact ? "IBAN" : "Copy IBAN", systemImage: "number") {
                        model.copy(iban)
                    }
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
        VStack(alignment: .leading, spacing: 12) {
            VKSectionHeader(title: "Credentials", systemImage: "key.fill")

            VStack(alignment: .leading, spacing: 0) {
                if !c.username.value.isEmpty {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Username")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(c.username.value)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        CopyFeedbackButton(label: "username") {
                            model.copy(c.username.value)
                        }
                    }
                    .padding(.vertical, 10)
                }

                if !c.username.value.isEmpty && !c.password.value.isEmpty {
                    Divider()
                }

                if !c.password.value.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Password")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                SecretText(value: c.password.value, revealed: revealPassword)
                            }
                            Spacer(minLength: 8)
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
                    .padding(.vertical, 10)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .vkCard(padding: 0)
        }
    }

    // MARK: - TOTP Card

    private func totpCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: 10) {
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
        VStack(alignment: .leading, spacing: 10) {
            VKSectionHeader(title: "Websites", systemImage: "globe")

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(c.urls.value.enumerated()), id: \.offset) { index, url in
                    if index > 0 { Divider() }
                    HStack(spacing: 10) {
                        Image(systemName: "link")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let target = openableURL(url) {
                            Button(url) {
                                model.session.noteActivity()
                                openURL(target)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.tint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        } else {
                            Text(url)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        CopyFeedbackButton(label: "website") { model.copy(url) }
                    }
                    .padding(.vertical, 9)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .vkCard(padding: 0)
        }
    }

    // MARK: - Custom Fields Card

    private func customFieldsCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VKSectionHeader(title: "Custom Fields", systemImage: "list.bullet.rectangle")

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(c.customFields.value.enumerated()), id: \.offset) { index, field in
                    if index > 0 { Divider() }
                    let label = field.name.isEmpty ? "Field" : field.name
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(label)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            if field.isSecret {
                                SecretText(value: field.value, revealed: revealedFields.contains(index))
                            } else {
                                Text(field.value).textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: 8)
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
                    .padding(.vertical, 10)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .vkCard(padding: 0)
        }
    }

    // MARK: - Tags Card

    private func tagsCard(_ c: Credential) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VKSectionHeader(title: "Tags", systemImage: "tag")

            TagFlowLayout(spacing: 8) {
                ForEach(c.tags.value, id: \.self) { tag in
                    TagPill(text: tag)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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
                    .padding(.horizontal, 14)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(c.passwordHistory.enumerated()), id: \.element.stamp) { index, entry in
                        if index > 0 { Divider() }
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                SecretText(value: entry.password, revealed: revealedHistory.contains(entry.stamp))
                                Text("Set \(entry.stamp.date.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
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
                        .padding(.vertical, 10)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            }
        }
        .vkCard(padding: 0)
    }

    // MARK: - Actions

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
    var spacing: CGFloat = 8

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
