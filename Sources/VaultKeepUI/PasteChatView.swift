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
    /// Identifies the run of failed saves this login was added in.
    private var failingSince: Date?

    init(_ draft: CredentialDraft) {
        self.draft = draft
    }

    /// Call right after adding or updating the login in the vault.
    func settle(_ outcome: Outcome, in session: VaultSession) {
        self.outcome = outcome
        failingSince = session.failedSave?.since
    }

    func isUnsaved(in session: VaultSession) -> Bool {
        failingSince != nil && failingSince == session.failedSave?.since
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
        VStack(alignment: .leading, spacing: 12) {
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
        case .saved(let title) where item.isUnsaved(in: model.session),
             .updated(let title) where item.isUnsaved(in: model.session):
            Label("“\(title)” is not saved yet", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.orange)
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
        HStack(spacing: 10) {
            MonogramAvatar(title: previewTitle, size: .medium)
            TextField("Title", text: $item.draft.title)
                .font(.headline)
                .textFieldStyle(.roundedBorder)
        }

        VStack(alignment: .leading, spacing: 8) {
            TextField("Username or email", text: $item.draft.username)
                .textFieldStyle(.roundedBorder)
                .plainTextEntry()
            RevealableField(title: "Password", text: $item.draft.password) { model.copy($0) }
                .textFieldStyle(.roundedBorder)
            URLListEditor(urls: $item.draft.urls)
                .textFieldStyle(.roundedBorder)
            SecretTextField(title: "One-time code secret", text: $item.draft.totpSecret) { model.copy($0) }
            if !item.draft.totpSecret.isEmpty, TOTP(item.draft.totpSecret) == nil {
                UnusableSecretLabel()
                    .font(.caption)
            }
            TextField("Notes", text: $item.draft.notes, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
        }

        if !item.draft.customFields.isEmpty {
            Text("\(item.draft.customFields.count) more \(item.draft.customFields.count == 1 ? "field" : "fields"): \(item.draft.customFields.map(\.name).joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !item.draft.tags.isEmpty {
            HStack(spacing: 6) {
                ForEach(item.draft.tags, id: \.self) { TagPill(text: $0) }
            }
        }

        let duplicates = duplicates
        if duplicates.isEmpty {
            HStack(spacing: 10) {
                Button("Save", action: saveNew)
                    .buttonStyle(.borderedProminent)
                Button("Discard") { item.outcome = .discarded }
                    .buttonStyle(.bordered)
            }
            .padding(.top, 2)
        } else {
            VStack(alignment: .leading, spacing: 8) {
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
                HStack(spacing: 10) {
                    Button("Update existing") { update(duplicates) }
                        .buttonStyle(.borderedProminent)
                    Button("Save as new", action: saveNew)
                        .buttonStyle(.bordered)
                    Button("Discard") { item.outcome = .discarded }
                        .buttonStyle(.bordered)
                }
            }
            .vkWarningSurface()
        }
    }

    private func label(for credential: Credential) -> String {
        credential.username.value.isEmpty ? credential.displayTitle
                                          : "\(credential.displayTitle) · \(credential.username.value)"
    }

    private func saveNew() {
        reportingErrors(to: $errorMessage) {
            let saved = try model.session.add(item.draft.cleaned())
            item.settle(.saved(saved.displayTitle), in: model.session)
        }
    }

    private func update(_ duplicates: [Credential]) {
        let targetID = item.updateTarget.flatMap { id in duplicates.first { $0.id == id }?.id } ?? duplicates[0].id
        reportingErrors(to: $errorMessage) {
            guard let existing = model.credential(targetID) else { throw VaultError.unknownRecord(targetID) }
            let cleaned = try item.draft.cleaned(savedSecret: existing.totpSecret.value)
            try model.session.update(targetID, to: cleaned.applied(to: existing))
            item.settle(.updated(existing.displayTitle), in: model.session)
        }
    }
}

/// Saves every pending item that can be saved and duplicates nothing. The others keep their own card and message.
struct SaveAllNewButton: View {
    let model: AppModel
    let items: [DraftItem]
    @State private var errorMessage: String?

    private var newItems: [DraftItem] {
        _ = model.session.revision
        guard let vault = model.session.vault else { return [] }
        return items.filter {
            $0.outcome == nil && (try? $0.draft.cleaned()) != nil && vault.duplicates(of: $0.draft).isEmpty
        }
    }

    var body: some View {
        let pending = newItems
        if pending.count > 1 {
            Button("Save all \(pending.count) new logins") {
                reportingErrors(to: $errorMessage) {
                    for item in pending {
                        let saved = try model.session.add(item.draft.cleaned())
                        item.settle(.saved(saved.displayTitle), in: model.session)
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
    @FocusState private var inputFocused: Bool

    private static let bottomID = "bottom"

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
                VStack(alignment: .leading, spacing: 2) {
                    Text("Paste & Parse")
                        .font(.title2.bold())
                    Text("Turn messy notes, messages, or exports into vault logins locally on your Mac.")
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
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider()
            #endif

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if conversation.entries.isEmpty {
                            welcomeCard
                        }
                        ForEach(conversation.entries) { entry in
                            entryView(entry)
                        }
                        if conversation.isParsing {
                            assistantBubble {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Reading…")
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id(Self.bottomID)
                    }
                    .padding(24)
                    .frame(maxWidth: 740, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: conversation.entries.count) {
                    withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                }
                .onChange(of: conversation.isParsing) {
                    withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                }
            }

            Divider()
            composer
        }
    }

    private var welcomeCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "text.bubble.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: VKRadius.row))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Paste anything with login details")
                        .font(.headline)
                    Text("Everything is parsed on this device and forgotten as soon as the vault locks.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("EXAMPLE FORMATS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Text("""
                GitHub — https://github.com
                username: alice@example.com
                password: correct-horse-battery-staple
                """)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .padding(VKSpace.sm - 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
            }
        }
        .vkCard()
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in submit(strings.joined(separator: "\n")) }
            }
            .labelStyle(.iconOnly)
            .disabled(conversation.isParsing)
            .help("Paste from clipboard")

            TextField("Paste login details…", text: $input, axis: .vertical)
                .lineLimit(1...8)
                .textFieldStyle(.roundedBorder)
                .plainTextEntry()
                .focused($inputFocused)
                .onChange(of: input) { model.session.noteActivity() }
                .onSubmit { submit(input) }

            Button {
                submit(input)
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || conversation.isParsing)
            .accessibilityLabel("Read logins")
            .help("Parse pasted text (⌘↩)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: 740)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder
    private func entryView(_ entry: PasteConversation.Entry) -> some View {
        switch entry.kind {
        case .pasted(let text):
            HStack {
                Spacer(minLength: 48)
                // Not selectable: it usually holds a password. See `SecretText`.
                Text(text)
                    .font(.callout.monospaced())
                    .padding(VKSpace.sm)
                    .foregroundStyle(accent.onAccentColor)
                    .background(accent.swatchColor, in: RoundedRectangle(cornerRadius: VKRadius.md))
            }
        case .parsed(let items, let source):
            assistantBubble {
                VStack(alignment: .leading, spacing: 4) {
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
        case .nothingFound:
            assistantBubble {
                Text("Couldn't find a username, password or one-time code in that text. Try labels like “username: …” and “password: …”, or one login per line as “user / password”.")
                    .font(.callout)
            }
        }
    }

    private func assistantBubble(@ViewBuilder _ content: () -> some View) -> some View {
        HStack {
            content()
                .padding(.horizontal, VKSpace.md - 2)
                .padding(.vertical, VKSpace.sm - 2)
                .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))
                .overlay {
                    RoundedRectangle(cornerRadius: VKRadius.md)
                        .strokeBorder(VKSurface.hairline, lineWidth: 1)
                }
            Spacer(minLength: 48)
        }
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !conversation.isParsing else { return }
        model.session.noteActivity()
        input = ""
        conversation.entries.append(.init(kind: .pasted(trimmed)))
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
