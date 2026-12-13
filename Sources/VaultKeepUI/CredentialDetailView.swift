import SwiftUI
import VaultCore
import VaultPlatform

struct CredentialDetailView: View {
    let model: AppModel
    let id: UUID
    var onDeleted: (() -> Void)?
    var onBurned: ((String, String) -> Void)?

    private enum BurnRequest: Equatable {
        case revealPassword
        case copyPassword
        case revealTOTP
        case copyTOTP
        case revealCustomField(index: Int, label: String, value: String)
        case copyCustomField(label: String, value: String)
        case revealNotes
        case copyNotes

        var isCopy: Bool {
            switch self {
            case .copyPassword, .copyTOTP, .copyCustomField, .copyNotes: true
            case .revealPassword, .revealTOTP, .revealCustomField, .revealNotes: false
            }
        }

        var fieldLabel: String {
            switch self {
            case .revealPassword, .copyPassword: "Password"
            case .revealTOTP, .copyTOTP: "One-Time Code"
            case .revealCustomField(_, let label, _), .copyCustomField(let label, _): label
            case .revealNotes, .copyNotes: "Notes"
            }
        }

        var alertTitle: String {
            isCopy ? "Copy & Burn Secret?" : "Reveal & Burn Secret?"
        }
    }

    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.vkAccent) private var accent
    @State private var revealPassword = false
    @State private var revealTOTP = false
    @State private var revealNotes = false
    @State private var revealedFields: Set<Int> = []
    @State private var revealedHistory: Set<Stamp> = []
    @State private var historyExpanded = false
    @State private var isEditing = false
    @State private var showDeleteConfirmation = false
    @State private var showPurgeConfirmation = false
    @State private var pendingBurn: BurnRequest?
    @State private var errorMessage: String?

    var body: some View {
        if let credential = model.credential(id) {
            let remainingViews = SelfDestructPolicy.read(from: credential)?.remainingReveals ?? 1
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
                .confirmationDialog("Purge “\(credential.displayTitle)”?",
                                    isPresented: $showPurgeConfirmation,
                                    titleVisibility: .visible) {
                    Button("Purge Now", role: .destructive) { delete(credential) }
                } message: {
                    Text("This permanently deletes and wipes the expired login across all paired devices.")
                }
                .alert(pendingBurn?.alertTitle ?? "Reveal & Burn Secret?",
                       isPresented: Binding(get: { pendingBurn != nil }, set: { if !$0 { pendingBurn = nil } }),
                       presenting: pendingBurn) { request in
                    Button(burnConfirmLabel(for: request, remaining: remainingViews), role: .destructive) {
                        executeBurn(request, for: credential)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text(burnConfirmMessage(title: credential.displayTitle, remaining: remainingViews))
                }
                .onChange(of: id) { clearLocalSecrets() }
                .onChange(of: model.session.vault == nil) { _, isLocked in
                    if isLocked { clearLocalSecrets() }
                }
                .onDisappear { clearLocalSecrets() }
                .errorAlert($errorMessage)
        } else {
            ContentUnavailableView("Login deleted", systemImage: "trash")
        }
    }

    private func detailScroll(_ c: Credential) -> some View {
        let policy = SelfDestructPolicy.read(from: c)
        let isBurnAfterRead = policy?.remainingReveals != nil
        let visibleFields = SelfDestructPolicy.visibleCustomFields(in: c.customFields.value)

        return ScrollView {
            VStack(alignment: .leading, spacing: VKSpace.lg) {
                headerCard(c, isBurnAfterRead: isBurnAfterRead)

                if let policy {
                    SelfDestructDetailBanner(
                        policy: policy,
                        onPurgeNow: { showPurgeConfirmation = true }
                    )
                }

                if !c.username.value.isEmpty || !c.password.value.isEmpty {
                    credentialsCard(c, isBurnAfterRead: isBurnAfterRead)
                }

                if !c.totpSecret.value.isEmpty {
                    totpCard(c, isBurnAfterRead: isBurnAfterRead)
                }

                if !c.urls.value.isEmpty {
                    websitesCard(c)
                }

                if !visibleFields.isEmpty {
                    customFieldsCard(c, fields: visibleFields, isBurnAfterRead: isBurnAfterRead)
                }

                if !c.tags.value.isEmpty {
                    tagsCard(c)
                }

                if !c.notes.value.isEmpty {
                    notesCard(c, isBurnAfterRead: isBurnAfterRead)
                }

                if !c.passwordHistory.isEmpty {
                    passwordHistoryCard(c, isBurnAfterRead: isBurnAfterRead)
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

    private func headerCard(_ c: Credential, isBurnAfterRead: Bool) -> some View {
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
                actionBar(compact: false, c: c, isBurnAfterRead: isBurnAfterRead)
                actionBar(compact: true, c: c, isBurnAfterRead: isBurnAfterRead)
            }
        }
        .vkCard()
    }

    private func actionBar(compact: Bool, c: Credential, isBurnAfterRead: Bool) -> some View {
        HStack(spacing: VKSpace.xs) {
            if !c.username.value.isEmpty {
                CopyActionPill(title: compact ? "Username" : "Copy Username", systemImage: "person") {
                    model.copy(c.username.value)
                }
            }
            if !c.password.value.isEmpty {
                if isBurnAfterRead {
                    Button {
                        pendingBurn = .copyPassword
                    } label: {
                        Label(compact ? "Burn Copy" : "Copy & Burn Password", systemImage: "flame")
                            .font(.callout.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Copy password and consume a view")
                } else {
                    CopyActionPill(title: compact ? "Password" : "Copy Password", systemImage: "key") {
                        model.copy(c.password.value)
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

    private func credentialsCard(_ c: Credential, isBurnAfterRead: Bool) -> some View {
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
                                if isBurnAfterRead && !revealPassword {
                                    pendingBurn = .revealPassword
                                } else {
                                    revealPassword.toggle()
                                    model.session.noteActivity()
                                }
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
                            .help(revealPassword ? "Hide password" : (isBurnAfterRead ? "Reveal & burn password" : "Show password"))

                            if isBurnAfterRead {
                                Button {
                                    pendingBurn = .copyPassword
                                } label: {
                                    Label("Copy & burn password", systemImage: "document.on.document")
                                        .labelStyle(.iconOnly)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .vkHoverFill(cornerRadius: VKRadius.xs)
                                .help("Copy & burn password")
                            } else {
                                CopyFeedbackButton(label: "password") {
                                    model.copy(c.password.value)
                                }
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

    private func totpCard(_ c: Credential, isBurnAfterRead: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VKSectionHeader(title: "One-Time Code", systemImage: "clock")

            Group {
                if let totp = c.totp {
                    if isBurnAfterRead && !revealTOTP {
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            HStack(spacing: VKSpace.sm) {
                                Text("••• •••")
                                    .font(.system(size: 24, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: VKSpace.xs)
                                Image(systemName: "flame")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Text("Hidden — burn-after-read one-time code")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: VKSpace.xs) {
                                Button("Reveal & Burn Code", systemImage: "eye") {
                                    pendingBurn = .revealTOTP
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button("Copy & Burn Code", systemImage: "document.on.document") {
                                    pendingBurn = .copyTOTP
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    } else if isBurnAfterRead {
                        VStack(alignment: .leading, spacing: VKSpace.xs) {
                            TOTPCodeView(totp: totp)
                            HStack(spacing: VKSpace.xs) {
                                Button("Hide Code", systemImage: "eye.slash") {
                                    revealTOTP = false
                                    model.session.noteActivity()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button("Copy & Burn Code", systemImage: "document.on.document") {
                                    pendingBurn = .copyTOTP
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    } else {
                        TOTPCodeView(totp: totp) { model.copy($0) }
                    }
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

    private func customFieldsCard(_ c: Credential, fields: [CustomField], isBurnAfterRead: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VKSectionHeader(title: "Custom Fields", systemImage: "list.bullet.rectangle")

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(fields.enumerated()), id: \.offset) { index, field in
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
                                if isBurnAfterRead && !revealedFields.contains(index) {
                                    pendingBurn = .revealCustomField(index: index, label: label, value: field.value)
                                } else {
                                    revealedFields.formSymmetricDifference([index])
                                    model.session.noteActivity()
                                }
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
                            .help(revealedFields.contains(index) ? "Hide \(label)" : (isBurnAfterRead ? "Reveal & burn \(label)" : "Show \(label)"))
                        }
                        if field.isSecret && isBurnAfterRead {
                            Button {
                                pendingBurn = .copyCustomField(label: label, value: field.value)
                            } label: {
                                Label("Copy & burn \(label)", systemImage: "document.on.document")
                                    .labelStyle(.iconOnly)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .vkHoverFill(cornerRadius: VKRadius.xs)
                            .help("Copy & burn \(label)")
                        } else {
                            CopyFeedbackButton(label: label) { model.copy(field.value) }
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

    // MARK: - Notes Card

    private func notesCard(_ c: Credential, isBurnAfterRead: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VKSectionHeader(title: "Notes", systemImage: "note.text")

            if isBurnAfterRead && !revealNotes {
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    Label("Hidden — burn-after-read note", systemImage: "flame")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack(spacing: VKSpace.xs) {
                        Button("Reveal & Burn Note", systemImage: "eye") {
                            pendingBurn = .revealNotes
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("Copy & Burn Note", systemImage: "document.on.document") {
                            pendingBurn = .copyNotes
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            } else if isBurnAfterRead {
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    Text(c.notes.value)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: VKSpace.xs) {
                        Button("Hide Note", systemImage: "eye.slash") {
                            revealNotes = false
                            model.session.noteActivity()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("Copy & Burn Note", systemImage: "document.on.document") {
                            pendingBurn = .copyNotes
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .vkCard()
            } else {
                HStack(alignment: .top, spacing: 10) {
                    Text(c.notes.value)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    CopyFeedbackButton(label: "notes") { model.copy(c.notes.value) }
                }
                .vkCard()
            }
        }
    }

    // MARK: - Password History Card

    @ViewBuilder
    private func passwordHistoryCard(_ c: Credential, isBurnAfterRead: Bool) -> some View {
        if isBurnAfterRead {
            Label("Password history is hidden for burn-after-read logins.", systemImage: "clock.arrow.circlepath")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
        } else {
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
    }

    // MARK: - Actions

    private func burnConfirmLabel(for request: BurnRequest, remaining: Int) -> String {
        if remaining <= 1 {
            return request.isCopy ? "Copy & Permanently Wipe" : "Reveal & Permanently Wipe"
        }
        let left = remaining - 1
        return request.isCopy ? "Copy Secret (\(left) Left)" : "Reveal Secret (\(left) Left)"
    }

    private func burnConfirmMessage(title: String, remaining: Int) -> String {
        if remaining <= 1 {
            return "This is the final view for “\(title)”. Continuing will permanently delete and wipe this login across all synced devices."
        }
        let left = remaining - 1
        return "This login has \(remaining) views remaining. Continuing will consume 1 view (\(left) \(left == 1 ? "view" : "views") left afterward)."
    }

    private func executeBurn(_ request: BurnRequest, for credential: Credential) {
        let secret: String
        switch request {
        case .revealPassword, .copyPassword:
            secret = credential.password.value
        case .revealTOTP, .copyTOTP:
            guard let totp = credential.totp else {
                errorMessage = "The saved secret is not a valid one-time code key."
                return
            }
            secret = totp.code()
        case .revealCustomField(_, _, let value), .copyCustomField(_, let value):
            secret = value
        case .revealNotes, .copyNotes:
            secret = credential.notes.value
        }

        reportingErrors(to: $errorMessage) {
            guard let vault = model.session.vault else { throw VaultSession.SessionError.locked }
            let outcome = try SelfDestructEvaluator.consumeReveal(for: credential.id, in: vault)
            model.session.noteActivity()
            try model.session.save()

            if request.isCopy {
                model.copy(secret)
            }

            switch outcome {
            case .decremented:
                switch request {
                case .revealPassword:
                    revealPassword = true
                case .revealTOTP:
                    revealTOTP = true
                case .revealCustomField(let index, _, _):
                    revealedFields.insert(index)
                case .revealNotes:
                    revealNotes = true
                case .copyPassword, .copyTOTP, .copyCustomField, .copyNotes:
                    break
                }
            case .burned:
                clearLocalSecrets()
                onBurned?("\(credential.displayTitle) — \(request.fieldLabel)", secret)
            }
        }
    }

    private func clearLocalSecrets() {
        revealPassword = false
        revealTOTP = false
        revealNotes = false
        revealedFields.removeAll()
        revealedHistory.removeAll()
        pendingBurn = nil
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
