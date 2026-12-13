import SwiftUI
import VaultCore
import VaultPlatform

/// Adds a login (`existing == nil`) or edits one. `onSaved` receives the saved login's id.
struct CredentialEditorView: View {
    let model: AppModel
    let existingID: UUID?
    let onSaved: (UUID) -> Void
    /// What the form opened with; only fields the user changed from this are written on save.
    let original: CredentialDraft

    @Environment(\.dismiss) private var dismiss
    @State private var draft: CredentialDraft
    @State private var showGenerator = false
    @State private var showDiscardConfirmation = false
    @State private var errorMessage: String?

    init(model: AppModel, existing: Credential?, onSaved: @escaping (UUID) -> Void) {
        self.model = model
        existingID = existing?.id
        self.onSaved = onSaved
        original = existing.map(CredentialDraft.init) ?? CredentialDraft()
        _draft = State(initialValue: original)
    }

    private var totpSecret: String { draft.totpSecret.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hasUnsavedChanges: Bool {
        EditorDirtyState.hasUnsavedChanges(original: original, current: draft)
    }

    private var previewTitle: String {
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        return existingID == nil ? "New login" : "Edit login"
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .confirmationDialog(
            "Discard changes?",
            isPresented: $showDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive) {
                wipeAndDismiss()
            }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your edits to this login have not been saved.")
        }
        .sheet(isPresented: $showGenerator) {
            PasswordGeneratorView(model: model) { draft.password = $0 }
                .privacyCover()
        }
        .onChange(of: draft) {
            if model.session.vault != nil {
                model.session.noteActivity()
            }
        }
        .onChange(of: model.session.vault == nil) { _, isLocked in
            if isLocked {
                wipeAndDismiss()
            }
        }
        .onDisappear {
            showGenerator = false
            showDiscardConfirmation = false
            draft = CredentialDraft()
        }
        .errorAlert($errorMessage)
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            // Sheet Header
            HStack(spacing: VKSpace.sm) {
                MonogramAvatar(title: previewTitle, size: .medium)
                VStack(alignment: .leading, spacing: VKSpace.xxs) {
                    Text(existingID == nil ? "New login" : "Edit login")
                        .font(.headline)
                    Text(existingID == nil ? "Add credentials to your encrypted vault." : previewTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Toggle(isOn: $draft.favorite) {
                    Label("Favorite", systemImage: draft.favorite ? "star.fill" : "star")
                        .foregroundStyle(draft.favorite ? Color.yellow : Color.secondary)
                }
                .toggleStyle(.button)
                .buttonStyle(.bordered)
                .help("Mark as favorite")
            }
            .padding(.horizontal, VKSpace.lg)
            .padding(.vertical, VKSpace.sm)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: VKSpace.lg) {
                    // Core Credentials
                    VStack(alignment: .leading, spacing: VKSpace.sm) {
                        VKSectionHeader(title: "Login Details", systemImage: "key.fill")
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            fieldRow("Title") {
                                TextField("Title", text: $draft.title)
                                    .textFieldStyle(.roundedBorder)
                            }
                            fieldRow("Username or email") {
                                TextField("Username or email", text: $draft.username)
                                    .textFieldStyle(.roundedBorder)
                                    .textContentType(.username)
                                    .plainTextEntry()
                            }
                            fieldRow("Password") {
                                HStack(spacing: VKSpace.xs) {
                                    RevealableField(title: "Password", text: $draft.password)
                                        .textFieldStyle(.roundedBorder)
                                    Button {
                                        showGenerator = true
                                    } label: {
                                        Label("Generate", systemImage: "wand.and.stars")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.regular)
                                    .help("Generate a password")
                                    .accessibilityLabel("Generate a password")
                                }
                            }
                            if !draft.password.isEmpty {
                                StrengthMeter(password: draft.password)
                                    .padding(.top, VKSpace.xxs)
                            }
                        }
                        .vkCard()
                    }

                    // Websites
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "Websites", systemImage: "globe")
                        VStack(alignment: .leading, spacing: VKSpace.xs) {
                            URLListEditor(urls: $draft.urls)
                                .textFieldStyle(.roundedBorder)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .vkCard()
                    }

                    // One-Time Code
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "One-Time Code (2FA)", systemImage: "clock")
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            TextField("Secret key or otpauth:// link", text: $draft.totpSecret, axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                                .font(.body.monospaced())
                                .plainTextEntry()
                            if !totpSecret.isEmpty {
                                if let totp = TOTP(totpSecret) {
                                    TOTPCodeView(totp: totp)
                                        .padding(VKSpace.sm)
                                        .background(VKSurface.subtle, in: RoundedRectangle(cornerRadius: VKRadius.sm))
                                } else {
                                    Label("Not a valid secret key or otpauth:// link.", systemImage: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text("The setup key a website shows when you turn on two-factor authentication.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .vkCard()
                    }

                    // Tags
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "Tags", systemImage: "tag")
                        VStack(alignment: .leading, spacing: VKSpace.xs) {
                            TagEditor(tags: $draft.tags)
                                .textFieldStyle(.roundedBorder)
                        }
                        .vkCard()
                    }

                    // Custom Fields
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "Custom Fields", systemImage: "list.bullet.rectangle")
                        VStack(alignment: .leading, spacing: VKSpace.sm) {
                            CustomFieldsEditor(fields: $draft.customFields)
                                .textFieldStyle(.roundedBorder)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .vkCard()
                    }

                    // Notes
                    VStack(alignment: .leading, spacing: VKSpace.xs) {
                        VKSectionHeader(title: "Notes", systemImage: "note.text")
                        TextField("Notes", text: $draft.notes, axis: .vertical)
                            .textFieldStyle(.plain)
                            .lineLimit(3...10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .vkCard()
                    }
                }
                .padding(VKSpace.lg)
            }

            Divider()

            // Sheet Footer
            HStack {
                Button("Cancel", action: requestCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
            }
            .padding(.horizontal, VKSpace.lg)
            .padding(.vertical, VKSpace.sm)
        }
        .frame(
            minWidth: VKLayout.editorMinWidth,
            idealWidth: VKLayout.editorIdealWidth,
            minHeight: VKLayout.editorMinHeight,
            idealHeight: VKLayout.editorIdealHeight
        )
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: VKSpace.xxs) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            content()
        }
    }
    #endif

    private var iosBody: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $draft.title)
                    TextField("Username or email", text: $draft.username)
                        .textContentType(.username)
                        .plainTextEntry()
                    HStack {
                        RevealableField(title: "Password", text: $draft.password)
                        Button {
                            showGenerator = true
                        } label: {
                            Image(systemName: "wand.and.stars")
                        }
                        .buttonStyle(.borderless)
                        .help("Generate a password")
                        .accessibilityLabel("Generate a password")
                    }
                    if !draft.password.isEmpty {
                        StrengthMeter(password: draft.password)
                    }
                }

                Section("Websites") {
                    URLListEditor(urls: $draft.urls)
                }

                Section {
                    TextField("Secret key or otpauth:// link", text: $draft.totpSecret, axis: .vertical)
                        .plainTextEntry()
                    if !totpSecret.isEmpty {
                        if let totp = TOTP(totpSecret) {
                            TOTPCodeView(totp: totp)
                        } else {
                            Label("Not a valid secret key or otpauth:// link.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                } header: {
                    Text("One-time code")
                } footer: {
                    Text("The setup key a website shows when you turn on two-factor authentication.")
                }

                Section("Tags") {
                    TagEditor(tags: $draft.tags)
                }

                Section("Custom fields") {
                    CustomFieldsEditor(fields: $draft.customFields)
                }

                Section("Notes") {
                    TextField("Notes", text: $draft.notes, axis: .vertical)
                        .lineLimit(3...12)
                }

                Section {
                    Toggle("Favorite", isOn: $draft.favorite)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(existingID == nil ? "New login" : "Edit login")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: requestCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                }
            }
        }
    }

    private func requestCancel() {
        if hasUnsavedChanges {
            showDiscardConfirmation = true
        } else {
            wipeAndDismiss()
        }
    }

    private func wipeAndDismiss() {
        showGenerator = false
        showDiscardConfirmation = false
        draft = CredentialDraft()
        dismiss()
    }

    private func save() {
        reportingErrors(to: $errorMessage) {
            let cleaned = try draft.cleaned()
            let id: UUID
            if let existingID {
                // The record may have changed by sync, AutoFill or the browser while the form was open:
                // apply only this form's edits on top of the live values.
                guard let live = model.credential(existingID) else { throw VaultError.unknownRecord(existingID) }
                try model.session.update(existingID, to: cleaned.rebased(edited: draft, original: original,
                                                                         onto: CredentialDraft(live)))
                id = existingID
            } else {
                id = try model.session.add(cleaned).id
            }
            onSaved(id)
            wipeAndDismiss()
        }
    }
}

struct PasswordGeneratorView: View {
    let model: AppModel
    /// Receives the chosen password; nil shows only Copy.
    var onUse: ((String) -> Void)?

    private enum Kind: String, CaseIterable, Identifiable {
        case characters = "Characters"
        case passphrase = "Passphrase"
        var id: Self { self }
    }

    private struct Settings: Equatable {
        var kind = Kind.characters
        var length = 20.0
        var lowercase = true
        var uppercase = true
        var digits = true
        var symbols = true
        var excludeAmbiguous = false
        var words = 6
        var separator = "-"
        var capitalize = true
        var includeDigit = true
    }

    @Environment(\.dismiss) private var dismiss
    @State private var settings = Settings()
    @State private var generated = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(generated.isEmpty ? " " : generated)
                        .font(.title3.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, VKSpace.xxs)
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    } else {
                        StrengthMeter(password: generated)
                    }
                    HStack {
                        Button {
                            regenerate()
                        } label: {
                            Label("Regenerate", systemImage: "arrow.clockwise")
                        }
                        Spacer()
                        Button {
                            model.copy(generated)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        .disabled(generated.isEmpty)
                    }
                    .buttonStyle(.borderless)
                }

                Section {
                    Picker("Type", selection: $settings.kind) {
                        ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch settings.kind {
                    case .characters:
                        LabeledContent("Length: \(Int(settings.length))") {
                            Slider(value: $settings.length, in: 8...64, step: 1)
                        }
                        Toggle("Lowercase (a–z)", isOn: $settings.lowercase)
                        Toggle("Uppercase (A–Z)", isOn: $settings.uppercase)
                        Toggle("Digits (0–9)", isOn: $settings.digits)
                        Toggle("Symbols (!@#…)", isOn: $settings.symbols)
                        Toggle("Avoid look-alikes (I l 1 O 0)", isOn: $settings.excludeAmbiguous)
                    case .passphrase:
                        Stepper("Words: \(settings.words)", value: $settings.words, in: 3...12)
                        TextField("Separator", text: $settings.separator)
                        Toggle("Capitalize words", isOn: $settings.capitalize)
                        Toggle("Include a digit", isOn: $settings.includeDigit)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Password generator")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { wipeAndDismiss() }
                }
                if let onUse {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use password") {
                            let selected = generated
                            onUse(selected)
                            wipeAndDismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(generated.isEmpty)
                    }
                }
            }
            .onAppear(perform: regenerate)
            .onChange(of: settings) { regenerate() }
            .onChange(of: model.session.vault == nil) { _, isLocked in
                if isLocked {
                    wipeAndDismiss()
                }
            }
            .onDisappear {
                generated = ""
                problem = nil
            }
        }
        #if os(macOS)
        .frame(minWidth: VKLayout.generatorMinWidth, minHeight: VKLayout.generatorMinHeight)
        #endif
    }

    private func wipeAndDismiss() {
        generated = ""
        problem = nil
        dismiss()
    }

    private func regenerate() {
        do {
            switch settings.kind {
            case .characters:
                generated = try PasswordGenerator.password(PasswordOptions(
                    length: Int(settings.length), lowercase: settings.lowercase, uppercase: settings.uppercase,
                    digits: settings.digits, symbols: settings.symbols, excludeAmbiguous: settings.excludeAmbiguous))
            case .passphrase:
                generated = try PasswordGenerator.passphrase(PassphraseOptions(
                    wordCount: settings.words, separator: settings.separator, capitalize: settings.capitalize,
                    includeDigit: settings.includeDigit))
            }
            problem = nil
        } catch {
            generated = ""
            problem = ErrorText.message(for: error)
        }
        if model.session.vault != nil {
            model.session.noteActivity()
        }
    }
}
