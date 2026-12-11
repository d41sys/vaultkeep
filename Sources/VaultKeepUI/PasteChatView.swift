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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let outcome = item.outcome {
                summary(outcome)
            } else {
                editor
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 14))
        .onChange(of: item.draft) { model.session.noteActivity() }
        .errorAlert($errorMessage)
    }

    @ViewBuilder
    private func summary(_ outcome: DraftItem.Outcome) -> some View {
        switch outcome {
        case .saved(let title):
            Label("Saved “\(title)”", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .updated(let title):
            Label("Updated “\(title)”", systemImage: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(.green)
        case .discarded:
            HStack {
                Label("Discarded", systemImage: "xmark.circle").foregroundStyle(.secondary)
                Spacer()
                Button("Undo") { item.outcome = nil }.buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        TextField("Title", text: $item.draft.title)
            .font(.headline)
        TextField("Username or email", text: $item.draft.username)
            .plainTextEntry()
        RevealableField(title: "Password", text: $item.draft.password)
        URLListEditor(urls: $item.draft.urls)
        TextField("One-time code secret", text: $item.draft.totpSecret)
            .plainTextEntry()
        if !item.draft.totpSecret.isEmpty, TOTP(item.draft.totpSecret) == nil {
            Label("Not a valid one-time code secret.", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        TextField("Notes", text: $item.draft.notes, axis: .vertical)
            .lineLimit(1...6)
        if !item.draft.customFields.isEmpty {
            Text("\(item.draft.customFields.count) more fields: \(item.draft.customFields.map(\.name).joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !item.draft.tags.isEmpty {
            Text("Tags: \(item.draft.tags.joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        let duplicates = duplicates
        if duplicates.isEmpty {
            HStack {
                Button("Save", action: saveNew)
                    .buttonStyle(.borderedProminent)
                Button("Discard") { item.outcome = .discarded }
            }
        } else {
            Label(duplicates.count == 1 ? "Already in your vault" : "\(duplicates.count) similar logins in your vault",
                  systemImage: "exclamationmark.triangle.fill")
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
            HStack {
                Button("Update existing") { update(duplicates) }
                    .buttonStyle(.borderedProminent)
                Button("Save as new", action: saveNew)
                Button("Discard") { item.outcome = .discarded }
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
    @FocusState private var inputFocused: Bool

    private static let bottomID = "bottom"

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        assistantBubble {
                            Text("Paste anything with login details: a message, a note, an export, “user / password” lines. I'll turn it into logins you can check and save. Everything stays on this device and this chat is forgotten when the vault locks.")
                        }
                        ForEach(conversation.entries) { entry in
                            entryView(entry)
                        }
                        if conversation.isParsing {
                            assistantBubble {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    Text("Reading…")
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id(Self.bottomID)
                    }
                    .padding()
                }
                .onChange(of: conversation.entries.count) {
                    withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                }
                .onChange(of: conversation.isParsing) {
                    withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                }
            }
            .safeAreaInset(edge: .bottom) { composer }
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
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in submit(strings.joined(separator: "\n")) }
            }
            .labelStyle(.iconOnly)
            .disabled(conversation.isParsing)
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
        }
        .padding()
        .background(.bar)
    }

    @ViewBuilder
    private func entryView(_ entry: PasteConversation.Entry) -> some View {
        switch entry.kind {
        case .pasted(let text):
            HStack {
                Spacer(minLength: 48)
                Text(text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .padding(12)
                    .foregroundStyle(.white)
                    .background(.tint, in: RoundedRectangle(cornerRadius: 16))
            }
        case .parsed(let items, let source):
            assistantBubble {
                VStack(alignment: .leading, spacing: 4) {
                    Text(items.count == 1 ? "I found one login. Check it, then save it."
                                          : "I found \(items.count) logins. Check each one, then save it.")
                    if source == .onDeviceModel {
                        Label("Read by Apple Intelligence on this device", systemImage: "sparkles")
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
                Text("I couldn't find a username, password or one-time code in that. Try labels like “username: …” and “password: …”, or one login per line as “user / password”.")
            }
        }
    }

    private func assistantBubble(@ViewBuilder _ content: () -> some View) -> some View {
        HStack {
            content()
                .padding(12)
                .background(.fill.secondary, in: RoundedRectangle(cornerRadius: 16))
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
