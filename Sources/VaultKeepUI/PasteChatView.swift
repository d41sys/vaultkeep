import SwiftUI
import VaultCore
import VaultPlatform

/// One parsed login awaiting the user's decision.
@MainActor
@Observable
final class DraftItem: Identifiable {
    enum Outcome: Equatable {
        case saved(String)
        case updated(String)
        case discarded
    }

    let id = UUID()
    var draft: CredentialDraft
    var outcome: Outcome?
    /// The duplicate to update; nil means the first one.
    var updateTarget: UUID?

    init(_ draft: CredentialDraft) {
        self.draft = draft
    }
}

/// Editable card for a parsed or imported login, flagging logins it would duplicate.
struct DraftCard: View {
    let model: AppModel
    @Bindable var item: DraftItem
    @State private var errorMessage: String?

    private var duplicates: [Credential] {
        _ = model.session.revision
        return model.session.vault?.duplicates(of: item.draft) ?? []
    }

    private var previewTitle: String {
        let t = item.draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        if let host = item.draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        return item.draft.username.isEmpty ? "Login" : item.draft.username
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            if let outcome = item.outcome {
                summary(outcome)
            } else {
                editor
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vkCard()
        .onChange(of: item.draft) { model.session.noteActivity() }
        .errorAlert($errorMessage)
    }

    @ViewBuilder
    private func summary(_ outcome: DraftItem.Outcome) -> some View {
        switch outcome {
        case .saved(let title):
            Label("Saved “\(title)”", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
        case .updated(let title):
            Label("Updated “\(title)”", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
        case .discarded:
            HStack {
                Label("Discarded", systemImage: "xmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Undo") { item.outcome = nil }
                    .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        HStack(spacing: VKSpace.sm) {
            MonogramAvatar(title: previewTitle, size: .medium)
            TextField("Title", text: $item.draft.title)
                .font(.headline)
                .textFieldStyle(.roundedBorder)
        }

        VStack(alignment: .leading, spacing: VKSpace.xs) {
            TextField("Username or email", text: $item.draft.username)
                .textFieldStyle(.roundedBorder)
                .plainTextEntry()
            RevealableField(title: "Password", text: $item.draft.password)
                .textFieldStyle(.roundedBorder)
            URLListEditor(urls: $item.draft.urls)
                .textFieldStyle(.roundedBorder)
            TextField("One-time code secret", text: $item.draft.totpSecret)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .plainTextEntry()
            if !item.draft.totpSecret.isEmpty, TOTP(item.draft.totpSecret) == nil {
                Label("Not a valid one-time code secret.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            TextField("Notes", text: $item.draft.notes, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
        }

        if !item.draft.customFields.isEmpty {
            Text("\(item.draft.customFields.count) more fields: \(item.draft.customFields.map(\.name).joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !item.draft.tags.isEmpty {
            HStack(spacing: VKSpace.xs) {
                ForEach(item.draft.tags, id: \.self) { TagPill(text: $0) }
            }
        }

        let duplicates = duplicates
        if duplicates.isEmpty {
            HStack(spacing: VKSpace.sm) {
                Button("Save", action: saveNew)
                    .buttonStyle(.borderedProminent)
                Button("Discard") { item.outcome = .discarded }
                    .buttonStyle(.bordered)
            }
            .padding(.top, VKSpace.xxs)
        } else {
            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Label(duplicates.count == 1 ? "Already in your vault" : "\(duplicates.count) similar logins in your vault",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                if duplicates.count > 1 {
                    Picker("Update", selection: Binding(
                        get: { item.updateTarget ?? duplicates[0].id },
                        set: { item.updateTarget = $0 })) {
                        ForEach(duplicates) { duplicate in
                            Text(label(for: duplicate)).tag(duplicate.id)
                        }
                    }
                } else {
                    Text(label(for: duplicates[0]))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: VKSpace.sm) {
                    Button("Update existing") { update(duplicates) }
                        .buttonStyle(.borderedProminent)
                    Button("Save as new", action: saveNew)
                        .buttonStyle(.bordered)
                    Button("Discard") { item.outcome = .discarded }
                        .buttonStyle(.bordered)
                }
            }
            .padding(VKSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.row))
            .overlay {
                RoundedRectangle(cornerRadius: VKRadius.row)
                    .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
            }
        }
    }

    private func label(for credential: Credential) -> String {
        credential.username.value.isEmpty ? credential.displayTitle
                                          : "\(credential.displayTitle) · \(credential.username.value)"
    }

    private func saveNew() {
        reportingErrors(to: $errorMessage) {
            let saved = try model.session.add(item.draft.cleaned())
            item.outcome = .saved(saved.displayTitle)
        }
    }

    private func update(_ duplicates: [Credential]) {
        let targetID = item.updateTarget.flatMap { id in duplicates.first { $0.id == id }?.id } ?? duplicates[0].id
        reportingErrors(to: $errorMessage) {
            guard let existing = model.credential(targetID) else { throw VaultError.unknownRecord(targetID) }
            try model.session.update(targetID, to: item.draft.cleaned().applied(to: existing))
            item.outcome = .updated(existing.displayTitle)
        }
    }
}

/// Saves every pending item that duplicates nothing.
struct SaveAllNewButton: View {
    let model: AppModel
    let items: [DraftItem]
    @State private var errorMessage: String?

    private var newItems: [DraftItem] {
        _ = model.session.revision
        guard let vault = model.session.vault else { return [] }
        return items.filter { $0.outcome == nil && vault.duplicates(of: $0.draft).isEmpty }
    }

    var body: some View {
        let pending = newItems
        if pending.count > 1 {
            Button("Save all \(pending.count) new logins") {
                reportingErrors(to: $errorMessage) {
                    for item in pending {
                        let saved = try model.session.add(item.draft.cleaned())
                        item.outcome = .saved(saved.displayTitle)
                    }
                }
            }
            .buttonStyle(.bordered)
            .errorAlert($errorMessage)
        }
    }
}

/// The paste conversation. Lives only in memory, in the view's state: it is gone when the vault locks.
@MainActor
@Observable
final class PasteConversation {
    struct Entry: Identifiable {
        enum Kind {
            case pasted(String)
            case parsed([DraftItem], SmartPasteParser.Source)
            case commandResult(VaultChatCommandResult)
            case nothingFound
        }

        let id = UUID()
        let kind: Kind
    }

    var entries: [Entry] = []
    var isParsing = false
}

struct PasteChatView: View {
    let model: AppModel
    @State private var conversation = PasteConversation()
    @State private var input = ""
    @Environment(\.vkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var inputFocused: Bool

    private static let bottomID = "bottom"
    private static let commandChipMinWidth: CGFloat = 152

    var body: some View {
        #if os(macOS)
        workspace
            .navigationTitle("Paste & Parse")
        #else
        NavigationStack {
            workspace
                .navigationTitle("Paste")
                .toolbar {
                    ToolbarItem {
                        Button {
                            conversation.entries.removeAll()
                        } label: {
                            Label("Clear conversation", systemImage: "trash")
                        }
                        .disabled(conversation.entries.isEmpty)
                    }
                }
        }
        #endif
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Paste & Parse")
                        .font(.title2.bold())
                    Text("Paste logins to parse, or run local commands like “find github” and “weak passwords”.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !conversation.entries.isEmpty {
                    Button {
                        conversation.entries.removeAll()
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Clear conversation")
                }
            }
            .padding(.horizontal, VKSpace.xl)
            .padding(.vertical, VKSpace.md)

            Divider()
            #endif

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: VKSpace.md) {
                        if conversation.entries.isEmpty {
                            welcomeCard
                        }
                        ForEach(conversation.entries) { entry in
                            entryView(entry)
                        }
                        if conversation.isParsing {
                            assistantBubble {
                                HStack(spacing: VKSpace.xs) {
                                    ProgressView().controlSize(.small)
                                    Text("Reading…")
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id(Self.bottomID)
                    }
                    .padding(VKSpace.xl)
                    .frame(maxWidth: VKLayout.workspaceMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: conversation.entries.count) {
                    withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
                .onChange(of: conversation.isParsing) {
                    withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
            }

            Divider()
            composer
        }
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked {
                conversation.entries.removeAll()
                input = ""
            }
        }
    }

    private var welcomeCard: some View {
        VStack(alignment: .leading, spacing: VKSpace.md) {
            HStack(spacing: VKSpace.sm) {
                Image(systemName: "text.bubble.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: VKSpace.xxl + VKSpace.xs, height: VKSpace.xxl + VKSpace.xs)
                    .background(accent.swatchColor.opacity(0.12), in: RoundedRectangle(cornerRadius: VKRadius.row))
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Paste login details or ask your vault")
                        .font(.headline)
                    Text("Everything runs on this device and clears as soon as the vault locks.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Text("LOCAL COMMANDS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                commandChips(VaultChatCommands.starterExamples)
            }

            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Text("EXAMPLE PASTE FORMAT")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Text("""
                GitHub — https://github.com
                username: alice@example.com
                password: correct-horse-battery-staple
                """)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .padding(VKSpace.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
            }
        }
        .vkCard()
    }

    private func commandChips(_ examples: [String]) -> some View {
        let columns = [GridItem(.adaptive(minimum: Self.commandChipMinWidth), spacing: VKSpace.xs)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: VKSpace.xs) {
            ForEach(examples, id: \.self) { example in
                Button {
                    submit(example)
                } label: {
                    HStack(spacing: VKSpace.xxs) {
                        Image(systemName: "terminal")
                            .font(.caption2)
                            .foregroundStyle(accent.accentTextColor)
                        Text(example)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, VKSpace.sm)
                    .padding(.vertical, VKSpace.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.hairline, lineWidth: 1)
                    }
                    .vkHoverFill(cornerRadius: VKRadius.sm)
                }
                .buttonStyle(.plain)
                .disabled(conversation.isParsing)
                .help("Run “\(example)”")
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: VKSpace.sm) {
            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in submit(strings.joined(separator: "\n")) }
            }
            .labelStyle(.iconOnly)
            .disabled(conversation.isParsing)
            .help("Paste from clipboard")

            TextField("Paste login details or type a command (e.g. /help)…", text: $input, axis: .vertical)
                .lineLimit(1...8)
                .textFieldStyle(.roundedBorder)
                .plainTextEntry()
                .focused($inputFocused)
                .onChange(of: input) { model.session.noteActivity() }
                .onSubmit { submit(input) }

            Button {
                submit(input)
            } label: {
                Label("Run command or parse logins", systemImage: "arrow.up.circle.fill")
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || conversation.isParsing)
            .accessibilityLabel("Run command or parse logins")
            .help("Run command or parse pasted text (⌘↩)")
        }
        .padding(.horizontal, VKSpace.lg)
        .padding(.vertical, VKSpace.sm)
        .frame(maxWidth: VKLayout.workspaceMaxWidth)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder
    private func entryView(_ entry: PasteConversation.Entry) -> some View {
        switch entry.kind {
        case .pasted(let text):
            HStack {
                Spacer(minLength: VKSpace.xxl + VKSpace.md)
                Text(text)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .padding(VKSpace.sm)
                    .foregroundStyle(accent.onAccentColor)
                    .background(accent.swatchColor, in: RoundedRectangle(cornerRadius: VKRadius.md))
            }
        case .parsed(let items, let source):
            assistantBubble {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(items.count == 1 ? "Found 1 login. Review the details below, then save."
                                          : "Found \(items.count) logins. Review each one, then save.")
                        .font(.callout.weight(.medium))
                    if source == .onDeviceModel {
                        Label("Parsed by Apple Intelligence on this device", systemImage: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            SaveAllNewButton(model: model, items: items)
            ForEach(items) { item in
                DraftCard(model: model, item: item)
            }
        case .commandResult(let result):
            commandResultView(result)
        case .nothingFound:
            assistantBubble {
                Text("Couldn't find a username, password or one-time code in that text. Try labels like “username: …” and “password: …”, one login per line as “user / password”, or type /help for local vault commands.")
                    .font(.callout)
            }
        }
    }

    @ViewBuilder
    private func commandResultView(_ result: VaultChatCommandResult) -> some View {
        switch result {
        case .credentials(let headline, let items, let emptyHint):
            let resolved = items.compactMap { model.credential($0) }
            assistantBubble {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(headline)
                        .font(.callout.weight(.medium))
                    if resolved.isEmpty {
                        Text(items.isEmpty ? emptyHint : "Matching logins are no longer in your vault.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !resolved.isEmpty {
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    ForEach(Array(resolved.enumerated()), id: \.element.id) { index, credential in
                        if index > 0 { Divider() }
                        CommandCredentialRow(model: model, credential: credential, emphasizeTOTP: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            }

        case .totpMatches(let headline, let items, let emptyHint):
            let resolved = items.compactMap { model.credential($0) }.filter { $0.totp != nil }
            assistantBubble {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(headline)
                        .font(.callout.weight(.medium))
                    if resolved.isEmpty {
                        Text(items.isEmpty ? emptyHint : "Matching one-time codes are no longer available.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !resolved.isEmpty {
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    ForEach(Array(resolved.enumerated()), id: \.element.id) { index, credential in
                        if index > 0 { Divider() }
                        CommandCredentialRow(model: model, credential: credential, emphasizeTOTP: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            }

        case .reusedGroups(let headline, let groups):
            let resolvedGroups: [(number: Int, id: String, credentials: [Credential])] = groups.enumerated().compactMap { index, group in
                let live = group.credentialIDs.compactMap { model.credential($0) }
                guard !live.isEmpty else { return nil }
                return (index + 1, group.id, live)
            }
            assistantBubble {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(headline)
                        .font(.callout.weight(.medium))
                    if resolvedGroups.isEmpty {
                        Text("Every saved login currently uses a unique password.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(resolvedGroups, id: \.id) { group in
                VStack(alignment: .leading, spacing: VKSpace.sm) {
                    HStack(spacing: VKSpace.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(accent.accentTextColor)
                        Text("Group \(group.number) · \(group.credentials.count) \(group.credentials.count == 1 ? "account" : "accounts")")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, VKSpace.sm)
                    .padding(.vertical, VKSpace.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VKSurface.warningFill, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                    .overlay {
                        RoundedRectangle(cornerRadius: VKRadius.sm)
                            .strokeBorder(VKSurface.warningBorder, lineWidth: 1)
                    }

                    ForEach(Array(group.credentials.enumerated()), id: \.element.id) { index, credential in
                        if index > 0 { Divider() }
                        CommandCredentialRow(model: model, credential: credential, emphasizeTOTP: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vkCard()
            }

        case .generated(let secret, let detail):
            assistantBubble {
                Text("Generated locally on this device.")
                    .font(.callout.weight(.medium))
            }
            GeneratedSecretCard(model: model, secret: secret, detail: detail)

        case .help(let examples):
            assistantBubble {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text("Local vault commands")
                        .font(.callout.weight(.medium))
                    Text("Select any command below or type it into the box. Pasted logins still parse automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: VKSpace.sm) {
                VKSectionHeader(title: "Available commands", systemImage: "terminal")
                commandChips(examples)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .vkCard()
        }
    }

    private func assistantBubble(@ViewBuilder _ content: () -> some View) -> some View {
        HStack {
            content()
                .padding(.horizontal, VKSpace.md)
                .padding(.vertical, VKSpace.sm)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.md)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }
            Spacer(minLength: VKSpace.xxl + VKSpace.md)
        }
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !conversation.isParsing else { return }
        model.session.noteActivity()
        input = ""
        conversation.entries.append(.init(kind: .pasted(trimmed)))

        if let command = VaultChatCommands.parse(trimmed) {
            let result = VaultChatCommands.execute(command, credentials: model.credentials)
            conversation.entries.append(.init(kind: .commandResult(result)))
            return
        }

        conversation.isParsing = true
        let conversation = conversation
        Task {
            let result = await SmartPasteParser.parse(trimmed)
            conversation.isParsing = false
            conversation.entries.append(.init(kind: result.drafts.isEmpty
                ? .nothingFound
                : .parsed(result.drafts.map(DraftItem.init), result.source)))
        }
    }
}

/// Interactive credential row rendered for local command results. Never displays passwords in cleartext.
private struct CommandCredentialRow: View {
    let model: AppModel
    let credential: Credential
    let emphasizeTOTP: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            HStack(alignment: .center, spacing: VKSpace.sm) {
                MonogramAvatar(title: credential.displayTitle, seed: credential.avatarSeed, size: .medium)

                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(credential.displayTitle)
                        .font(.headline)
                        .lineLimit(1)
                    if !credential.username.value.isEmpty {
                        Text(credential.username.value)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if let host = credential.primaryHost {
                        Text(host)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: VKSpace.xs) {
                    if !credential.username.value.isEmpty {
                        HStack(spacing: VKSpace.xxs) {
                            Text("User")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            CopyFeedbackButton(label: "username") {
                                model.copy(credential.username.value)
                            }
                        }
                    }
                    if !credential.password.value.isEmpty {
                        HStack(spacing: VKSpace.xxs) {
                            Text("Password")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            CopyFeedbackButton(label: "password") {
                                model.copy(credential.password.value)
                            }
                        }
                    }
                }
                .fixedSize()
            }

            if let totp = credential.totp {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    if emphasizeTOTP {
                        Text("ONE-TIME CODE")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    TOTPCodeView(totp: totp) { code in
                        model.copy(code)
                    }
                }
                .padding(VKSpace.sm)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
            }
        }
    }
}

/// Generated password or passphrase card, masked by default with reveal toggle and copy action.
private struct GeneratedSecretCard: View {
    let model: AppModel
    let secret: String
    let detail: String

    @State private var revealed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: VKSpace.sm) {
            VKSectionHeader(title: detail, systemImage: "key.fill")

            HStack(alignment: .center, spacing: VKSpace.xs) {
                SecretText(value: secret, revealed: revealed)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    withAnimation(VKMotion.quick(reduceMotion: reduceMotion)) {
                        revealed.toggle()
                    }
                    model.session.noteActivity()
                } label: {
                    Label(revealed ? "Hide generated secret" : "Reveal generated secret",
                          systemImage: revealed ? "eye.slash" : "eye")
                        .labelStyle(.iconOnly)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: VKLayout.macControlHitArea, height: VKLayout.macControlHitArea)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .vkHoverFill(cornerRadius: VKRadius.xs)
                .help(revealed ? "Hide generated secret" : "Reveal generated secret")
                .accessibilityLabel(revealed ? "Hide generated secret" : "Reveal generated secret")

                CopyFeedbackButton(label: "generated secret") {
                    model.copy(secret)
                }
            }
            .padding(VKSpace.sm)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))

            StrengthMeter(password: secret)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .vkCard()
    }
}
