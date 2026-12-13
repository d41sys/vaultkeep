import SwiftUI
import UniformTypeIdentifiers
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
            case scannedImage(String)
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
    @State private var showImageImporter = false
    @State private var errorMessage: String?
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
        .fileImporter(isPresented: $showImageImporter, allowedContentTypes: [.image], onCompletion: handleImageImport)
        .errorAlert($errorMessage)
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
        VStack(alignment: .leading, spacing: VKSpace.xs) {
            HStack(spacing: VKSpace.xs) {
                Button {
                    showImageImporter = true
                } label: {
                    Label("Scan Image…", systemImage: "photo")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(conversation.isParsing)
                .help("Scan a screenshot or QR code image from disk")

                Button {
                    pasteAndScanImage()
                } label: {
                    Label("Paste Image", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(conversation.isParsing)
                .help("Scan a screenshot or QR code image from the clipboard")

                Spacer()
            }

            HStack(alignment: .bottom, spacing: VKSpace.xs) {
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
                Spacer(minLength: 48)
                Text(text)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .padding(VKSpace.sm)
                    .foregroundStyle(accent.onAccentColor)
                    .background(accent.swatchColor, in: RoundedRectangle(cornerRadius: VKRadius.md))
            }
        case .scannedImage(let description):
            HStack {
                Spacer(minLength: VKSpace.xxl + VKSpace.md)
                Label(description, systemImage: "qrcode.viewfinder")
                    .font(.callout)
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

    private func handleImageImport(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            errorMessage = ErrorText.message(for: error)
        case .success(let url):
            guard !conversation.isParsing else { return }
            model.session.noteActivity()
            conversation.isParsing = true
            let conversation = conversation
            let label = "Scanned image: \(url.lastPathComponent)"
            Task {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let scan = try await CredentialImageScanner.scan(fileURL: url)
                    await finishImageScan(scan, label: label, in: conversation)
                } catch ImageScanError.nothingFound {
                    conversation.isParsing = false
                    conversation.entries.append(.init(kind: .scannedImage(label)))
                    conversation.entries.append(.init(kind: .nothingFound))
                } catch {
                    conversation.isParsing = false
                    errorMessage = ErrorText.message(for: error)
                }
            }
        }
    }

    private func pasteAndScanImage() {
        guard !conversation.isParsing else { return }
        model.session.noteActivity()
        conversation.isParsing = true
        let conversation = conversation
        let label = "Scanned image from clipboard"
        Task {
            do {
                let scan = try await CredentialImageScanner.scanFromPasteboard()
                await finishImageScan(scan, label: label, in: conversation)
            } catch ImageScanError.nothingFound {
                conversation.isParsing = false
                conversation.entries.append(.init(kind: .scannedImage(label)))
                conversation.entries.append(.init(kind: .nothingFound))
            } catch {
                conversation.isParsing = false
                errorMessage = ErrorText.message(for: error)
            }
        }
    }

    private func finishImageScan(
        _ scan: ImageScanResult,
        label: String,
        in conversation: PasteConversation
    ) async {
        conversation.entries.append(.init(kind: .scannedImage(label)))
        var drafts = PasteParser.parseScannedContent(qrPayloads: scan.qrPayloads, ocrLines: scan.ocrLines)
        var source: SmartPasteParser.Source = .rules
        if drafts.isEmpty, !scan.ocrLines.isEmpty {
            let fallback = await SmartPasteParser.parse(scan.ocrLines.joined(separator: "\n"))
            drafts = fallback.drafts
            source = fallback.source
        }
        conversation.isParsing = false
        conversation.entries.append(.init(kind: drafts.isEmpty
            ? .nothingFound
            : .parsed(drafts.map(DraftItem.init), source)))
    }
}
