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
    /// While "Save all" saves it.
    var isSaving = false
    /// Identifies the run of failed saves this login was added in.
    private var failingSince: Date?

    /// What version 0.1 made of this secure note or card, if it is from a file it could read.
    private let asLogin: CredentialDraft?

    init(_ draft: CredentialDraft, asLogin: CredentialDraft? = nil) {
        self.draft = draft
        self.asLogin = asLogin
    }

    /// The logins that version 0.1 made of this item. They have all it came with, so there is nothing to update.
    func oldLogins(in vault: UnlockedVault) -> [Credential] { asLogin.map(vault.logins(madeOf:)) ?? [] }

    /// Call right after adding or updating the login in the vault.
    func settle(_ outcome: Outcome, in session: VaultSession) {
        self.outcome = outcome
        failingSince = session.failedSave?.since
    }

    func isUnsaved(in session: VaultSession) -> Bool {
        failingSince != nil && failingSince == session.failedSave?.since
    }

    func text(of outcome: Outcome, in session: VaultSession) -> String {
        switch outcome {
        case .saved(let title) where isUnsaved(in: session), .updated(let title) where isUnsaved(in: session):
            "“\(title)” is not saved yet"
        case .saved(let title): "Saved “\(title)”"
        case .updated(let title): "Updated “\(title)”"
        case .discarded: "Discarded"
        }
    }
}

/// Editable card for a parsed or imported login, flagging logins it would duplicate.
struct DraftCard: View {
    let model: AppModel
    @Bindable var item: DraftItem
    @State private var errorMessage: String?

    private var duplicates: [Credential] {
        _ = model.session.revision
        guard let vault = model.session.vault else { return [] }
        let same = vault.duplicates(ofPasted: item.draft)
        return same.isEmpty ? item.oldLogins(in: vault) : same
    }

    private var previewTitle: String {
        let t = item.draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        if let host = item.draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        if !item.draft.username.isEmpty { return item.draft.username }
        return switch item.draft.kind {
        case .login: "Login"
        case .card: "Card"
        case .note: CredentialDraft.untitledNote
        }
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
        #if os(iOS)
        // On the Mac `vkField` draws the fields.
        .textFieldStyle(.roundedBorder)
        #endif
        .vkCard()
        .onChange(of: item.draft) { model.session.noteActivity() }
        // The user said it of the secret that was there.
        .onChange(of: item.draft.totpSecret) { item.draft.isCodeConfirmed = false }
        .disabled(item.isSaving)
        .errorAlert($errorMessage)
    }

    @ViewBuilder
    private func summary(_ outcome: DraftItem.Outcome) -> some View {
        let text = item.text(of: outcome, in: model.session)
        switch outcome {
        case .saved where item.isUnsaved(in: model.session), .updated where item.isUnsaved(in: model.session):
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(VKTextColor.warning)
        case .saved:
            Label(text, systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(VKTextColor.success)
        case .updated:
            Label(text, systemImage: "arrow.triangle.2.circlepath.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(VKTextColor.success)
        case .discarded:
            let label = Label(text, systemImage: "xmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
            let undo = Button("Undo") { item.outcome = nil }
                .buttonStyle(.vkSecondary)
            ViewThatFits(in: .horizontal) {
                HStack {
                    label
                    Spacer()
                    undo
                }
                VStack(alignment: .leading, spacing: VKSpace.xs) {
                    label
                    undo
                }
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        let duplicates = duplicates
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            HStack(spacing: VKSpace.xs) {
                MonogramAvatar(title: previewTitle, seed: item.draft.avatarSeed(title: previewTitle), size: .medium)
                TextField("Title", text: $item.draft.title)
                    .font(.headline)
                    .vkField("Title")
            }
            switch item.draft.kind {
            case .login:
                TextField("Username or email", text: $item.draft.username)
                    .plainTextEntry()
                    .vkField("Username or email")
                RevealableField(title: "Password", text: $item.draft.password) { model.copy($0) }
                URLListEditor(urls: $item.draft.urls)
                SecretTextField(title: "One-time code secret", text: $item.draft.totpSecret) { model.copy($0) }
                    .vkField("One-time code secret")
            case .card:
                TextField("Name on card", text: $item.draft.card.holder)
                    .plainTextEntry()
                    .vkField("Name on card")
                RevealableField(title: "Number", text: $item.draft.card.number) { model.copy($0) }
                TextField("MM/YY", text: $item.draft.card.expiry)
                    .plainTextEntry()
                    .vkField("Expiry date")
                RevealableField(title: "Security code", text: $item.draft.card.code) { model.copy($0) }
                RevealableField(title: "PIN", text: $item.draft.card.pin) { model.copy($0) }
            case .note:
                EmptyView()
            }
            if !item.draft.totpSecret.isEmpty, TOTP(item.draft.totpSecret) == nil {
                UnusableSecretLabel()
                    .font(.callout)
            } else if (try? item.draft.cleaned())?.hasDoubtfulCode == true {
                let note = doubtfulCodeNote(among: duplicates)
                // The second text of a toggle's label starts where the first does, not under the box.
                Toggle(isOn: $item.draft.isCodeConfirmed) {
                    Text("Use as one-time code")
                    Text(note)
                }
                .accessibilityLabel("Use as one-time code")
                .accessibilityHint(note)
            }
            #if os(macOS)
            SecretTextArea("Notes", text: $item.draft.notes, minHeight: 0) { model.copy($0) }
                .padding(.vertical, VKSpace.hair)
                .vkField("Notes")
            #else
            TextField("Notes", text: $item.draft.notes, axis: .vertical)
                .lineLimit(1...5)
                .plainTextEntry()
                .writingToolsBehavior(.disabled)
                .vkField("Notes")
            #endif
        }

        if !item.draft.customFields.isEmpty {
            Text("\(item.draft.customFields.count) more \(item.draft.customFields.count == 1 ? "field" : "fields"): \(item.draft.customFields.map(\.name).joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !item.draft.tags.isEmpty {
            TagFlowLayout(spacing: VKSpace.xxs) {
                ForEach(item.draft.tags, id: \.self) { TagPill(text: $0) }
            }
        }

        if duplicates.isEmpty {
            VKButtonRow { fillsWidth in
                Button("Save", action: saveNew)
                    .buttonStyle(.vk(isPrimary: true, fillsWidth: fillsWidth))
                Button("Discard", action: discard)
                    .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
            }
            .padding(.top, VKSpace.hair)
        } else {
            let canUpdate = duplicates[0].kind == item.draft.kind
            VStack(alignment: .leading, spacing: VKSpace.xs) {
                Label {
                    VStack(alignment: .leading, spacing: VKSpace.xxs) {
                        Text(duplicates.count == 1 ? "Already in your vault"
                             : "\(duplicates.count) similar items in your vault")
                            .fontWeight(.medium)
                            .foregroundStyle(VKTextColor.warning)
                        if duplicates.count == 1 {
                            Text(duplicates[0].choiceLabel)
                                .foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .font(.callout)
                if canUpdate, duplicates.count > 1 {
                    Picker("Update", selection: Binding(
                        get: { target(among: duplicates).id },
                        set: { item.updateTarget = $0 })) {
                        ForEach(duplicates) { duplicate in
                            Text(duplicate.choiceLabel).tag(duplicate.id)
                        }
                    }
                }
                if canUpdate, let note = codeNote(updating: target(among: duplicates)) {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VKButtonRow { fillsWidth in
                    if canUpdate {
                        Button("Update existing") { update(duplicates) }
                            .buttonStyle(.vk(isPrimary: true, fillsWidth: fillsWidth))
                    }
                    Button("Save as new", action: saveNew)
                        .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
                    Button("Discard", action: discard)
                        .buttonStyle(.vk(isPrimary: false, fillsWidth: fillsWidth))
                }
            }
        }
    }

    private func target(among duplicates: [Credential]) -> Credential {
        duplicates.first { $0.id == item.updateTarget } ?? duplicates[0]
    }

    /// What becomes of a secret that looks like a word. An update never replaces a saved code, so that the choice is
    /// then about a new login only.
    private func doubtfulCodeNote(among duplicates: [Credential]) -> String {
        let isForNewOnly = !duplicates.isEmpty && !target(among: duplicates).totpSecret.value.isEmpty
        if item.draft.isCodeConfirmed {
            return isForNewOnly ? "A new login will make codes from it." : "VaultKeep will make codes from it."
        }
        return "This does not look like a code. "
            + (isForNewOnly ? "A new login will keep it as a secret field." : "It will be saved as a secret field.")
    }

    /// Says so if the login has another one-time code than the pasted one.
    private func codeNote(updating existing: Credential) -> String? {
        let saved = existing.totpSecret.value
        guard let pasted = try? item.draft.cleaned(savedSecret: saved), pasted.isOtherCode(than: saved) else { return nil }
        return "Updating keeps the saved code, and this one as a secret field."
    }

    private func saveNew() {
        reportingErrors(to: $errorMessage) {
            let saved = try model.session.add(item.draft.cleaned().pastedAsNew())
            settle(.saved(saved.displayTitle))
        }
    }

    private func discard() {
        settle(.discarded)
    }

    private func settle(_ outcome: DraftItem.Outcome) {
        item.settle(outcome, in: model.session)
        announce(item.text(of: outcome, in: model.session))
    }

    private func update(_ duplicates: [Credential]) {
        let targetID = target(among: duplicates).id
        reportingErrors(to: $errorMessage) {
            guard let existing = model.credential(targetID) else { throw VaultError.unknownRecord(targetID) }
            let cleaned = try item.draft.cleaned(savedSecret: existing.totpSecret.value)
            try model.session.update(targetID, to: cleaned.pasted(over: existing))
            settle(.updated(existing.displayTitle))
        }
    }
}

/// Saves every pending item that can be saved and duplicates nothing. The others keep their own card and message.
struct SaveAllNewButton: View {
    let model: AppModel
    let items: [DraftItem]
    @State private var errorMessage: String?
    @State private var isSaving = false

    /// Without those that version 0.1 has saved as logins.
    private var open: [DraftItem] {
        guard let vault = model.session.vault else { return [] }
        return items.filter { $0.outcome == nil && $0.oldLogins(in: vault).isEmpty }
    }

    private var newItems: [DraftItem] {
        _ = model.session.revision
        guard let vault = model.session.vault else { return [] }
        let open = open
        return vault.newLogins(among: open.map(\.draft)).map { open[$0] }
    }

    var body: some View {
        let pending = newItems
        if pending.count > 1 {
            Button(isSaving ? "Saving…" : "Save all \(pending.count) new items") {
                isSaving = true
                // All of them or none: a second try then adds no login twice.
                let open = open
                for item in open { item.isSaving = true }
                Task {
                    defer {
                        isSaving = false
                        for item in open { item.isSaving = false }
                    }
                    do {
                        let saved = try await model.session.addNew(open.map(\.draft))
                        for (index, login) in saved {
                            open[index].settle(.saved(login.displayTitle), in: model.session)
                        }
                        let items = saved.count == 1 ? "1 item" : "\(saved.count) items"
                        // None are new if another process has saved them meanwhile.
                        announce(saved.isEmpty ? "Already in your vault"
                                 : model.session.failedSave == nil ? "Saved \(items)" : "\(items) not saved yet")
                    } catch {
                        errorMessage = ErrorText.message(for: error)
                    }
                }
            }
            .disabled(isSaving)
            .buttonStyle(.vkSecondary)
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

    private(set) var entries: [Entry] = []
    private(set) var isParsing = false
    /// What is typed and not read yet.
    var input = ""
    /// Counts `clear()`, so that what is still being read then is not shown.
    @ObservationIgnored private var clearings = 0

    /// Adds `text` and then what `parse` finds in it. Nil if it is empty, or another text is being read.
    @discardableResult
    func read(_ text: String, parse: @escaping @Sendable (String) async -> SmartPasteParser.Result = SmartPasteParser.parse) -> Task<Void, Never>? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isParsing else { return nil }
        // Something else may be typed there, when the text comes from the clipboard.
        if text == input { input = "" }
        entries.append(.init(kind: .pasted(trimmed)))
        isParsing = true
        let started = clearings
        return Task {
            let result = await parse(trimmed)
            guard clearings == started else { return }
            isParsing = false
            entries.append(.init(kind: result.drafts.isEmpty ? .nothingFound
                : .parsed(result.drafts.map { DraftItem($0) }, result.source)))
        }
    }

    func clear() {
        clearings += 1
        isParsing = false
        entries.removeAll()
    }
}

struct PasteChatView: View {
    let model: AppModel
    #if os(macOS)
    @Bindable var conversation: PasteConversation
    let onBack: () -> Void
    #else
    @State private var conversation = PasteConversation()
    @Environment(\.vkAccent) private var accent
    #endif
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bottomID = "bottom"

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            VKPageHeader(title: VaultTool.paste.title, onBack: onBack) {
                if !conversation.entries.isEmpty {
                    VKIconButton(title: "Clear conversation", systemImage: "trash") { conversation.clear() }
                }
            }
            workspace
                .vkBelowHeader()
            // The text field handles Return; bound to the button, it would also be taken from the fields of a result.
            VKActionBar(actions: [VKAction(title: "Read Logins", systemImage: "text.viewfinder",
                                           shortcut: .init(.return, modifiers: []), isEnabled: canSubmit,
                                           perform: { submit(conversation.input) })], bindsShortcuts: false) {
                VKBarTitle(title: "Read on this Mac, forgotten when the vault locks", systemImage: VaultTool.paste.systemImage)
            }
        }
        .focusedOnAppear($inputFocused)
        #else
        NavigationStack {
            workspace
                .navigationTitle("Paste")
                .toolbar {
                    ToolbarItem {
                        Button {
                            conversation.clear()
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
            ScrollViewReader { proxy in
                VKPageScroll {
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
                    .padding(.horizontal, VKSpace.lg)
                    .frame(maxWidth: VKLayout.pageMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                // Margins, not padding: what is scrolled to keeps its distance from the header too.
                .contentMargins(.vertical, VKSpace.lg, for: .scrollContent)
                .onChange(of: conversation.entries.count) {
                    showLatest(proxy)
                    announceAnswer()
                }
                .onChange(of: conversation.isParsing) { showLatest(proxy) }
            }

            composer
        }
    }

    /// Goes to the end, but to the start of an answer with logins: they are read and saved from the first one on.
    private func showLatest(_ proxy: ScrollViewProxy) {
        withAnimation(VKMotion.ui(reduceMotion: reduceMotion)) {
            if let last = conversation.entries.last, case .parsed = last.kind {
                proxy.scrollTo(last.id, anchor: .top)
            } else {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        }
    }

    private func announceAnswer() {
        switch conversation.entries.last?.kind {
        case .parsed(let items, _): announce(Self.foundText(items.count))
        case .nothingFound: announce(Self.nothingFoundText)
        case .pasted, nil: break
        }
    }

    private var canSubmit: Bool {
        !conversation.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !conversation.isParsing
    }

    private var welcomeCard: some View {
        VStack(spacing: VKSpace.xs) {
            VKMessage(title: "Paste anything with login details",
                      message: "Notes, messages and exports all work.", systemImage: "text.bubble")
            Text(verbatim: """
            GitHub — https://github.com
            username: alice@example.com
            password: correct-horse-battery-staple
            """)
            .font(.callout.monospaced())
            .foregroundStyle(.secondary)
            .padding(VKSpace.md)
            .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.md))
        }
        .frame(maxWidth: .infinity)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: VKSpace.xs) {
            TextField("Paste login details…", text: $conversation.input, axis: .vertical)
                .lineLimit(1...8)
                .plainTextEntry()
                .focused($inputFocused)
                .onChange(of: conversation.input) { model.session.noteActivity() }
                .onSubmit { submit(conversation.input) }
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .vkField("Login details") {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in submit(strings.joined(separator: "\n")) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.roundedRectangle(radius: VKRadius.xs))
                    .disabled(conversation.isParsing)
                    .help("Paste from the clipboard and read it")
                }
                // As high as the button beside it, so that one line of text is centered on its symbol.
                .frame(minHeight: VKLayout.fieldHeight)

            #if os(iOS)
            VKIconButton(title: "Read logins", systemImage: "arrow.up.circle.fill", tint: accent.accentTextColor,
                         shortcut: .init(.return, modifiers: .command)) { submit(conversation.input) }
                .keyboardShortcut(.return, modifiers: .command)
                .imageScale(.large)
                .disabled(!canSubmit)
            #endif
        }
        .padding(.horizontal, VKSpace.lg)
        .padding(.vertical, VKSpace.sm)
        .frame(maxWidth: VKLayout.pageMaxWidth)
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .background(.bar)
        #endif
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
                    .background(VKSurface.hover, in: RoundedRectangle(cornerRadius: VKRadius.md))
            }
        case .parsed(let items, let source):
            // Its own identity: the entry's is on every card too.
            assistantBubble {
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(Self.foundText(items.count))
                        .font(.callout.weight(.medium))
                    if source == .onDeviceModel {
                        Label("Parsed by Apple Intelligence on this device", systemImage: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .id(entry.id)
            SaveAllNewButton(model: model, items: items)
            ForEach(items) { item in
                DraftCard(model: model, item: item)
            }
        case .nothingFound:
            assistantBubble {
                Text(Self.nothingFoundText)
                    .font(.callout)
            }
        }
    }

    private static func foundText(_ count: Int) -> String {
        count == 1 ? "Found 1 login. Review the details below, then save."
                   : "Found \(count) logins. Review each one, then save."
    }

    private static let nothingFoundText = "Couldn't find a username, password or one-time code in that text. Try labels like “username: …” and “password: …”, or one login per line as “user / password”."

    private func assistantBubble(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: VKSpace.xs) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            content()
            Spacer(minLength: 48)
        }
    }

    private func submit(_ text: String) {
        if conversation.read(text) != nil { model.session.noteActivity() }
    }
}
